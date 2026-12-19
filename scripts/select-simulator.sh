#!/bin/sh
# Dynamically select an available iPhone simulator compatible with the iOS 26
# deployment target. No hard-coded device UDIDs.
#
# Usage:
#   scripts/select-simulator.sh                 # preferred available iPhone
#   scripts/select-simulator.sh --name "iPhone 17e"  # exact device name only
#
# Prints the selected simulator UDID on stdout.
set -eu

exact_name=""
if [ "${1:-}" = "--name" ]; then
  exact_name="${2:-}"
  if [ -z "$exact_name" ]; then
    echo "usage: select-simulator.sh [--name <device name>]" >&2
    exit 2
  fi
fi

min_major="${HERMES_MIN_IOS_MAJOR:-26}"
preferred="${HERMES_SIMULATOR_PREFERENCE:-iPhone 17e|iPhone 18 Pro Max}"

xcrun simctl list devices available -j | \
  MIN_IOS_MAJOR="$min_major" PREFERRED_NAMES="$preferred" EXACT_NAME="$exact_name" python3 -c '
import json
import os
import re
import sys

data = json.load(sys.stdin)
min_major = int(os.environ.get("MIN_IOS_MAJOR", "26"))
preferred = [p for p in os.environ.get("PREFERRED_NAMES", "").split("|") if p]
exact = os.environ.get("EXACT_NAME", "")
candidates = []
for runtime, devices in data.get("devices", {}).items():
    match = re.search(r"iOS-(\d+)(?:-(\d+))?", runtime)
    if not match:
        continue
    major = int(match.group(1))
    minor = int(match.group(2) or 0)
    if major < min_major:
        continue
    for device in devices:
        if not device.get("isAvailable", False):
            continue
        name = device.get("name", "")
        if not name.startswith("iPhone"):
            continue
        if exact and name != exact:
            continue
        rank = preferred.index(name) if name in preferred else len(preferred)
        candidates.append((-major, -minor, rank, name, device["udid"]))

candidates.sort()
if not candidates:
    target = exact if exact else "any compatible iPhone"
    sys.exit(f"No compatible available iPhone simulator found for {target} (iOS {min_major}+ required)")

print(candidates[0][4])
'
