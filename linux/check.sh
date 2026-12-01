#!/bin/sh
# Linux client checks. Inside the dev container:
#   docker build -t aigym-linux -f linux/Containerfile linux
#   docker run --rm -v "$PWD:/src" -w /src aigym-linux sh linux/check.sh [screenshot-folder]
set -e
python3 shared/tools/check_brand.py
python3 linux/tests/dataset_checks.py | tail -n 1
python3 linux/tests/workflow_checks.py | tail -n 1
python3 -m compileall -q linux/aigym
if [ -n "$1" ]; then
  export AIGYM_DATA_HOME="${AIGYM_DATA_HOME:-$(mktemp -d)}"
  cd linux && xvfb-run -a -s "-screen 0 1400x900x24" dbus-run-session -- python3 -m aigym --screenshot "$1"
fi
