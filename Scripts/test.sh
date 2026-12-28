#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/remote.sh
(
    cd Remote
    go test -count=1 ./...
    go vet ./...
)
swift test -j 4
swift build --product IslandBridgeCLI -j 4
cli="$(swift build --show-bin-path)/IslandBridgeCLI"
arch=arm64
if [[ "$(uname -m)" = x86_64 ]]; then arch=amd64; fi
for mode in hooks observe; do
    if [[ "$mode" = observe ]]; then
        "$cli" hooks templates --observe-only > ".build-remote/$mode.json"
    else
        "$cli" hooks templates > ".build-remote/$mode.json"
    fi
    python3 Tests/RemoteIntegration/check.py ".build-remote/island-remote-darwin-$arch" ".build-remote/$mode.json"
done
if [[ -d dist/Island.app ]]; then python3 Scripts/verify-package.py; fi
