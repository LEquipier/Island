#!/usr/bin/env python3
"""Offline validation of an assembled Island.app. Uses a temporary profile only."""
import argparse
import json
import os
import pathlib
import plistlib
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument("app", nargs="?", default="dist/Island.app", type=pathlib.Path)
args = parser.parse_args()
application = args.app.resolve()
contents = application / "Contents"
executable = contents / "MacOS/Island"
helper = contents / "Helpers/island"
capsule = contents / "Resources/Remote"
info = plistlib.loads((contents / "Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == "org.islandapp.mac"

subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", application],check=True)
for item in (executable, helper):
    archs = subprocess.check_output(["/usr/bin/lipo","-archs",item], text=True).split()
    assert "arm64" in archs and "x86_64" in archs, (item.name,archs)
    print(item.name, " ".join(archs))
for platform in ("darwin","linux","freebsd"):
    for arch in ("arm64","amd64"):
        assert (capsule / f"island-remote-{platform}-{arch}").is_file()

with tempfile.TemporaryDirectory(prefix="island-",dir="/tmp") as directory:
    base = pathlib.Path(directory)
    # Give disposable preference suites a unique name.
    profile = base / ("state-" + base.name)
    profile.mkdir(mode=0o700)
    env = {"HOME":directory,"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","LANG":"en_US.UTF-8",
           "ISLAND_HOME":str(profile),"ISLAND_PROBE_SECONDS":"7.5"}
    exe = profile / "bin/island"
    server = subprocess.Popen([executable,"--probe"],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    def cli(argv,obj=None,expect_success=True):
        r=subprocess.run([exe]+argv,env=env,capture_output=True,input=(json.dumps(obj).encode() if obj is not None else b""),timeout=5)
        assert (r.returncode == 0) == expect_success,(argv,r.returncode,r.stderr[:500])
        return r.stdout.decode().strip()
    try:
        until = time.monotonic()+6
        while not (profile / "run/island.sock").exists():
            if server.poll() is not None or time.monotonic() > until:
                raise RuntimeError("The packaged app did not create its private socket.")
            time.sleep(0.025)
        assert exe.read_bytes()==helper.read_bytes()
        assert cli(["--version"]) == "island " + info["CFBundleShortVersionString"]
        session = {"session_id":"test-package","cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"Test package"}
        assert json.loads(cli(["--source","claude","--validate"],session))["ok"]
        assert json.loads(cli(["--source","claude"],session))=={}
        question = {**session,"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"echo local"}}
        assert json.loads(cli(["--source","claude","--observe-only"],question))=={}
        begin=time.monotonic()
        assert json.loads(cli(["--source","claude","--timeout","1"],question))=={}
        assert time.monotonic()-begin>0.70, "the request did not wait for a decision"
        assert json.loads(cli(["--source","codex"],{**session,"session_id":"second"}))=={}
        assert json.loads(cli(["--source","claude"],{**session,"hook_event_name":"Stop","last_assistant_message":"Done"}))=={}
        assert json.loads(cli(["--source","build-desk","--validate"],{**session,"island":{"version":1,"project":"Package","jump":{"thread_id":"12"}}}))["ok"]
        usage={"account":"local","windows":[{"label":"5h","used_percent":25}],"ttl_seconds":900}
        cli(["usage","push","--source","custom.local","--validate"],usage)
        cli(["usage","push","--source","custom.local","--validate"],{"wrong":True},False)
        config=profile / "config-home" / ".claude" / "settings.json"
        config.parent.mkdir(parents=True,exist_ok=True)
        original=b'{"model":"test","permissions":{"ask":["Bash"]}}'
        config.write_bytes(original)
        cli(["hooks","install","claude","--observe-only"])
        assert "island" in config.read_text() and json.loads(config.read_text())["model"]=="test"
        cli(["hooks","remove","claude"])
        assert config.read_bytes()==original
        out,err=server.communicate(timeout=12)
        assert server.returncode==0,(out,err[:350])
        report=out.decode()
        assert "IPC=true helper=true" in report and "initialSessions=2" in report,report
        assert not (profile / "run/island.sock").exists()
        assert json.loads(cli(["--source","claude","--timeout","1"],question))=={}
        print("Signed package and helpers: active, read-only, timeout, usage validation, install/remove, relaunch-safe shutdown and offline behavior passed.")
        print(report.strip())
    finally:
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=5)
