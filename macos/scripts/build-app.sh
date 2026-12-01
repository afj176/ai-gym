#!/bin/sh
# Build AI Gym.app on a Mac (Xcode 15.3+ command line tools, macOS 14+):
#   macos/scripts/build-app.sh [version]
# Produces macos/build/AI Gym.app and macos/build/AiGym-<version>-macOS.zip (unsigned).
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(dirname "$here")
version="${1:-1.8.8}"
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
# App icon from Scope's mark.
iconset="$here/build/AppIcon.iconset"
rm -rf "$iconset" && mkdir -p "$iconset"
for size in 16 32 64 128 256 512; do
  sips -z $size $size "$repo/shared/brand/scope-icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z $double $double "$repo/shared/brand/scope-icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
sed "s/@VERSION@/$version/g" "$here/Resources/Info.plist" > "$app/Contents/Info.plist"
codesign --force --deep --sign - "$app"
(cd "$here/build" && rm -f "AiGym-$version-macOS.zip" && ditto -c -k --keepParent "AI Gym.app" "AiGym-$version-macOS.zip")
echo "Built $app"
