#!/bin/sh
# Install AI Gym for the current user (no root): ./linux/install.sh [--uninstall]
# Needs Python 3.10+, PyGObject, GTK 4 and libadwaita, e.g. on Ubuntu 24.04:
#   sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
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
rm -rf "$target"
mkdir -p "$target" "$bin" "$share/applications" "$share/icons/hicolor/256x256/apps"
cp -R "$here/aigym" "$target/aigym"
cp -R "$repo/shared/brand" "$target/aigym/brand"
cp -R "$repo/shared/runtime" "$target/aigym/runtime"
find "$target" -name '__pycache__' -type d -prune -exec rm -rf {} +
cat > "$bin/aigym" <<LAUNCH
#!/bin/sh
cd "$target" && exec python3 -m aigym "\$@"
LAUNCH
chmod +x "$bin/aigym"
cp "$here/data/site.ai_gym.AiGym.desktop" "$share/applications/"
cp "$repo/shared/brand/scope-icon.png" "$share/icons/hicolor/256x256/apps/site.ai_gym.AiGym.png"
echo "AI Gym installed. Start it from your app menu or run: aigym"
