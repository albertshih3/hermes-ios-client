#!/bin/bash
# Verifies local hook guards and pre-PR SHA certification guards in scratch
# repositories only. Never touches the current repository's refs, index or
# marker. Safe to run locally; exits nonzero on any failed case.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/hermes-guards.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT

REPO="$SCRATCH/repo"
REMOTE="$SCRATCH/remote.git"
HOOKS="$SCRATCH/hooks"
cp -R "$REPO_ROOT/.githooks" "$HOOKS"
cp "$REPO_ROOT/scripts/sha-guard.sh" "$SCRATCH/sha-guard.sh"

git init -q -b main "$REPO"
git init -q --bare "$REMOTE"
cd "$REPO"
git config user.email "guard-test@example.invalid"
git config user.name "Guard Test"
git config core.hooksPath "$HOOKS"
# shellcheck source=scripts/sha-guard.sh
. "$SCRATCH/sha-guard.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    fail "$label unexpectedly succeeded"
  fi
  echo "OK: $label"
}

expect_fail_message() {
  local label="$1"
  local needle="$2"
  shift 2
  local output
  if output="$("$@" 2>&1)"; then
    fail "$label unexpectedly succeeded"
  fi
  case "$output" in
    *"$needle"*) ;;
    *) fail "$label missing expected message '$needle': $output" ;;
  esac
  echo "OK: $label"
}

echo "== pre-commit =="
echo baseline > tracked.txt
git add tracked.txt
expect_fail "commit on main blocked" git commit -q -m "main commit"
git checkout -q -b feature/guards
git commit -q -m "feature baseline"
echo "OK: feature commit allowed"
git remote add origin "$REMOTE"

echo "== clean certification and pre-push =="
hermes_clear_marker
expect_fail "pre-push refuses without marker" git push -q origin feature/guards
hermes_require_clean_worktree
start_sha="$(hermes_capture_head)"
hermes_verify_unchanged "$start_sha"
hermes_record_tested_sha "$start_sha"
[ -f "$(hermes_marker_path)" ] || fail "marker was not written on clean certification"
git push -q origin feature/guards
echo "OK: verified feature push allowed"
expect_fail "push to main refspec blocked" git push -q origin feature/guards:refs/heads/main
expect_fail "delete refspec blocked" git push -q origin :feature/guards
git push -q origin feature/guards 2>/dev/null || true

echo "== dirty tree cases never certify =="
# staged
echo staged >> tracked.txt
git add tracked.txt
hermes_clear_marker
expect_fail "staged change blocks clean guard" hermes_require_clean_worktree
[ ! -e "$(hermes_marker_path)" ] || fail "staged run left marker"
expect_fail "pre-push refuses after staged dirty run" git push -q origin HEAD:refs/heads/staged-check
git restore --staged tracked.txt

# unstaged
hermes_clear_marker
expect_fail "unstaged change blocks clean guard" hermes_require_clean_worktree
[ ! -e "$(hermes_marker_path)" ] || fail "unstaged run left marker"
expect_fail "pre-push refuses after unstaged dirty run" git push -q origin HEAD:refs/heads/unstaged-check
git restore tracked.txt

# untracked
echo untracked > untracked.txt
hermes_clear_marker
expect_fail "untracked file blocks clean guard" hermes_require_clean_worktree
[ ! -e "$(hermes_marker_path)" ] || fail "untracked run left marker"
expect_fail "pre-push refuses after untracked dirty run" git push -q origin HEAD:refs/heads/untracked-check
rm -f untracked.txt

echo "== commit during testing =="
hermes_clear_marker
commit_start="$(hermes_capture_head)"
echo "during run" >> tracked.txt
git add tracked.txt
git commit -q -m "commit during run"
expect_fail "HEAD change detected after testing" hermes_verify_unchanged "$commit_start"
hermes_clear_marker
[ ! -e "$(hermes_marker_path)" ] || fail "commit-during-run left marker"
expect_fail "pre-push refuses commit-during-run SHA" git push -q origin HEAD:refs/heads/commit-during-run-check

echo "== failed run clears stale marker =="
hermes_record_tested_sha "$(hermes_capture_head)"
[ -f "$(hermes_marker_path)" ] || fail "setup marker missing"
# A new run clears the previous marker before doing work; a failure exits without certifying.
hermes_clear_marker
false || true
[ ! -e "$(hermes_marker_path)" ] || fail "failed run left stale marker"
expect_fail "pre-push refuses after failed run" git push -q origin HEAD:refs/heads/failed-run-check

echo "== tested SHA mismatch =="
hermes_clear_marker
printf '%s\n' "0000000000000000000000000000000000000000" > "$(hermes_marker_path)"
expect_fail "pre-push refuses mismatched tested SHA" git push -q origin HEAD:refs/heads/mismatch-check
expect_fail "record_tested_sha refuses wrong HEAD" hermes_record_tested_sha "0000000000000000000000000000000000000000"

echo "== record_tested_sha with dirty tree =="
hermes_clear_marker
echo "dirty record" >> tracked.txt
expect_fail "record_tested_sha refuses dirty tree" hermes_record_tested_sha "$(hermes_capture_head)"
[ ! -e "$(hermes_marker_path)" ] || fail "dirty record_tested_sha left marker"
git restore tracked.txt

echo "== release network guard =="
NG_DIR="$SCRATCH/netguard"
mkdir -p "$NG_DIR"
NETWORK_GUARD="$REPO_ROOT/scripts/check-release-network.sh"
expect_fail_message "network guard rejects missing app bundle" "app bundle not found" "$NETWORK_GUARD" "$NG_DIR/absent.app"
mkdir -p "$NG_DIR/missing/Hermes.app"
expect_fail_message "network guard rejects missing binary" "missing or unreadable" "$NETWORK_GUARD" "$NG_DIR/missing/Hermes.app"
mkdir -p "$NG_DIR/text/Hermes.app"
printf 'release-only\n' > "$NG_DIR/text/Hermes.app/Hermes"
expect_fail_message "network guard rejects text file" "not a Mach-O executable" "$NETWORK_GUARD" "$NG_DIR/text/Hermes.app"

printf 'int main(void) { return 0; }\n' | xcrun clang -x c - -o "$NG_DIR/clean-macho"
mkdir -p "$NG_DIR/clean/Hermes.app"
cp "$NG_DIR/clean-macho" "$NG_DIR/clean/Hermes.app/Hermes"
if "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app" >/dev/null 2>&1; then
  echo "OK: network guard accepts clean Mach-O"
else
  fail "network guard rejected clean Mach-O"
fi

printf 'const char *callback = "http://127.0.0.1/callback";\nconst char *allowed = "URLSession";\nint main(void) { return callback[0] == 0 || allowed[0] == 0; }\n' | xcrun clang -x c - -framework CFNetwork -Wl,-needed_framework,CFNetwork -o "$NG_DIR/allowed-macho"
mkdir -p "$NG_DIR/allowed/Hermes.app"
cp "$NG_DIR/allowed-macho" "$NG_DIR/allowed/Hermes.app/Hermes"
cat > "$NG_DIR/allowed/Hermes.app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Hermes</string></dict></plist>
PLIST
if "$NETWORK_GUARD" "$NG_DIR/allowed/Hermes.app" >/dev/null 2>&1; then
  echo "OK: network guard accepts URLSession, CFNetwork and exact callback literal"
else
  fail "network guard rejected allowed URLSession/CFNetwork/callback app"
fi

printf '#include <sys/socket.h>\nint main(void) { return socket(0, 0, 0); }\n' | xcrun clang -x c - -o "$NG_DIR/net-macho"
mkdir -p "$NG_DIR/net/Hermes.app"
cp "$NG_DIR/net-macho" "$NG_DIR/net/Hermes.app/Hermes"
expect_fail_message "network guard rejects Mach-O importing socket" "socket/connect symbol" "$NETWORK_GUARD" "$NG_DIR/net/Hermes.app"

for forbidden in getaddrinfo CFSocket CFStream NWConnection; do
  printf 'const char *forbidden = "%s"; int main(void) { return forbidden[0] == 0; }\n' "$forbidden" | xcrun clang -x c - -O0 -o "$NG_DIR/$forbidden-macho"
  mkdir -p "$NG_DIR/$forbidden/Hermes.app"
  cp "$NG_DIR/$forbidden-macho" "$NG_DIR/$forbidden/Hermes.app/Hermes"
  expect_fail_message "network guard rejects $forbidden" "$forbidden" "$NETWORK_GUARD" "$NG_DIR/$forbidden/Hermes.app"
done

printf 'const char *name = "RecordingGatewayTransport"; int main(void) { return name[0] == 0; }\n' | xcrun clang -x c - -O0 -o "$NG_DIR/record-macho"
mkdir -p "$NG_DIR/record/Hermes.app"
cp "$NG_DIR/record-macho" "$NG_DIR/record/Hermes.app/Hermes"
expect_fail_message "network guard rejects recording transport name" "RecordingGatewayTransport" "$NETWORK_GUARD" "$NG_DIR/record/Hermes.app"

mkdir -p "$NG_DIR/framework/Hermes.app/Frameworks/Bad.framework"
cp "$NG_DIR/clean-macho" "$NG_DIR/framework/Hermes.app/Hermes"
cp "$NG_DIR/net-macho" "$NG_DIR/framework/Hermes.app/Frameworks/Bad.framework/Bad"
expect_fail_message "network guard rejects networking Mach-O in Frameworks" "socket/connect symbol" "$NETWORK_GUARD" "$NG_DIR/framework/Hermes.app"

printf 'typedef struct nw_connection_s *nw_connection_t;\nnw_connection_t nw_connection_create(void *, void *);\nint main(void) { return nw_connection_create(0, 0) != 0; }\n' | xcrun clang -x c - -framework Network -o "$NG_DIR/nw-macho"
mkdir -p "$NG_DIR/nw/Hermes.app"
cp "$NG_DIR/nw-macho" "$NG_DIR/nw/Hermes.app/Hermes"
expect_fail_message "network guard rejects nw_connection_create import" "nw_ found" "$NETWORK_GUARD" "$NG_DIR/nw/Hermes.app"

printf 'int main(void) { return 0; }\n' | xcrun clang -x c - -framework Network -Wl,-needed_framework,Network -o "$NG_DIR/linked-network-macho"
mkdir -p "$NG_DIR/linked-network/Hermes.app"
cp "$NG_DIR/linked-network-macho" "$NG_DIR/linked-network/Hermes.app/Hermes"
expect_fail_message "network guard rejects Mach-O linked to Network framework" "Network.framework" "$NETWORK_GUARD" "$NG_DIR/linked-network/Hermes.app"

printf 'const char *url = "https://evil.example/steal"; int main(void) { return url[0] == 0; }\n' | xcrun clang -x c - -O0 -o "$NG_DIR/url-macho"
mkdir -p "$NG_DIR/url/Hermes.app"
cp "$NG_DIR/url-macho" "$NG_DIR/url/Hermes.app/Hermes"
expect_fail_message "network guard rejects external URL literal" "URL literal with host" "$NETWORK_GUARD" "$NG_DIR/url/Hermes.app"

printf 'const char *url = "wss://chat.example/api/ws"; int main(void) { return url[0] == 0; }\n' | xcrun clang -x c - -O0 -o "$NG_DIR/wsurl-macho"
mkdir -p "$NG_DIR/wsurl/Hermes.app"
cp "$NG_DIR/wsurl-macho" "$NG_DIR/wsurl/Hermes.app/Hermes"
expect_fail_message "network guard rejects wss URL literal" "URL literal with host" "$NETWORK_GUARD" "$NG_DIR/wsurl/Hermes.app"

printf 'const char url[] __attribute__((used, section("__DATA,__foo"))) = "https://evil.example/outside";\nint main(void) { return url[0] == 0; }\n' | xcrun clang -x c - -O0 -o "$NG_DIR/sectionurl-macho"
mkdir -p "$NG_DIR/sectionurl/Hermes.app"
cp "$NG_DIR/sectionurl-macho" "$NG_DIR/sectionurl/Hermes.app/Hermes"
expect_fail_message "network guard rejects URL literal outside cstring section" "URL literal with host" "$NETWORK_GUARD" "$NG_DIR/sectionurl/Hermes.app"

mkdir -p "$NG_DIR/ats/Hermes.app"
cp "$NG_DIR/clean-macho" "$NG_DIR/ats/Hermes.app/Hermes"
cat > "$NG_DIR/ats/Hermes.app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Hermes</string><key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict></dict></plist>
PLIST
expect_fail_message "network guard rejects ATS key in Info.plist" "NSAppTransportSecurity" "$NETWORK_GUARD" "$NG_DIR/ats/Hermes.app"

mkdir -p "$NG_DIR/badplist/Hermes.app"
cp "$NG_DIR/clean-macho" "$NG_DIR/badplist/Hermes.app/Hermes"
printf 'not a plist\n' > "$NG_DIR/badplist/Hermes.app/Info.plist"
expect_fail_message "network guard fails closed on unreadable Info.plist" "plutil could not read Release Info.plist" "$NETWORK_GUARD" "$NG_DIR/badplist/Hermes.app"

FIND_FAIL_BIN="$NG_DIR/findfail-bin"
mkdir -p "$FIND_FAIL_BIN"
cat > "$FIND_FAIL_BIN/find" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$FIND_FAIL_BIN/find"
expect_fail_message "network guard fails closed on find error" "find failed" env PATH="$FIND_FAIL_BIN:$PATH" "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app"

GREP_FAIL_BIN="$NG_DIR/grepfail-bin"
mkdir -p "$GREP_FAIL_BIN"
cat > "$GREP_FAIL_BIN/grep" <<'STUB'
#!/bin/sh
for arg in "$@"; do
  if [ "$arg" = "-Eq" ]; then
    exit 2
  fi
done
exec /usr/bin/grep "$@"
STUB
chmod +x "$GREP_FAIL_BIN/grep"
expect_fail_message "network guard fails closed on grep error" "grep failed while scanning Release Mach-O" env PATH="$GREP_FAIL_BIN:$PATH" "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app"

URL_GREP_FAIL_BIN="$NG_DIR/urlgrepfail-bin"
mkdir -p "$URL_GREP_FAIL_BIN"
cat > "$URL_GREP_FAIL_BIN/grep" <<'STUB'
#!/bin/sh
for arg in "$@"; do
  if [ "$arg" = "-Eo" ]; then
    exit 2
  fi
done
exec /usr/bin/grep "$@"
STUB
chmod +x "$URL_GREP_FAIL_BIN/grep"
expect_fail_message "network guard fails closed on URL scan grep error" "grep failed while scanning URL literals" env PATH="$URL_GREP_FAIL_BIN:$PATH" "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app"

for tool in file nm strings otool; do
  TOOL_FAIL_BIN="$NG_DIR/${tool}fail-bin"
  mkdir -p "$TOOL_FAIL_BIN"
  cat > "$TOOL_FAIL_BIN/$tool" <<STUB
#!/bin/sh
exit 1
STUB
  chmod +x "$TOOL_FAIL_BIN/$tool"
  expect_fail_message "network guard fails closed on $tool error" "$tool could not" env PATH="$TOOL_FAIL_BIN:$PATH" "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app"
done

NM_EMPTY_BIN="$NG_DIR/nmempty-bin"
mkdir -p "$NM_EMPTY_BIN"
cat > "$NM_EMPTY_BIN/nm" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "$NM_EMPTY_BIN/nm"
expect_fail_message "network guard fails closed on empty symbol table" "nm listed no symbols" env PATH="$NM_EMPTY_BIN:$PATH" "$NETWORK_GUARD" "$NG_DIR/clean/Hermes.app"

CLEAN_MACHO="$NG_DIR/clean-macho"

 echo "== full pre-pr.sh flow in scratch with stub build tools =="
PR_REPO="$SCRATCH/prepr-repo"
FAKE_BIN="$SCRATCH/fakebin"
PR_WORK="$SCRATCH/prepr-work"
mkdir -p "$PR_REPO/scripts" "$PR_REPO/Hermes.xcodeproj" "$FAKE_BIN"
for script in pre-pr.sh sha-guard.sh select-simulator.sh check-release-fixtures.sh check-release-network.sh check-debug-fixture-control.sh; do
  cp "$REPO_ROOT/scripts/$script" "$PR_REPO/scripts/$script"
done
chmod +x "$PR_REPO"/scripts/*.sh
echo placeholder > "$PR_REPO/Hermes.xcodeproj/project.pbxproj"

cat > "$FAKE_BIN/xcrun" <<'STUB'
#!/bin/sh
if [ "$1" = "simctl" ] && [ "$2" = "list" ] && [ "$3" = "devices" ]; then
  cat <<'JSON'
{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"FAKE-17E","name":"iPhone 17e","isAvailable":true},{"udid":"FAKE-18PM","name":"iPhone 18 Pro Max","isAvailable":true}]}}
JSON
  exit 0
fi
exit 0
STUB

cat > "$FAKE_BIN/xcodebuild" <<'STUB'
#!/bin/bash
args=("$@")
dd=""
config="Debug"
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    -derivedDataPath) dd="${args[$((i+1))]}";;
    -configuration) config="${args[$((i+1))]}";;
  esac
done
[ -n "$dd" ] || { echo "fake xcodebuild missing derivedDataPath" >&2; exit 1; }
app="$dd/Build/Products/${config}-iphonesimulator/Hermes.app"
mkdir -p "$app"
if [ "$config" = "Debug" ]; then
  printf 'HERMES_FIXTURE_EXCLUSION_MARKER Mint Keeper Offline fixture reply\n' > "$app/Hermes"
else
  cp "$CLEAN_MACHO" "$app/Hermes"
fi
exit 0
STUB
chmod +x "$FAKE_BIN/xcrun" "$FAKE_BIN/xcodebuild"

git init -q -b feature/prepr "$PR_REPO"
git -C "$PR_REPO" config user.email "guard-test@example.invalid"
git -C "$PR_REPO" config user.name "Guard Test"
git -C "$PR_REPO" config core.hooksPath "$HOOKS"
git -C "$PR_REPO" add scripts Hermes.xcodeproj
git -C "$PR_REPO" commit -q -m "pre-pr baseline"

(
  cd "$PR_REPO"
  PATH="$FAKE_BIN:$PATH" HERMES_PRE_PR_WORK_ROOT="$PR_WORK" CLEAN_MACHO="$CLEAN_MACHO" scripts/pre-pr.sh >/dev/null
)
pr_head="$(git -C "$PR_REPO" rev-parse HEAD)"
[ "$(cat "$PR_REPO/.git/hermes-tested-sha" 2>/dev/null)" = "$pr_head" ] \
  || fail "full pre-pr flow did not record clean tested SHA"
echo "OK: full pre-pr certification flow records tested SHA"

echo dirty > "$PR_REPO/untracked-dirty.txt"
if (cd "$PR_REPO" && PATH="$FAKE_BIN:$PATH" HERMES_PRE_PR_WORK_ROOT="$PR_WORK" CLEAN_MACHO="$CLEAN_MACHO" scripts/pre-pr.sh >/dev/null 2>&1); then
  fail "full pre-pr flow certified a dirty tree"
fi
[ ! -e "$PR_REPO/.git/hermes-tested-sha" ] || fail "failed full pre-pr flow left marker"
echo "OK: full pre-pr flow removes marker and refuses dirty tree"
rm -f "$PR_REPO/untracked-dirty.txt"

echo "All guard checks passed (scratch: ${SCRATCH})"
