#!/bin/bash
# Synthetic benchmarks only. No live hooks, profiles, user input or desktop capture.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/island-benchmark.XXXXXXXX")"
trap 'if [[ -d "$scratch" && ! -L "$scratch" && "$scratch" == */island-benchmark.* ]]; then /bin/rm -r "$scratch"; fi' EXIT
swiftc -parse-as-library -O Sources/IslandCore/*.swift Scripts/Benchmark.swift -o "$scratch/board"
"$scratch/board"
# Keep the kernel of the UI fixture independently importable.
swiftc -emit-library -emit-module -module-name IslandCore Sources/IslandCore/*.swift \
    -emit-module-path "$scratch/IslandCore.swiftmodule" -o "$scratch/libIslandCore.dylib"
swiftc -O -I "$scratch" -L "$scratch" -lIslandCore \
    Sources/IslandApp/{Preferences,IslandModel,Demo,NotchView,SessionRow,ProviderPet,PixelPet,Appearance,AlertWings,InteractionCards,BatchReview,MarkdownView}.swift \
    Scripts/PanelBenchmark.swift -o "$scratch/panel"
DYLD_LIBRARY_PATH="$scratch" "$scratch/panel"
