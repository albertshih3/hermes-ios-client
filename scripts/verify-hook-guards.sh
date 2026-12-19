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

echo "== full pre-pr.sh flow in scratch with stub build tools =="
PR_REPO="$SCRATCH/prepr-repo"
FAKE_BIN="$SCRATCH/fakebin"
PR_WORK="$SCRATCH/prepr-work"
mkdir -p "$PR_REPO/scripts" "$PR_REPO/Hermes.xcodeproj" "$FAKE_BIN"
for script in pre-pr.sh sha-guard.sh select-simulator.sh check-release-fixtures.sh check-debug-fixture-control.sh; do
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
  printf 'release-only\n' > "$app/Hermes"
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
  PATH="$FAKE_BIN:$PATH" HERMES_PRE_PR_WORK_ROOT="$PR_WORK" scripts/pre-pr.sh >/dev/null
)
pr_head="$(git -C "$PR_REPO" rev-parse HEAD)"
[ "$(cat "$PR_REPO/.git/hermes-tested-sha" 2>/dev/null)" = "$pr_head" ] \
  || fail "full pre-pr flow did not record clean tested SHA"
echo "OK: full pre-pr certification flow records tested SHA"

echo dirty > "$PR_REPO/untracked-dirty.txt"
if (cd "$PR_REPO" && PATH="$FAKE_BIN:$PATH" HERMES_PRE_PR_WORK_ROOT="$PR_WORK" scripts/pre-pr.sh >/dev/null 2>&1); then
  fail "full pre-pr flow certified a dirty tree"
fi
[ ! -e "$PR_REPO/.git/hermes-tested-sha" ] || fail "failed full pre-pr flow left marker"
echo "OK: full pre-pr flow removes marker and refuses dirty tree"
rm -f "$PR_REPO/untracked-dirty.txt"

echo "All guard checks passed (scratch: ${SCRATCH})"
