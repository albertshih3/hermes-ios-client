#!/bin/bash
# Reusable pre-PR command. Runs real tests on both target simulators
# (iPhone 17e and iPhone 18 Pro Max), builds an unsigned Release simulator app,
# and verifies DEBUG fixture exclusion and Release network exclusion.
#
# Certification runs (default) require a clean tree before testing, capture
# HEAD, and recheck both HEAD and the tree after testing before recording the
# tested SHA in $(git rev-parse --git-dir)/hermes-tested-sha for pre-push.
# Any previous marker is removed at the start; failures/dirty trees never certify.
#
# HERMES_SKIP_TESTED_MARKER=1 performs the same verification but allows dirty
# edits and never records a tested SHA.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=scripts/sha-guard.sh
. scripts/sha-guard.sh

certify=1
if [ "${HERMES_SKIP_TESTED_MARKER:-0}" = "1" ]; then
  certify=0
fi

# Always clear any stale marker first so a failed or dirty run cannot certify.
hermes_clear_marker
trap 'status=$?; if [ "$status" -ne 0 ]; then hermes_clear_marker; fi' EXIT

start_sha=""
if [ "$certify" -eq 1 ]; then
  hermes_require_clean_worktree
  start_sha="$(hermes_capture_head)"
  echo "Certification run for clean SHA ${start_sha}"
else
  echo "Verification-only run (HERMES_SKIP_TESTED_MARKER=1): dirty edits allowed; no tested SHA will be recorded"
fi

# Fresh isolated output directory for every run; never reuse or broadly delete.
BASE_DIR="${HERMES_PRE_PR_WORK_ROOT:-${TMPDIR:-/tmp}}"
mkdir -p "$BASE_DIR"
WORK_ROOT="$(mktemp -d "${BASE_DIR%/}/hermes-pre-pr.XXXXXX")"
echo "Output directory: ${WORK_ROOT}"

# Both target simulators are required; a missing target fails the run.
SIM_UDIDS=()
for wanted in "iPhone 17e" "iPhone 18 Pro Max"; do
  if ! udid="$(scripts/select-simulator.sh --name "$wanted")"; then
    echo "pre-pr: required simulator '${wanted}' is unavailable; refusing to run incomplete matrix" >&2
    exit 1
  fi
  SIM_UDIDS+=("$udid")
  echo "Target simulator ${wanted} (${udid})"
done

sim_name() {
  xcrun simctl list devices -j | UDID="$1" python3 -c '
import json, os, sys
target = os.environ["UDID"]
data = json.load(sys.stdin)
for devices in data.get("devices", {}).values():
    for device in devices:
        if device.get("udid") == target:
            print(device.get("name", target))
            sys.exit(0)
print(target)
'
}

sim_index=0
for udid in "${SIM_UDIDS[@]}"; do
  name="$(sim_name "$udid")"
  echo "== Tests on ${name} (${udid}) =="
  dd="$WORK_ROOT/dd-tests-${sim_index}"
  result="$WORK_ROOT/tests-${sim_index}.xcresult"
  xcodebuild test \
    -project Hermes.xcodeproj \
    -scheme Hermes \
    -destination "platform=iOS Simulator,id=${udid}" \
    -derivedDataPath "$dd" \
    -resultBundlePath "$result" \
    CODE_SIGNING_ALLOWED=NO
  scripts/check-debug-fixture-control.sh "$dd/Build/Products/Debug-iphonesimulator/Hermes.app"
  sim_index=$((sim_index + 1))
done

primary_udid="${SIM_UDIDS[0]}"
RELEASE_DD="$WORK_ROOT/release-dd"
echo "== Unsigned Release simulator build =="
xcodebuild build \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -configuration Release \
  -destination "platform=iOS Simulator,id=${primary_udid}" \
  -derivedDataPath "$RELEASE_DD" \
  CODE_SIGNING_ALLOWED=NO

RELEASE_APP="$RELEASE_DD/Build/Products/Release-iphonesimulator/Hermes.app"
scripts/check-release-fixtures.sh "$RELEASE_APP"
scripts/check-release-no-network.sh "$RELEASE_APP"

if [ "$certify" -eq 1 ]; then
  # Recheck both HEAD and the tree after testing before certifying.
  hermes_verify_unchanged "$start_sha"
  hermes_record_tested_sha "$start_sha"
  echo "Recorded tested SHA ${start_sha} for pre-push verification"
else
  echo "Verification-only run complete; no tested SHA recorded (dirty edits allowed, never certified)"
fi

echo "Pre-PR checks complete. Result bundles: ${WORK_ROOT}"
