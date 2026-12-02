#!/bin/sh
# Build the AI Gym disk image on a Mac, beside the zip that build-app.sh makes:
#   macos/scripts/build-dmg.sh [version]
# Needs macos/build/AI Gym.app (build-app.sh runs this script after building it). Produces
# macos/build/AiGym-<version>-macOS.dmg: the app, a link to Applications and Scope's installer art as the window
# background (dmg-background.swift). Finder stores the window layout through AppleScript; where that is not allowed
# (a headless build without Automation permission) the disk image is still made, with Finder's default layout.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(dirname "$here")
version="${1:-$(sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' "$here/Sources/AiGymCore/Version.swift")}"
app="$here/build/AI Gym.app"
dmg="$here/build/AiGym-$version-macOS.dmg"
volume="AI Gym $version"

[ -d "$app" ] || { echo "Build the app first: macos/scripts/build-app.sh $version" >&2; exit 1; }
command -v hdiutil >/dev/null 2>&1 || { echo "hdiutil is needed; build the disk image on a Mac." >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/aigym-dmg.XXXXXX")
device=""
cleanup() {
    if [ -n "$device" ]; then hdiutil detach "$device" -force -quiet >/dev/null 2>&1 || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# The folder the image is made from: the app, a link to /Applications and the hidden background.
stage="$work/stage"
mkdir -p "$stage/.background"
ditto "$app" "$stage/AI Gym.app"
ln -s /Applications "$stage/Applications"
swift "$here/scripts/dmg-background.swift" "$repo/shared/brand" "$work/background.png" "$work/background@2x.png"
# One TIFF holding both resolutions, so the background is sharp on Retina displays.
tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" -out "$stage/.background/background.tiff" >/dev/null

# A writable image first, so Finder can save the window layout into it; it is compressed afterwards.
size=$(du -sm "$stage" | cut -f1)
hdiutil create -quiet -srcfolder "$stage" -volname "$volume" -fs HFS+ -format UDRW -size "$((size + 64))m" "$work/rw.dmg"
attached=$(hdiutil attach -readwrite -noverify -noautoopen "$work/rw.dmg")
# Each line is "<device>\t<type>\t<mount point>"; the mount point may contain spaces, and a volume of the same name that
# is already mounted makes macOS add a number, so the name Finder knows is read back from the mount point.
device=$(printf '%s\n' "$attached" | awk -F'\t' '/Apple_HFS/ { sub(/[ \t]+$/, "", $1); print $1; exit }')
mount=$(printf '%s\n' "$attached" | awk -F'\t' '/Apple_HFS/ { print $NF; exit }')
[ -n "$device" ] && [ -d "$mount" ] || { echo "The disk image could not be mounted." >&2; exit 1; }
disk=$(basename "$mount")

# The volume icon is the app icon, when Xcode's SetFile is there to mark it.
if command -v SetFile >/dev/null 2>&1; then
    cp "$here/Resources/AppIcon.icns" "$mount/.VolumeIcon.icns"
    SetFile -a C "$mount" || true
fi

# Window 640 × 420 points, matching the background and the icon positions dmg-background.swift draws around.
if ! osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "$disk"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 840, 568}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 112
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.tiff"
        set position of item "AI Gym.app" of container window to {160, 250}
        set position of item "Applications" of container window to {480, 250}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT
then
    echo "Finder could not lay out the disk image window (Automation permission?); it keeps Finder's default layout." >&2
fi

chmod -Rf go-w "$mount" || true
sync
hdiutil detach "$device" -quiet || { sleep 2; hdiutil detach "$device" -force -quiet; }
device=""

rm -f "$dmg"
hdiutil convert "$work/rw.dmg" -quiet -format UDZO -imagekey zlib-level=9 -o "$dmg"
echo "Built $dmg"
