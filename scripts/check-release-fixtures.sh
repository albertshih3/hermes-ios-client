#!/bin/bash
# Fail if any DEBUG-only fixture marker, launch argument, fixture agent name or
# fixture reply phrase is present in the Release app product. Run after an
# unsigned Release simulator build.
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "usage: check-release-fixtures.sh <path-to-Hermes.app>" >&2
  echo "fixture-exclusion: app bundle not found: ${APP:-<empty>}" >&2
  exit 2
fi

failed=0

check_absent() {
  local needle="$1"
  local label="$2"
  if grep -R -a -q -- "$needle" "$APP"; then
    echo "fixture-exclusion FAILED: $label found in Release app: $needle" >&2
    grep -R -a -l -- "$needle" "$APP" >&2 || true
    failed=1
  fi
}

check_absent "HERMES_FIXTURE_EXCLUSION_MARKER" "fixture exclusion marker"
check_absent "--hermes-fixtures" "fixture launch flag"
check_absent "--hermes-scenario" "fixture scenario flag"
check_absent "Mint Keeper" "fixture agent name"
check_absent "Offline fixture reply" "fixture reply phrase"

if [ "$failed" -ne 0 ]; then
  exit 1
fi

echo "fixture-exclusion OK: Release app contains no fixture marker, launch arguments, fixture agent name or reply phrase"
