#!/bin/sh
# Build AI Gym.app on a Mac (Xcode 15.3+ command line tools, macOS 14+):
#   macos/scripts/build-app.sh [version]
# Produces macos/build/AI Gym.app, macos/build/AiGym-<version>-macOS.zip (unsigned) and, beside it, the disk image
# macos/build/AiGym-<version>-macOS.dmg with Scope's installer art (build-dmg.sh).
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(dirname "$here")
# Without an argument, the version kept in the source (scripts/version.sh).
version="${1:-$(sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' "$here/Sources/AiGymCore/Version.swift")}"
cd "$here"
swift build -c release --arch arm64 --arch x86_64
bin=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
app="$here/build/AI Gym.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/AiGym" "$app/Contents/MacOS/AiGym"
cp -R "$repo/shared/brand" "$app/Contents/Resources/brand"
cp -R "$repo/shared/runtime" "$app/Contents/Resources/runtime"
find "$app/Contents/Resources" -name '__pycache__' -type d -prune -exec rm -rf {} +
# App icon: the prepared Scope icon set (16 to 1024 px).
cp "$here/Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
sed "s/@VERSION@/$version/g" "$here/Resources/Info.plist" > "$app/Contents/Info.plist"
codesign --force --deep --sign - "$app"
(cd "$here/build" && rm -f "AiGym-$version-macOS.zip" && ditto -c -k --keepParent "AI Gym.app" "AiGym-$version-macOS.zip")
echo "Built $app"
sh "$here/scripts/build-dmg.sh" "$version" || echo "The disk image was not built; the zip is ready." >&2
