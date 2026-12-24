#!/bin/bash
# Fail if the Release app binary is missing/unreadable, imports networking
# symbols, or contains the test-only recording transport name. Run after an
# unsigned Release simulator build.
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "usage: check-release-no-network.sh <path-to-Hermes.app>" >&2
  echo "network-exclusion: app bundle not found: ${APP:-<empty>}" >&2
  exit 2
fi

BINARY=""
if [ -f "$APP/Info.plist" ]; then
  EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist" 2>/dev/null || true)"
  if [ -n "$EXECUTABLE" ]; then
    BINARY="$APP/$EXECUTABLE"
  fi
fi
if [ -z "$BINARY" ]; then
  BINARY="$APP/Hermes"
fi

if [ ! -f "$BINARY" ] || [ ! -r "$BINARY" ]; then
  echo "network-exclusion FAILED: Release binary missing or unreadable: $BINARY" >&2
  exit 1
fi

failed=0
SCANNED_MACHO=0

check_output() {
  local output="$1"
  local pattern="$2"
  local label="$3"
  local path="$4"
  local status=0
  grep -Eq -- "$pattern" <<<"$output" || status=$?
  if [ "$status" -eq 0 ]; then
    echo "network-exclusion FAILED: $label found in Release Mach-O: $path" >&2
    failed=1
  elif [ "$status" -gt 1 ]; then
    echo "network-exclusion FAILED: grep failed while scanning Release Mach-O: $path" >&2
    exit 1
  fi
}

scan_macho() {
  local path="$1"
  local file_output
  if ! file_output="$(file -b "$path" 2>/dev/null)"; then
    echo "network-exclusion FAILED: file could not inspect Release file: $path" >&2
    exit 1
  fi
  case "$file_output" in
    *Mach-O*) ;;
    *) return 0 ;;
  esac
  SCANNED_MACHO=$((SCANNED_MACHO + 1))
  local nm_output
  if ! nm_output="$(nm -a "$path" 2>/dev/null)"; then
    echo "network-exclusion FAILED: nm could not read Release Mach-O: $path" >&2
    exit 1
  fi
  local symbol_status=0
  local symbol_count
  symbol_count="$(printf '%s\n' "$nm_output" | grep -c .)" || symbol_status=$?
  if [ "$symbol_status" -gt 1 ]; then
    echo "network-exclusion FAILED: grep failed while counting symbols for Release Mach-O: $path" >&2
    exit 1
  fi
  if [ "$symbol_status" -ne 0 ] || [ "${symbol_count:-0}" -eq 0 ]; then
    echo "network-exclusion FAILED: nm listed no symbols for Release Mach-O: $path" >&2
    exit 1
  fi
  local strings_output
  if ! strings_output="$(strings -a "$path" 2>/dev/null)"; then
    echo "network-exclusion FAILED: strings could not read Release Mach-O: $path" >&2
    exit 1
  fi
  local otool_output
  if ! otool_output="$(otool -L "$path" 2>/dev/null)"; then
    echo "network-exclusion FAILED: otool could not read Release Mach-O: $path" >&2
    exit 1
  fi
  check_output "$otool_output" 'Network\.framework|CFNetwork\.framework' "Network.framework/CFNetwork.framework" "$path"

  local pattern_label label pattern
  for pattern_label in \
    "URLSession|URLSession" \
    "NWConnection|NWConnection" \
    "nw_|(^|[^A-Za-z0-9_])_?nw_[a-z]" \
    "CFSocket|CFSocket" \
    "CFStream|CFStream" \
    "getaddrinfo|getaddrinfo" \
    "RecordingGatewayTransport|RecordingGatewayTransport"
  do
    label="${pattern_label%%|*}"
    pattern="${pattern_label#*|}"
    check_output "$nm_output" "$pattern" "$label" "$path"
    check_output "$strings_output" "$pattern" "$label" "$path"
  done
  check_output "$nm_output" '(^|[[:space:]])_?(socket|connect)([[:space:]]|$)' "socket/connect symbol" "$path"
}

if ! FILE_OUTPUT="$(file -b "$BINARY" 2>/dev/null)"; then
  echo "network-exclusion FAILED: file could not inspect Release binary: $BINARY" >&2
  exit 1
fi
case "$FILE_OUTPUT" in
  *Mach-O*executable*) ;;
  *)
    echo "network-exclusion FAILED: Release binary is not a Mach-O executable: $BINARY" >&2
    exit 1
    ;;
esac

if ! FIND_OUTPUT="$(find "$APP" -type f -print 2>/dev/null)"; then
  echo "network-exclusion FAILED: find failed while scanning Release app: $APP" >&2
  exit 1
fi
while IFS= read -r candidate; do
  [ -n "$candidate" ] || continue
  scan_macho "$candidate"
done <<<"$FIND_OUTPUT"

if [ "$SCANNED_MACHO" -eq 0 ]; then
  echo "network-exclusion FAILED: no Mach-O files found in Release app: $APP" >&2
  exit 1
fi

if [ "$failed" -ne 0 ]; then
  exit 1
fi

echo "network-exclusion OK: Release Mach-O files have no networking symbols or recording transport"
