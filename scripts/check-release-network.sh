#!/bin/bash
# Release network guard. Fails closed if the Release app binary is missing or
# unreadable, if file/nm/strings/otool/find/grep/plutil fails, or if a Mach-O
# contains raw socket APIs, Network.framework, nw_/NWConnection, or the test
# recording transport. URLSession and CFNetwork are allowed. Also rejects an
# NSAppTransportSecurity key in Info.plist and URL literals with any host other
# than the exact loopback callback http://127.0.0.1/callback.
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "usage: check-release-network.sh <path-to-Hermes.app>" >&2
  echo "network-guard: app bundle not found: ${APP:-<empty>}" >&2
  exit 2
fi

BINARY=""
if [ -f "$APP/Info.plist" ]; then
  if ! plutil -convert xml1 -o /dev/null "$APP/Info.plist" >/dev/null 2>&1; then
    echo "network-guard FAILED: plutil could not read Release Info.plist: $APP/Info.plist" >&2
    exit 1
  fi
  EXECUTABLE="$(plutil -extract CFBundleExecutable raw -o - "$APP/Info.plist" 2>/dev/null || true)"
  if [ -n "$EXECUTABLE" ]; then
    BINARY="$APP/$EXECUTABLE"
  fi
fi
if [ -z "$BINARY" ]; then
  BINARY="$APP/Hermes"
fi

if [ ! -f "$BINARY" ] || [ ! -r "$BINARY" ]; then
  echo "network-guard FAILED: Release binary missing or unreadable: $BINARY" >&2
  exit 1
fi

failed=0
SCANNED_MACHO=0

fail_closed() {
  echo "network-guard FAILED: $*" >&2
  exit 1
}

check_output() {
  local output="$1"
  local pattern="$2"
  local label="$3"
  local path="$4"
  local status=0
  grep -Eq -- "$pattern" <<<"$output" || status=$?
  if [ "$status" -eq 0 ]; then
    echo "network-guard FAILED: $label found in Release Mach-O: $path" >&2
    failed=1
  elif [ "$status" -gt 1 ]; then
    fail_closed "grep failed while scanning Release Mach-O: $path"
  fi
}

# Compiler inlines string literals of 15 bytes or less into code; those are not
# covered by `strings` scanning. Hosts shorter than 4 characters are ignored so
# inlined scheme prefixes next to unrelated bytes do not false-positive.
URL_SCAN_PATTERN='(https?|wss?)://[][A-Za-z0-9.:_-]{4,}[^[:space:]"<>]*'

scan_url_literals() {
  local output="$1"
  local path="$2"
  local status=0
  local matches
  matches="$(printf '%s\n' "$output" | grep -Eo -- "$URL_SCAN_PATTERN")" || status=$?
  if [ "$status" -gt 1 ]; then
    fail_closed "grep failed while scanning URL literals: $path"
  fi
  if [ "$status" -eq 1 ]; then
    return 0
  fi
  local match
  while IFS= read -r match; do
    [ -n "$match" ] || continue
    if [ "$match" != "http://127.0.0.1/callback" ]; then
      echo "network-guard FAILED: URL literal with host found in Release file: $path ($match)" >&2
      failed=1
    fi
  done <<<"$matches"
}

scan_plist() {
  local path="$1"
  if ! plutil -convert xml1 -o /dev/null "$path" >/dev/null 2>&1; then
    fail_closed "plutil could not read Release Info.plist: $path"
  fi
  if /usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity' "$path" >/dev/null 2>&1; then
    echo "network-guard FAILED: NSAppTransportSecurity key found in Release Info.plist: $path" >&2
    failed=1
  fi
}

scan_macho() {
  local path="$1"
  local file_output
  if ! file_output="$(file -b "$path" 2>/dev/null)"; then
    fail_closed "file could not inspect Release file: $path"
  fi
  case "$file_output" in
    *Mach-O*) ;;
    *) return 0 ;;
  esac
  SCANNED_MACHO=$((SCANNED_MACHO + 1))
  local nm_output
  if ! nm_output="$(nm -a "$path" 2>/dev/null)"; then
    fail_closed "nm could not read Release Mach-O: $path"
  fi
  local symbol_status=0
  local symbol_count
  symbol_count="$(printf '%s\n' "$nm_output" | grep -c .)" || symbol_status=$?
  if [ "$symbol_status" -gt 1 ]; then
    fail_closed "grep failed while counting symbols for Release Mach-O: $path"
  fi
  if [ "$symbol_status" -ne 0 ] || [ "${symbol_count:-0}" -eq 0 ]; then
    fail_closed "nm listed no symbols for Release Mach-O: $path"
  fi
  local strings_output
  if ! strings_output="$(strings -a "$path" 2>/dev/null)"; then
    fail_closed "strings could not read Release Mach-O: $path"
  fi
  local otool_output
  if ! otool_output="$(otool -L "$path" 2>/dev/null)"; then
    fail_closed "otool could not read Release Mach-O: $path"
  fi

  local pattern_label label pattern
  for pattern_label in \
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
  check_output "$otool_output" '(^|[^A-Za-z0-9_])Network\.framework' "Network.framework" "$path"
  scan_url_literals "$strings_output" "$path"
}

if ! FILE_OUTPUT="$(file -b "$BINARY" 2>/dev/null)"; then
  fail_closed "file could not inspect Release binary: $BINARY"
fi
case "$FILE_OUTPUT" in
  *Mach-O*executable*) ;;
  *)
    echo "network-guard FAILED: Release binary is not a Mach-O executable: $BINARY" >&2
    exit 1
    ;;
esac

if ! FIND_OUTPUT="$(find "$APP" -type f -print 2>/dev/null)"; then
  fail_closed "find failed while scanning Release app: $APP"
fi
while IFS= read -r candidate; do
  [ -n "$candidate" ] || continue
  if [ "$(basename "$candidate")" = "Info.plist" ]; then
    scan_plist "$candidate"
  fi
  scan_macho "$candidate"
done <<<"$FIND_OUTPUT"

if [ "$SCANNED_MACHO" -eq 0 ]; then
  fail_closed "no Mach-O files found in Release app: $APP"
fi

if [ "$failed" -ne 0 ]; then
  exit 1
fi

echo "network-guard OK: Release app has no forbidden networking symbols, recording transport, ATS key or external URL literals"
