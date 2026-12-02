#!/bin/sh
# Install AI Gym for the current user (no root): ./install.sh [--uninstall] [--yes]
# Works from an extracted release (AiGym-<version>-linux.tar.gz) or from a checkout (./linux/install.sh).
# Needs Python 3.10+, PyGObject, GTK 4 and libadwaita, e.g. on Ubuntu 24.04 or later:
#   sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common
# Fedora: sudo dnf install python3-gobject gtk4 libadwaita
# --yes closes a running AI Gym without asking and does not offer to start it afterwards.
set -e
here=$(cd "$(dirname "$0")" && pwd)
share="${XDG_DATA_HOME:-$HOME/.local/share}"
target="$share/aigym/app"
bin="$HOME/.local/bin"
icons="$share/icons/hicolor"
sizes="16 22 24 32 48 64 128 256"
uninstall=no
yes=no
for arg in "$@"; do
  case "$arg" in
    --uninstall) uninstall=yes ;;
    --yes|-y) yes=yes ;;
    *) echo "Usage: ./install.sh [--uninstall] [--yes]" >&2; exit 2 ;;
  esac
done
interactive=no
[ "$yes" = no ] && [ -t 0 ] && [ -t 1 ] && interactive=yes

ask() {  # ask "Question" default(y|n) -> 0 for yes
  printf '%s ' "$1"
  read -r answer || answer=""
  [ -z "$answer" ] && answer="$2"
  case "$answer" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# The installed AI Gym runs as "python3 -m aigym" from $target. Files are never replaced under a running app.
running() {
  real=$(cd "$target" 2>/dev/null && pwd -P) || return 0
  for proc in /proc/[0-9]*; do
    [ -r "$proc/cmdline" ] || continue
    cmd=$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null) || continue
    case "$cmd" in *"-m aigym"*) ;; *) continue ;; esac
    [ "$(readlink "$proc/cwd" 2>/dev/null)" = "$real" ] && echo "${proc#/proc/}"
  done
  return 0
}

close_running() {
  pids=$(running)
  [ -z "$pids" ] && return 0
  if [ "$yes" = no ] && { [ "$interactive" = no ] || ! ask "AI Gym is running. Close it now? Active work stops and downloads pause. [Y/n]" y; }; then
    echo "AI Gym is running. Close it, then run install.sh again." >&2
    exit 1
  fi
  # SIGTERM closes AI Gym and the model servers and training it started.
  kill -TERM $pids 2>/dev/null || true
  waited=0
  while [ -n "$(running)" ] && [ $waited -lt 20 ]; do sleep 0.5; waited=$((waited + 1)); done
  if [ -n "$(running)" ]; then
    echo "AI Gym did not close. Close it, then run install.sh again." >&2
    exit 1
  fi
}

refresh_caches() {
  command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$icons" 2>/dev/null || true
  command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "$share/applications" 2>/dev/null || true
}

if [ "$uninstall" = yes ]; then
  close_running
  rm -rf "$share/aigym/app" "$bin/aigym" "$share/applications/site.ai_gym.AiGym.desktop" "$share/metainfo/site.ai_gym.AiGym.metainfo.xml"
  for size in $sizes; do rm -f "$icons/${size}x${size}/apps/site.ai_gym.AiGym.png"; done
  refresh_caches
  echo "AI Gym removed. Your profile in $share/AiGym is kept."
  exit 0
fi
python3 -c 'import gi; gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1")' || {
  echo "GTK 4, libadwaita and PyGObject are required (see the top of this script)." >&2; exit 1; }
# A release already carries brand/ and runtime/ inside aigym/; a checkout takes them from shared/.
if [ -d "$here/aigym/brand" ]; then brand="$here/aigym/brand"; runtime="$here/aigym/runtime"
else brand="$(dirname "$here")/shared/brand"; runtime="$(dirname "$here")/shared/runtime"; fi
close_running
rm -rf "$target"
mkdir -p "$target" "$bin" "$share/applications" "$share/metainfo"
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
cp "$here/data/site.ai_gym.AiGym.metainfo.xml" "$share/metainfo/"
# The full hicolor icon set, scaled from Scope's 256 px icon.
for size in $sizes; do mkdir -p "$icons/${size}x${size}/apps"; done
python3 - "$brand/scope-icon.png" "$icons" $sizes <<'ICONS' || cp "$brand/scope-icon.png" "$icons/256x256/apps/site.ai_gym.AiGym.png"
import sys
import gi
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf
source, folder, sizes = sys.argv[1], sys.argv[2], [int(s) for s in sys.argv[3:]]
icon = GdkPixbuf.Pixbuf.new_from_file(source)
for size in sizes:
    scaled = icon if size == icon.get_width() else icon.scale_simple(size, size, GdkPixbuf.InterpType.HYPER)
    scaled.savev(f"{folder}/{size}x{size}/apps/site.ai_gym.AiGym.png", "png", [], [])
ICONS
refresh_caches
echo "AI Gym installed. Start it from your app menu or run: aigym"
case ":$PATH:" in *":$bin:"*) ;; *) echo "Add $bin to your PATH to run aigym from a terminal." ;; esac
if [ "$interactive" = yes ] && ask "Start AI Gym now? [Y/n]" y; then
  # Detached from this terminal, so closing it leaves AI Gym running.
  if command -v setsid >/dev/null 2>&1; then (cd "$target" && setsid -f python3 -m aigym >/dev/null 2>&1 </dev/null)
  else (cd "$target" && nohup python3 -m aigym >/dev/null 2>&1 </dev/null &); fi
fi
