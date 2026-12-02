#!/bin/sh
# Linux client checks. Inside the dev container:
#   docker build -t aigym-linux -f linux/Containerfile linux
#   docker run --rm -v "$PWD:/src" -w /src aigym-linux sh linux/check.sh [screenshot-folder]
set -e
python3 shared/tools/check_brand.py
# Each suite prints one line per check; show the summary, or everything when it fails (sh has no pipefail).
suite() {
  out=$(python3 "$1" 2>&1) || { printf '%s\n' "$out"; echo "FAILED: $1"; exit 1; }
  printf '%s\n' "$out" | tail -n 1
}
suite linux/tests/dataset_checks.py
suite linux/tests/source_checks.py
suite linux/tests/parquet_checks.py
suite linux/tests/source_net_checks.py
suite linux/tests/workflow_checks.py
suite linux/tests/enrich_checks.py
suite linux/tests/autopilot_checks.py
suite linux/tests/model_runtime_checks.py
suite linux/tests/hub_model_checks.py
suite linux/tests/shell_checks.py
suite linux/tests/chart_checks.py
python3 -m compileall -q linux/aigym
if [ -n "$1" ]; then
  export AIGYM_DATA_HOME="${AIGYM_DATA_HOME:-$(mktemp -d)}"
  cd linux && xvfb-run -a -s "-screen 0 1920x1000x24" dbus-run-session -- python3 -m aigym --screenshot "$1"
  # A few pages again in the system's high-contrast colours.
  AIGYM_SHOTS=contrast ADW_DEBUG_HIGH_CONTRAST=1 xvfb-run -a -s "-screen 0 1920x1000x24" dbus-run-session -- python3 -m aigym --screenshot "$1"
fi
