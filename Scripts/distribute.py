#!/usr/bin/env python3
"""Create local deliverables only. This does not upload, install or notarize."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

repo = Path(__file__).resolve().parents[1]
os.chdir(repo)
dest = repo / "dist"
app = dest / "Island.app"
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == "org.islandapp.mac"
version = info["CFBundleShortVersionString"]
parser = argparse.ArgumentParser()
parser.add_argument("--source-only", action="store_true")
options = parser.parse_args()

def run(*params):
    subprocess.run([str(x) for x in params], check=True)

def remove_metadata(base):
    for item in base.rglob(".DS_Store"):
        if item.is_file() and not item.is_symlink():
            item.unlink()

def publish(staged):
    path = dest / staged.name
    assert not path.is_symlink()
    os.replace(staged, path)
    print(f"{staged.name} · {path.stat().st_size / 1024 / 1024:.2f} MiB", flush=True)

with tempfile.TemporaryDirectory(dir=dest, prefix=".distribution.") as temporary:
    work = Path(temporary)
    if not options.source_only:
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", app)
        stage = work / "Volume"
        stage.mkdir()
        run("/usr/bin/ditto", "--norsrc", "--noextattr", app, stage / "Island.app")
        (stage / "Applications").symlink_to("/Applications")
        shutil.copyfile(repo / "LICENSE", stage / "LICENSE")
        installer = stage / "Install Island.command"
        shutil.copyfile(repo / "install.sh", installer)
        installer.chmod(0o755)
        (stage / "使用说明.txt").write_text(
            "Island  " + version + "\n\n"
            "双击 Install Island.command 安装到个人应用程序文件夹，或把 Island 拖入 Applications。\n"
            "支持 Apple 芯片和 Intel，最低 macOS 14。本机临时签名，未经 Apple 公证。\n\n"
            "第一次使用可以先跳过配置。点菜单栏的像素图标，选择「交互预览」体验示例。\n"
            "⌃G 打开切换器。若组合键已被占用，可在「设置 → 快捷键」修改。\n\n"
            "默认只读恢复会话。主动审批需在「设置 → 集成」启用对应工具，开启新会话后生效。\n"
            "手机、SSH、Bark、其他在线来源各自启用。已安装的 Hook 可在设置里单独移除。\n"
            "代码和安装说明见本项目的 README。\n",
            encoding="utf-8",
        )
        remove_metadata(stage)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", stage / "Island.app")
        dmg = work / "Island.dmg"
        run("/usr/bin/hdiutil", "create", "-volname", "Island", "-srcfolder", stage,
            "-fs", "HFS+", "-format", "UDZO", "-imagekey", "zlib-level=9", dmg)
        run("/usr/bin/hdiutil", "verify", dmg)
        publish(dmg)
    source = work / f"Island-{version}-Source.zip"
    approved = ["Package.swift","README.md","LICENSE","install.sh",".gitignore",".swift-format",
                "Sources","Tests","Resources","Remote","Scripts","Docs","iPhone"]
    with zipfile.ZipFile(source, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=7) as z:
        for part in approved:
            root = repo / part
            for f in sorted(root.rglob("*")) if root.is_dir() else [root]:
                rel = f.relative_to(repo)
                if not f.is_file() or f.is_symlink() or f.name == ".DS_Store":
                    continue
                if any(name in rel.parts for name in ("xcuserdata","__pycache__",".swiftpm",".git","DerivedData")):
                    continue
                if f.suffix in {".xcuserstate",".pyc",".p12",".mobileprovision",".p8",".log"}:
                    continue
                if not f.suffix.lower() in {".icns",".png",".otf"}:
                    body=f.read_bytes()
                    assert (str(Path.home())+"/").encode() not in body and (b"@"+b"gmail.com") not in body, rel
                z.write(f, "Island/"+rel.as_posix())
    with zipfile.ZipFile(source) as z:
        assert z.testzip() is None
        assert "Island/Sources/IslandApp/IslandEntry.swift" in z.namelist()
        assert "Island/iPhone/IslandPhone.xcodeproj/project.pbxproj" in z.namelist()
        assert all(not name.startswith(("Island/dist","Island/.build","Island/.reference")) for name in z.namelist())
    publish(source)
    sums = work / "SHA256SUMS.txt"
    names = [dest / source.name] if options.source_only else [dest / source.name, dest / "Island.dmg"]
    sums.write_text("".join(hashlib.sha256(path.read_bytes()).hexdigest()+"  "+path.name+"\n" for path in names))
    publish(sums)
