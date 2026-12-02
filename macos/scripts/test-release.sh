#!/bin/sh
# Open the packaged macOS app from its zip and from its disk image: macos/scripts/test-release.sh <version>
set -eu
version="$1"
build=$(cd "$(dirname "$0")/../build" && pwd)
work=$(mktemp -d)
mount="$work/volume"
cleanup() {
    hdiutil detach "$mount" -force -quiet >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

try_app() {
    app="$1"; name="$2"
    [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$version" ] || { echo "$name: wrong version" >&2; exit 1; }
    codesign --verify --deep --strict "$app"
    lipo "$app/Contents/MacOS/AiGym" -verify_arch arm64 x86_64
    AIGYM_DATA_HOME="$work/profile-$name" "$app/Contents/MacOS/AiGym" > "$work/$name.log" 2>&1 &
    pid=$!
    sleep 20
    if ! kill -0 "$pid" 2>/dev/null; then
        status=0; wait "$pid" || status=$?
        cat "$work/$name.log" >&2
        echo "$name: the app closed by itself (exit $status)" >&2
        exit 1
    fi
    kill "$pid"
    wait "$pid" 2>/dev/null || true
    echo "PASS AI Gym $version opens from the $name"
}

ditto -x -k "$build/AiGym-$version-macOS.zip" "$work/zip"
try_app "$work/zip/AI Gym.app" zip
if [ -f "$build/AiGym-$version-macOS.dmg" ]; then
    mkdir -p "$mount"
    hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$build/AiGym-$version-macOS.dmg"
    [ -L "$mount/Applications" ] || { echo "The disk image has no Applications link." >&2; exit 1; }
    # As a person does: copied off the image first.
    ditto "$mount/AI Gym.app" "$work/copied/AI Gym.app"
    try_app "$work/copied/AI Gym.app" dmg
fi
