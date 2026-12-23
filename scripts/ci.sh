#!/bin/bash
# CI entry point: select a compatible iPhone simulator dynamically, run the
# real tests, build unsigned Release for simulator, and prove fixture code and
# networking are excluded from Release. DerivedData and result bundles stay
# outside the repo, in a fresh isolated directory per run.
set -euo pipefail

cd "$(dirname "$0")/.."

UDID="${HERMES_SIMULATOR_UDID:-$(scripts/select-simulator.sh)}"
SIM_NAME="$(xcrun simctl list devices -j | UDID="$UDID" python3 -c '
import json, os, sys
target = os.environ["UDID"]
data = json.load(sys.stdin)
for devices in data.get("devices", {}).values():
    for device in devices:
        if device.get("udid") == target:
            print(device.get("name", target))
            sys.exit(0)
print(target)
')"

echo "CI simulator: ${SIM_NAME} (${UDID})"

CI_BASE="${HERMES_CI_WORK_ROOT:-${RUNNER_TEMP:-/tmp}}"
mkdir -p "$CI_BASE"
WORK_ROOT="$(mktemp -d "${CI_BASE%/}/hermes-ci.XXXXXX")"
echo "CI output directory: ${WORK_ROOT}"

echo "== Running tests =="
xcodebuild test \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -destination "platform=iOS Simulator,id=${UDID}" \
  -derivedDataPath "$WORK_ROOT/dd-tests" \
  -resultBundlePath "$WORK_ROOT/tests.xcresult" \
  CODE_SIGNING_ALLOWED=NO

DEBUG_APP="$WORK_ROOT/dd-tests/Build/Products/Debug-iphonesimulator/Hermes.app"
scripts/check-debug-fixture-control.sh "$DEBUG_APP"

echo "== Unsigned Release simulator build =="
xcodebuild build \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -configuration Release \
  -destination "platform=iOS Simulator,id=${UDID}" \
  -derivedDataPath "$WORK_ROOT/release-dd" \
  CODE_SIGNING_ALLOWED=NO

RELEASE_APP="$WORK_ROOT/release-dd/Build/Products/Release-iphonesimulator/Hermes.app"
scripts/check-release-fixtures.sh "$RELEASE_APP"
scripts/check-release-no-network.sh "$RELEASE_APP"

echo "CI complete for ${SIM_NAME} (${UDID})"
