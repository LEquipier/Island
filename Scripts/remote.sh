#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$PWD/.build-remote"
mkdir -p "$output"
cd Remote
function compile_remote() {
    export GOOS="$1" GOARCH="$2" CGO_ENABLED=0 GOMAXPROCS=2
    local binary="$output/island-remote-$1-$2"
    go build -buildvcs=false -p 2 -trimpath -ldflags="-s -w" -o "$binary" .
    if [[ "$1" = darwin ]]; then codesign --force --sign - --timestamp=none "$binary"; fi
    printf 'remote %s-%s\n' "$1" "$2"
}
for os in darwin linux freebsd; do
    compile_remote "$os" arm64 & first=$!
    compile_remote "$os" amd64 & second=$!
    wait "$first"
    wait "$second"
done
