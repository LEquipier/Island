#!/bin/bash
# Run from the release disk image, or download the release from GitHub.
# The final call is deliberately last so a truncated download cannot install anything.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

die() { echo "Island: $*" >&2; exit 1; }

cleanup() {
    if [[ "$mounted" = yes ]]; then
        hdiutil detach "$work/image" -quiet || { echo "Please eject $work/image in Finder." >&2; return; }
    fi
    if [[ -n "$work" && -d "$work" && ! -L "$work" ]]; then rm -rf "$work"; fi
}

check_destination() {
    for path in "$target" /Applications/Island.app; do
        if [[ -e "$path" || -L "$path" ]]; then
            die "Already installed or name in use at $path. No files changed. Quit the app and move it aside before updating."
        fi
    done
}

verify_app() {
    local app="$1"
    [[ -d "$app" && ! -L "$app" ]] || die "Missing app"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = org.islandapp.mac ]] || die "Unexpected app identifier"
    codesign --verify --deep --strict "$app" || die "Invalid app signature"
}

install_island() {
    [[ "$(uname -s)" = Darwin ]] || die "macOS 14+ required"
    [[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ]] || die "macOS 14+ required"
    [[ "$EUID" != 0 && "$HOME" = /* && -d "$HOME" ]] || die "Run as your normal user, without sudo"
    launch=yes
    case "$#" in
        0) ;;
        1) [[ "$1" = --no-launch ]] || die "Usage: install.sh [--no-launch]"
           launch=no ;;
        *) die "Usage: install.sh [--no-launch]" ;;
    esac

    target="$HOME/Applications/Island.app"
    check_destination
    mkdir -p "$HOME/Applications"
    work="$(mktemp -d "$HOME/Applications/.island-install.XXXXXXXX")"
    mounted=no
    trap cleanup EXIT
    trap 'exit 1' INT HUP TERM
    if [[ "$0" = */Install\ Island.command ]]; then
        src="$(dirname "$0")/Island.app"
    else
        url='https://github.com/LEquipier/Island/releases/latest/download'
        echo 'Downloading Island from GitHub…'
        for name in SHA256SUMS.txt Island.dmg; do
            curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 "$url/$name" -o "$work/$name"
        done
        digest="$(awk 'NF==2 && $2=="Island.dmg" {print $1}' "$work/SHA256SUMS.txt")"
        [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "Missing or invalid checksum"
        (cd "$work" && printf '%s  Island.dmg\n' "$digest" | shasum -a 256 -c -) || die "Checksum mismatch"
        mkdir "$work/image"
        hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/image" "$work/Island.dmg"
        mounted=yes
        src="$work/image/Island.app"
    fi
    verify_app "$src"
    ditto "$src" "$work/Island.app"
    verify_app "$work/Island.app"
    check_destination
    mv -n "$work/Island.app" "$target"
    [[ ! -e "$work/Island.app" ]] || die "Target already exists"
    echo "Installed $target"
    if [[ "$launch" = yes ]]; then open "$target"; fi
}

install_island "$@"
