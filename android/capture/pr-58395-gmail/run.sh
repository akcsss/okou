#!/usr/bin/env bash
set -euo pipefail
scenario_dir=$(cd "$(dirname "$0")" && pwd)
bash android/scripts/run-capture-scenario.sh "$scenario_dir" gmail.png
