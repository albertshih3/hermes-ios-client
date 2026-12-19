#!/bin/bash
# Positive control for the Release fixture exclusion check: the DEBUG app must
# contain every checked fixture string, proving the grep check can detect them.
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "usage: check-debug-fixture-control.sh <path-to-Debug-Hermes.app>" >&2
  exit 2
fi

failed=0
for needle in \
  "HERMES_FIXTURE_EXCLUSION_MARKER" \
  "Mint Keeper" \
  "Offline fixture reply"
do
  if ! grep -R -a -q -- "$needle" "$APP"; then
    echo "fixture-control FAILED: '${needle}' missing from Debug app; exclusion check could be vacuous" >&2
    failed=1
  fi
done

if [ "$failed" -ne 0 ]; then
  exit 1
fi

echo "fixture-control OK: DEBUG app contains all checked fixture strings"
