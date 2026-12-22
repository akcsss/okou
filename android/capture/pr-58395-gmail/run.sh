#!/usr/bin/env bash
set -euo pipefail
scenario_dir=$(cd "$(dirname "$0")" && pwd)
# No transport performance measurements in this UI capture.
export CARGO_PROFILE_RELEASE_OPT_LEVEL=0
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=128
export CARGO_BUILD_JOBS=2
# Keep compilation off the CPU while the managed emulator starts System UI.
(
  cd android
  ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest \
    --configuration-cache --no-daemon \
    "-Pokou.captureScenarioDir=$scenario_dir" \
    -Pokou.captureScenarioAnimationsEnabled=false \
    -Pandroid.testInstrumentationRunnerArguments.class=ai.okou.android.capture.CaptureScenario \
    "-Pandroid.testInstrumentationRunnerArguments.okouCaptureRunId=$OKOU_CAPTURE_RUN_ID" \
    -Pandroid.testoptions.manageddevices.emulator.gpu=swiftshader_indirect \
    --stacktrace --console=plain
)
bash android/scripts/run-capture-scenario.sh "$scenario_dir" gmail.png
