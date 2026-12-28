#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
app="$root/dist/Island.app/Contents/MacOS/Island"
test -x "$app"
mkdir -p "$root/Docs/Previews/Mac" "$root/.build-remote"
profile="$(mktemp -d "$root/.build-remote/preview.XXXXXX")"
export ISLAND_HOME="$profile"
"$app" --render-gallery "$root/Docs/Previews/Mac" --wallpaper --settings
# The profile is empty in preview mode. If unexpected files exist, keep them.
rmdir "$profile" 2>/dev/null || true
