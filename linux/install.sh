#!/bin/sh
# Install AI Gym for the current user (no root): ./install.sh [--uninstall]
# Works from an extracted release (AiGym-<version>-linux.tar.gz) or from a checkout (./linux/install.sh).
# Needs Python 3.10+, PyGObject, GTK 4 and libadwaita, e.g. on Ubuntu 24.04 or later:
#   sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common
# Fedora: sudo dnf install python3-gobject gtk4 libadwaita
set -e
here=$(cd "$(dirname "$0")" && pwd)
share="${XDG_DATA_HOME:-$HOME/.local/share}"
target="$share/aigym/app"
bin="$HOME/.local/bin"
if [ "$1" = "--uninstall" ]; then
  rm -rf "$share/aigym/app" "$bin/aigym" "$share/applications/site.ai_gym.AiGym.desktop" "$share/icons/hicolor/256x256/apps/site.ai_gym.AiGym.png"
  echo "AI Gym removed. Your profile in $share/AiGym is kept."
  exit 0
fi
python3 -c 'import gi; gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1")' || {
  echo "GTK 4, libadwaita and PyGObject are required (see the top of this script)." >&2; exit 1; }
# A release already carries brand/ and runtime/ inside aigym/; a checkout takes them from shared/.
if [ -d "$here/aigym/brand" ]; then brand="$here/aigym/brand"; runtime="$here/aigym/runtime"
else brand="$(dirname "$here")/shared/brand"; runtime="$(dirname "$here")/shared/runtime"; fi
rm -rf "$target"
mkdir -p "$target" "$bin" "$share/applications" "$share/icons/hicolor/256x256/apps"
cp -R "$here/aigym" "$target/aigym"
[ -d "$target/aigym/brand" ] || cp -R "$brand" "$target/aigym/brand"
[ -d "$target/aigym/runtime" ] || cp -R "$runtime" "$target/aigym/runtime"
find "$target" -name '__pycache__' -type d -prune -exec rm -rf {} +
cat > "$bin/aigym" <<LAUNCH
#!/bin/sh
cd "$target" && exec python3 -m aigym "\$@"
LAUNCH
chmod +x "$bin/aigym"
cp "$here/data/site.ai_gym.AiGym.desktop" "$share/applications/"
cp "$brand/scope-icon.png" "$share/icons/hicolor/256x256/apps/site.ai_gym.AiGym.png"
echo "AI Gym installed. Start it from your app menu or run: aigym"
