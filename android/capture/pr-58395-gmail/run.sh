#!/usr/bin/env bash
set -euo pipefail
scenario_dir=$(cd "$(dirname "$0")" && pwd)
# No transport performance measurements in this UI capture.
export CARGO_PROFILE_RELEASE_OPT_LEVEL=0
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=128
export CARGO_BUILD_JOBS=2
bash android/scripts/run-capture-scenario.sh "$scenario_dir" gmail.png
