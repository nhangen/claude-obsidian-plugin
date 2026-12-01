#!/usr/bin/env bash
# Exercises the gh pr merge capture path (issue #308).
#
# A PR merge is born on GitHub's side: the local HEAD may not move during the
# call, the merge sha may never exist locally, and GitHub authors the commit
# under its own committer email — so the HEAD-comparison gate, the reflog
# provenance filter (#72) and the committer-identity check all reject it. The
# gh path therefore trusts gh for state, merge sha, merger identity, title and
# URL, and must never touch the reflog or HEAD logic. Each case below names
# which gate it is about, and a mutant that bypasses the mergedBy gate (or
# consults the reflog) fails the suite instead of passing it.
#
# Both binaries are stubbed: git so no real repository is needed, gh so the PR
# state is controlled exactly. Every gh call is traced, so negative cases can
# assert which question gh was never asked — silence alone cannot distinguish
# a correct skip from a hook that died on line one.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.."
SCRIPT="${ROOT_DIR}/scripts/commit-capture.sh"
BIN_DIR=""
STATE_HOME=""
CFG_FILE=""
VAULT_DIR=""
REPO_DIR=""
TRACE_FILE=""

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [ -n "$BIN_DIR" ] && rm -rf "$BIN_DIR"
  [ -n "$STATE_HOME" ] && rm -rf "$STATE_HOME"
  [ -n "$CFG_FILE" ] && rm -f "$CFG_FILE"
  [ -n "$VAULT_DIR" ] && rm -rf "$VAULT_DIR"
  [ -n "$REPO_DIR" ] && rm -rf "$REPO_DIR"
  [ -n "$TRACE_FILE" ] && rm -f "$TRACE_FILE"
}
trap cleanup EXIT

MERGE_SHA="aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"
OTHER_SHA="1122334455667788990011223344556677889900112233445566778899001122"

# A real directory: the gh path cds into the resolved repo dir before calling
# gh, so unlike the git-only paths this one needs the directory to exist.
REPO_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cc-gh-repo-XXXXXX")"
TRACE_FILE="$(mktemp "${TMPDIR:-/tmp}/cc-gh-trace-XXXXXX")"

BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cc-gh-bin-XXXXXX")"

# The PR JSON the gh stub answers with is rewritten per case.
PR_JSON_FILE="$(mktemp "${TMPDIR:-/tmp}/cc-gh-json-XXXXXX")"
trap 'rm -f "$PR_JSON_FILE"' EXIT

cat > "${BIN_DIR}/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "gh \$*" >> "${TRACE_FILE}"
case "\$*" in
  "pr view "*) cat "${PR_JSON_FILE}" ;;
  "api user --jq .login") printf 'mergeuser\n' ;;
  *) exit 99 ;;
esac
STUB
chmod +x "${BIN_DIR}/gh"

cat > "${BIN_DIR}/git" <<STUB
#!/usr/bin/env bash
# Real git accepts -C <dir> before the subcommand and strips it before dispatch;
# the hook records the -C value, so the argv must match the stripped form.
if [ "\$1" = "-C" ]; then shift 2; fi
printf '%s\n' "git \$*" >> "${TRACE_FILE}"
case "\$*" in
  "rev-parse --show-toplevel") echo "${REPO_DIR}" ;;
  "rev-parse --git-common-dir") echo "${REPO_DIR}/.git" ;;
  "rev-parse HEAD") echo 0123456789abcdef0123456789abcdef01234567 ;;
  *) echo "unexpected git argv: \$*" >&2; exit 99 ;;
esac
STUB
chmod +x "${BIN_DIR}/git"

STATE_HOME="$(mktemp -d "${TMPDIR:-/tmp}/cc-gh-state-XXXXXX")"
CFG_FILE="$(mktemp "${TMPDIR:-/tmp}/cc-gh-config-XXXXXX")"
VAULT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cc-gh-vault-XXXXXX")"
printf -- '---\nvault_path: %s\n---\n' "$VAULT_DIR" > "$CFG_FILE"

# Merged by the gh account on this machine, squash merge of PR 123.
write_pr() {
  local state="$1" sha="$2" who="$3"
  python3 - "$PR_JSON_FILE" "$state" "$sha" "$who" <<'PY'
import json, sys
path, state, sha, who = sys.argv[1:]
merge_commit = {"oid": sha} if sha != "null" else None
merged_by = {"login": who} if who != "null" else None
json.dump({
    "number": 123,
    "state": state,
    "mergeCommit": merge_commit,
    "mergedBy": merged_by,
    "url": "https://github.com/nhangen/claude-obsidian-plugin/pull/123",
    "title": "Test title for #123",
    "baseRefName": "master",
    "files": [{"name": "scripts/keeper-core"}, {"name": "tests/x.sh"}],
}, open(path, "w"))
PY
}

# The post-hook only captures when the PreToolUse sibling left a snapshot for
# this exact payload; seed one whose root matches the stub's toplevel.
run_hook() {
  local payload="$1"
  local key
  key="$(
    . "${ROOT_DIR}/scripts/lib/commit-capture-parse.sh"
    cc_snapshot_key "$payload"
  )"
  rm -rf "${STATE_HOME:?}/claude-obsidian"
  : > "$TRACE_FILE"
  mkdir -p "${STATE_HOME}/claude-obsidian/pre-commit-head"
  printf 'sha=1111111111111111111111111111111111111111\nroot=%s\nintent=\n' "$REPO_DIR" \
    > "${STATE_HOME}/claude-obsidian/pre-commit-head/${key}"
  printf '%s' "$payload" | PATH="${BIN_DIR}:$PATH" OBSIDIAN_LOCAL_MD="$CFG_FILE" \
    XDG_STATE_HOME="$STATE_HOME" bash "$SCRIPT" 2>/dev/null || true
}

run_hook_stderr() {
  local payload="$1" err
  err="$(mktemp)"
  printf '%s' "$payload" | PATH="${BIN_DIR}:$PATH" OBSIDIAN_LOCAL_MD="$CFG_FILE" \
    XDG_STATE_HOME="$STATE_HOME" bash "$SCRIPT" 2>"$err"
  [ -s "$err" ] && { local e; e="$(cat "$err")"; rm -f "$err"; fail "hook wrote to stderr: $e"; }
  rm -f "$err"
}

gh_asked() { grep -qxF "gh $1" "$TRACE_FILE"; }
gh_not_asked() { ! grep -qxF "gh $1" "$TRACE_FILE"; }

MERGE_CMD='{"tool_input":{"command":"gh pr merge 123 --squash --delete-branch"},"tool_response":{}}'
MERGE_CMD_NO_NUM='{"tool_input":{"command":"gh pr merge --squash"},"tool_response":{}}'

# --- 1. a self-merged PR is captured ------------------------------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"hash=$MERGE_SHA"*) : ;;
  *) fail "self-merged PR not captured"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in
  *ticket=123*) : ;;
  *) fail "merge capture lost the PR number as ticket"$'\n'"got: $OUT" ;;
esac
case "$OUT" in
  *org_repo=nhangen/claude-obsidian-plugin*) : ;;
  *) fail "org_repo must come from the PR URL, not the remote or directory"$'\n'"got: $OUT" ;;
esac
case "$OUT" in
  *"msg=PR #123 merged: Test title for #123"*) : ;;
  *) fail "merge capture lost the PR title as msg"$'\n'"got: $OUT" ;;
esac
case "$OUT" in
  *"files=scripts/keeper-core,tests/x.sh"*) : ;;
  *) fail "merge capture lost the changed files"$'\n'"got: $OUT" ;;
esac
gh_asked "pr view 123 --json number,state,mergeCommit,mergedBy,url,title,baseRefName,files" \
  || fail "the gh path never asked gh for the PR state"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"
gh_asked "api user --jq .login" \
  || fail "the gh path never attributed the merge to the gh account"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# --- 2. a merge not landed yet (queued, pending checks) is not captured -------
write_pr OPEN "null" "null"
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"not captured — PR #123: merge not landed"*) : ;;
  *) fail "queued merge was captured or misreported"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in
  *hash=*) fail "a queued merge produced a capture record" ;;
esac

# --- 3. someone else's merge is not captured ----------------------------------
write_pr MERGED "$OTHER_SHA" someonelse
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"not captured — PR #123 was merged by someonelse"*) : ;;
  *) fail "another user's merge was captured or misreported"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in
  *hash=*) fail "another user's merge produced a capture record" ;;
esac

# --- 4. no PR number: gh resolves the current branch's PR ---------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(run_hook "$MERGE_CMD_NO_NUM")"
case "$OUT" in
  *"hash=$MERGE_SHA"*) : ;;
  *) fail "gh pr merge without a number not captured"$'\n'"got: ${OUT:-<empty>}" ;;
esac
gh_asked "pr view --json number,state,mergeCommit,mergedBy,url,title,baseRefName,files" \
  || fail "numberless gh pr merge never asked gh for the current PR"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# --- 5. non-merge gh calls stay silent ---------------------------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(run_hook '{"tool_input":{"command":"gh pr list"},"tool_response":{}}')"
[ -z "$OUT" ] || fail "gh pr list produced output: $OUT"
gh_not_asked "pr view" \
  || fail "gh pr list reached the gh pr view path"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# --- 6. silent paths are clean exits, not crashes -----------------------------
write_pr OPEN "null" "null"
run_hook_stderr "$MERGE_CMD"

printf 'ok   commit-capture-gh-merge.sh (gh pr merge capture: attribution, queued, foreign merges)\n'
