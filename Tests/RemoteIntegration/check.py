"""Exercises the actual remote executable against a private temporary HOME."""
import argparse, json, os, pathlib, selectors, subprocess, tempfile, time
p = argparse.ArgumentParser()
p.add_argument("binary")
p.add_argument("templates")
args = p.parse_args()
program = str(pathlib.Path(args.binary).absolute())
templates = json.loads(pathlib.Path(args.templates).read_text())
with tempfile.TemporaryDirectory(prefix="island-test-") as root:
    env = {"HOME":root,"PATH":"/usr/bin:/bin","SSH_TTY":"/dev/ttys001","TMUX_PANE":"%2"}
    home = pathlib.Path(root)
    def run(argv, stdin=b"", success=True):
        r = subprocess.run([program]+argv,env=env,input=stdin,capture_output=True,timeout=8)
        assert r.returncode == 0 if success else r.returncode != 0, (r.stdout, r.stderr)
        return r.stdout
    def config(selected,success=True):
        cfg = {"templates":templates,"selected":selected,"codexHomes":[str(home/".work-codex")]}
        return run(["configure"],json.dumps(cfg,ensure_ascii=False).encode(),success)
    sample = {"session_id":"abc","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"pwd"}}
    req = json.dumps(sample).encode()
    assert run(["--source","claude"],req) == b""
    claude = home / ".claude/settings.json"
    claude.parent.mkdir()
    original = b'{"model":"preserve","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo Test"}]}]}}\n'
    claude.write_bytes(original)
    dsh = home / ".dsh/cordis.patch.yml"
    dsh.parent.mkdir()
    dsh.write_bytes(b"[]\n")
    ids = list(templates)
    assert json.loads(config(ids))["configured"] == len(ids)
    assert (home / ".work-codex/hooks.json").exists()
    assert not dsh.read_text().strip().startswith("[]")
    assert "- " in dsh.read_text()
    out = json.loads(claude.read_text())
    assert out["model"]=="preserve" and len(out["hooks"]["Stop"])==2
    assert json.loads(config(ids))["changed"] == 0
    config([])
    assert claude.read_bytes()==original
    assert dsh.read_bytes()==b"[]\n"
    assert not (home/".work-codex/hooks.json").exists()
    config(["codex","claude"])
    out = json.loads(claude.read_text())
    out["model"] = "future-value"
    claude.write_text(json.dumps(out))
    config([])
    out = json.loads(claude.read_text())
    assert out["model"]=="future-value"
    assert out["hooks"]==json.loads(original)["hooks"]
    if not any("--observe-only" in str(h) for h in templates["claude"]["handlers"].values()):
        claude.write_bytes(b'{"hooks":{"PermissionRequest":[{"hooks":[{"type":"command","command":"echo other"}]}]}}')
        config(["claude"],False)
    claude.write_bytes(b'invalid json')
    config(["claude","codex"],False)
    assert not (home/".codex/hooks.json").exists()
    assert claude.read_bytes()==b'invalid json'
    claude.unlink()
    outside = home/"fake.json"
    outside.write_bytes(original)
    claude.symlink_to(outside)
    config(["claude"],False)
    assert outside.read_bytes()==original
    print("Template groups:", len(ids), "· merge, idempotency, exact rollback, edit preservation and bad paths passed")
    server = subprocess.Popen([program,"serve","test"],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    def read():
        poll=selectors.DefaultSelector()
        poll.register(server.stdout,selectors.EVENT_READ)
        assert poll.select(3),"remote helper timed out"
        d=json.loads(server.stdout.readline())
        poll.close()
        return d
    def send(message):
        server.stdin.write(json.dumps(message).encode()+b"\n")
        server.stdin.flush()
    def client():
        c=subprocess.Popen([program,"--source","claude","--event","PermissionRequest"],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE)
        c.stdin.write(req)
        c.stdin.close()
        return c
    try:
        assert read()["Kind"]=="ready"
        other=run(["serve","test"],success=False)
        clients=[]
        for n in range(12):
            c=client()
            event=read()
            assert event["Kind"]=="event" and event["Body"]==sample
            assert event["TTY"]==env["SSH_TTY"] and event["Pane"]=="%2"
            send({"Kind":"pending","ID":event["ID"]})
            clients.append((c,event["ID"]))
        for c,i in reversed(clients):
            send({"Kind":"reply","ID":i,"Result":json.dumps({"test":i})})
            assert c.wait(3)==0 and json.loads(c.stdout.readline())["test"]==i
        c=client()
        event=read()
        send({"Kind":"pending","ID":event["ID"]})
        c.terminate();c.wait(3)
        cancel=read()
        assert cancel["Kind"]=="cancel" and cancel["ID"]==event["ID"]
        c=client()
        event=read()
        send({"Kind":"pending","ID":event["ID"]})
        server.stdin.close()
        assert server.wait(3)==0
        assert c.wait(3)==0 and c.stdout.read()==b""
    finally:
        if server.poll() is None:server.terminate();server.wait(3)
    assert not list((home/".island/run").glob("*.sock"))
    print("12 concurrent SSH clients, reverse-order replies, cancellation and disconnect passed")
