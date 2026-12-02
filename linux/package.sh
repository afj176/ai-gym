#!/bin/sh
# Package the Linux client: linux/package.sh [version]
# Produces linux/build/AiGym-<version>-linux.tar.gz, a folder with the app, Scope's art, the Python
# helpers and install.sh. Users extract it and run ./install.sh (no root needed).
set -e
# Without an argument, the version kept in the source (scripts/version.sh).
version="${1:-$(sed -n 's/^VERSION = "\([0-9.]*\)".*/\1/p' "$(dirname "$0")/aigym/__init__.py")}"
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
name="AiGym-$version-linux"
stage="$here/build/$name"
rm -rf "$stage" "$here/build/$name.tar.gz"
mkdir -p "$stage"
cp -R "$here/aigym" "$stage/aigym"
cp -R "$repo/shared/brand" "$stage/aigym/brand"
cp -R "$repo/shared/runtime" "$stage/aigym/runtime"
cp -R "$here/data" "$stage/data"
cp "$here/install.sh" "$stage/install.sh"
cp "$repo/LICENSE" "$repo/THIRD-PARTY-NOTICES.md" "$stage/"
sed -i "s/^VERSION = .*/VERSION = \"$version\"/" "$stage/aigym/__init__.py"
find "$stage" -name '__pycache__' -type d -prune -exec rm -rf {} +
chmod +x "$stage/install.sh"
tar -C "$here/build" -czf "$here/build/$name.tar.gz" "$name"
echo "Built $here/build/$name.tar.gz"
