#!/bin/bash
set -euo pipefail
umask 022
cd "$(dirname "$0")/.."
root="$PWD"
mode="${1:-release}"
if [[ "$mode" != "debug" && "$mode" != "release" ]]; then
    echo "Usage: Scripts/build.sh [debug|release]" >&2
    exit 2
fi
mkdir -p dist
scratch="$root/.build"
sourcePath="$root"
if [[ "$mode" == "release" ]]; then
    scratch="$root/.build-package"
    # Compile both architectures from the same immutable set of sources.
    sourcePath="$root/.build-input/Island"
    mkdir -p "$sourcePath"
    test ! -L "$sourcePath"
    rsync -a Package.swift "$sourcePath/"
    for directory in Sources Tests; do
        mkdir -p "$sourcePath/$directory"
        test ! -L "$sourcePath/$directory"
        rsync -a --delete "$directory/" "$sourcePath/$directory/"
    done
fi
swift build --package-path "$sourcePath" --scratch-path "$scratch" --configuration "$mode" -j 4
bin="$(swift build --package-path "$sourcePath" --scratch-path "$scratch" --configuration "$mode" --show-bin-path)"
more=""
if [[ "$mode" = "release" && "${ISLAND_UNIVERSAL:-1}" = "1" ]]; then
    other="x86_64"
    if [[ "$(uname -m)" = x86_64 ]]; then other="arm64"; fi
    swift build --package-path "$sourcePath" --scratch-path "$root/.build-other" --configuration "$mode" --arch "$other" -j 4
    more="$(swift build --package-path "$sourcePath" --scratch-path "$root/.build-other" --configuration "$mode" --arch "$other" --show-bin-path)"
fi
if [[ ! -f Resources/Island.icns ]]; then
    swift Scripts/DrawIcon.swift Resources
    iconutil -c icns Resources/Island.iconset -o Resources/Island.icns
fi
if [[ "$mode" = "release" ]]; then Scripts/remote.sh; fi
stage="$(mktemp -d "$root/dist/.package.XXXXXXXX")"
app="$stage/Island.app"
content="$app/Contents"
mkdir -p "$content/MacOS" "$content/Helpers" "$content/Resources/Remote" "$content/Resources/Docs"
function place_binary() {
    local source="$1" output="$2"
    if [[ -n "$more" ]]; then
        lipo -create "$bin/$source" "$more/$source" -output "$output"
    else
        install -m 755 "$bin/$source" "$output"
    fi
    if [[ "$mode" = "release" ]]; then strip -x "$output"; fi
}
place_binary Island "$content/MacOS/Island"
place_binary IslandBridgeCLI "$content/Helpers/island"
cp Resources/Info.plist "$content/"
plutil -lint "$content/Info.plist"
cp Resources/Island.icns "$content/Resources/"
cp -R Resources/Fonts "$content/Resources/"
for f in Docs/*.md; do if [[ -f "$f" && "$f" != "Docs/Verification.md" && "$f" != "Docs/Previews.md" ]]; then cp "$f" "$content/Resources/Docs/"; fi; done
if [[ -d .build-remote ]]; then
    for f in .build-remote/island-remote-*; do
        if [[ -f "$f" ]]; then cp "$f" "$content/Resources/Remote/"; fi
    done
fi
"$bin/IslandBridgeCLI" hooks templates > "$content/Resources/Remote/hooks.json"
"$bin/IslandBridgeCLI" hooks templates --observe-only > "$content/Resources/Remote/observe.json"
chmod -R a+rX "$app"
codesign --force --sign - --timestamp=none --identifier org.islandapp.cli "$content/Helpers/island"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep --verbose=2 "$app"
destination="$root/dist/Island.app"
if [[ "$mode" = "debug" ]]; then destination="$root/.build/Island.app"; fi
if [[ -e "$destination" ]]; then
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist")" = org.islandapp.mac
    mv "$destination" "$stage/previous.app"
fi
mv "$app" "$destination"
if [[ -d "$stage/previous.app" ]]; then
    python3 - "$stage" <<'PY'
import pathlib, shutil, sys
stage = pathlib.Path(sys.argv[1])
target = stage / "previous.app"
assert stage.parent == pathlib.Path.cwd() / "dist" and stage.name.startswith(".package.") and not target.is_symlink()
shutil.rmtree(target)
PY
fi
rmdir "$stage"
printf '%s\n' "$destination"
