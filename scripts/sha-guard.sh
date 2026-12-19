#!/bin/bash
# Shared tested-SHA guard helpers. Sourced by scripts/pre-pr.sh and exercised
# in scratch repositories by scripts/verify-hook-guards.sh.
#
# Marker lives in the real git dir so worktrees work:
#   $(git rev-parse --git-dir)/hermes-tested-sha

hermes_git_dir() {
    git rev-parse --git-dir
}

hermes_marker_path() {
    printf '%s/hermes-tested-sha' "$(hermes_git_dir)"
}

hermes_clear_marker() {
    local marker
    marker="$(hermes_marker_path)"
    rm -f "$marker"
}

hermes_worktree_is_clean() {
    [ -z "$(git status --porcelain)" ]
}

hermes_require_clean_worktree() {
    if ! hermes_worktree_is_clean; then
        echo "pre-pr: refusing to certify: working tree has staged, unstaged or untracked changes." >&2
        echo "pre-pr: commit or clean the tree, or run with HERMES_SKIP_TESTED_MARKER=1 for verification only (never certified)." >&2
        return 1
    fi
}

hermes_capture_head() {
    git rev-parse --verify HEAD
}

hermes_verify_unchanged() {
    local start_sha="${1:-}"
    local current_sha
    if [ -z "$start_sha" ]; then
        echo "pre-pr: missing start SHA for verification." >&2
        return 1
    fi
    current_sha="$(hermes_capture_head)" || return 1
    if [ "$current_sha" != "$start_sha" ]; then
        echo "pre-pr: HEAD changed during testing (started ${start_sha}, now ${current_sha})." >&2
        return 1
    fi
    if ! hermes_worktree_is_clean; then
        echo "pre-pr: working tree changed during testing." >&2
        return 1
    fi
}

hermes_record_tested_sha() {
    local start_sha="${1:-}"
    if [ -z "$start_sha" ]; then
        echo "pre-pr: refusing to record an empty tested SHA." >&2
        return 1
    fi
    hermes_require_clean_worktree || return 1
    local current_sha
    current_sha="$(hermes_capture_head)" || return 1
    if [ "$current_sha" != "$start_sha" ]; then
        echo "pre-pr: refusing to record tested SHA; HEAD moved during run." >&2
        return 1
    fi
    printf '%s\n' "$start_sha" > "$(hermes_marker_path)"
}
