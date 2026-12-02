#!/bin/sh
# Install the packaged Linux client into an empty home and start it: linux/test-release.sh <version>
set -eu
version="$1"
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -C "$work" -xzf "$here/build/AiGym-$version-linux.tar.gz"
export HOME="$work/home" XDG_DATA_HOME="$work/home/.local/share" AIGYM_DATA_HOME="$work/profile" GTK_A11Y=none
mkdir -p "$HOME"
cd "$work"
sh "$work/AiGym-$version-linux/install.sh" --yes
grep -q "^VERSION = \"$version\"" "$XDG_DATA_HOME/aigym/app/aigym/__init__.py"
# Every page renders from the installed copy, then the app stays open like it would for a person.
xvfb-run -a -s "-screen 0 1920x1000x24" dbus-run-session -- "$HOME/.local/bin/aigym" --screenshot "$work/shots"
[ "$(find "$work/shots" -name '*.png' | wc -l)" -gt 5 ] || { echo "The installed app rendered too few pages." >&2; exit 1; }
status=0
timeout 20 xvfb-run -a -s "-screen 0 1920x1000x24" dbus-run-session -- "$HOME/.local/bin/aigym" || status=$?
[ "$status" = 124 ] || { echo "The installed app closed by itself (exit $status)." >&2; exit 1; }
sh "$work/AiGym-$version-linux/install.sh" --uninstall --yes
[ ! -e "$XDG_DATA_HOME/aigym/app" ] || { echo "Uninstalling left the app behind." >&2; exit 1; }
echo "PASS AI Gym $version installs, opens and uninstalls on Linux"
