#!/bin/bash
# Build the local iOS client without downloading a runtime or enrolling a signing team.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-simulator}" in
    simulator) sdk=iphonesimulator; configuration=Debug ;;
    device) sdk=iphoneos; configuration=Release ;;
    *) printf 'Usage: %s [simulator|device]\n' "$0" >&2; exit 2 ;;
esac
output="$PWD/.build-phone"
mkdir -p "$output"
app="$output/Products/$configuration-$sdk/IslandPhone.app"
catalog=()
runtime_version=$(xcrun --sdk iphonesimulator --show-sdk-version)
if ! xcrun simctl list runtimes | grep -F "iOS $runtime_version (" | grep -v "unavailable" >/dev/null; then
    # actool in Xcode 26 requires a matching simulator runtime even when building
    # for a physical device. Bundle the same icon using standalone sizes instead.
    catalog=(EXCLUDED_SOURCE_FILE_NAMES=Assets.xcassets)
fi
arch=arm64
if [[ "$sdk" = iphonesimulator ]]; then arch=$(uname -m); fi
args=(-project iPhone/IslandPhone.xcodeproj -target IslandPhone -configuration "$configuration"
      -sdk "$sdk" -jobs 3 -parallelizeTargets CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES ARCHS="$arch"
      SYMROOT="$output/Products" OBJROOT="$output/Intermediates")
if [[ ${#catalog[@]} -gt 0 ]]; then args+=("${catalog[@]}"); fi
xcodebuild "${args[@]}" build > "$output/$sdk.log" 2>&1 || {
    tail -60 "$output/$sdk.log" >&2
    exit 1
}
if [[ ${#catalog[@]} -gt 0 ]]; then
    echo "No matching iOS $runtime_version simulator runtime. Packaging standalone app icons."
    for size in 20 29 40 60; do
        for scale in 2 3; do
            pixels=$((size * scale))
            sips --resampleHeightWidth "$pixels" "$pixels" iPhone/IslandPhone/Assets.xcassets/AppIcon.appiconset/Icon.png \
                --out "$app/AppIcon${size}x${size}@${scale}x.png" >/dev/null
        done
    done
    plutil -replace CFBundleIcons -json '{"CFBundlePrimaryIcon":{"CFBundleIconFiles":["AppIcon20x20","AppIcon29x29","AppIcon40x40","AppIcon60x60"]}}' "$app/Info.plist"
fi
if [[ "$sdk" = iphonesimulator ]]; then
    codesign --force --sign - --timestamp=none "$app" >/dev/null
    codesign --verify --strict "$app"
else
    echo 'Unsigned device build for verification only. Choose a development team in Xcode to install on a physical device.'
fi
plutil -lint "$app/Info.plist"
printf '%s\n' "$app"
