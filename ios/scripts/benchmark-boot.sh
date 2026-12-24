#!/usr/bin/env bash
# Manual CI timing probe. Use the producer's locked build on the test host.
# Keep the same destination, test specification, and exit status as ci-test.sh.
set -euo pipefail
set -m
build=""
boot=""
stop_children() {
  local child
  for child in "$build" "$boot"; do
    if [[ -n "$child" ]]; then
      kill -TERM -- "-$child" 2>/dev/null || true
      wait "$child" 2>/dev/null || true
    fi
  done
}
trap stop_children EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
start=$SECONDS
sysctl hw.ncpu hw.memsize
echo "Benchmark: starting locked App build"
bash ios/scripts/ci-test.sh build &
build=$!
case "${IOS_BOOT_PLAN:?}" in
  serial) wait "$build"; build="" ;;
  overlap) ;;
  staggered) sleep 90 ;;
  *) exit 2 ;;
esac
(
  boot_start=$SECONDS
  echo "Benchmark: starting simulator after $((SECONDS - start)) seconds"
  python3 ios/scripts/preboot-simulator.py
  echo "Benchmark: simulator ready in $((SECONDS - boot_start)) seconds"
) &
boot=$!
if [[ -n "$build" ]]; then
  wait "$build"
  build=""
fi
echo "Benchmark: build ready after $((SECONDS - start)) seconds"
wait "$boot"
boot=""
echo "Benchmark: both ready after $((SECONDS - start)) seconds"
echo "iOS starting test-without-building"
bash ios/scripts/ci-test.sh run
