#!/usr/bin/env bash
# Exercises the gh pr merge capture path (issue #308).
#
# A PR merge is born on GitHub's side: the local HEAD may not move during the
# call, the merge sha may never exist locally, and GitHub authors the commit
# under its own committer email — so the HEAD-comparison gate, the reflog
# provenance filter (#72) and the committer-identity check all reject it. The
# gh path therefore trusts gh for state, merge sha, merger identity, title and
# URL, and must never touch the reflog or HEAD logic. Each case below names
# which gate it is about. The fixture reproduces what production sees: HEAD
# does not move during the call, and the reflog does not contain the merge sha,
# so a mutant that bypasses the mergedBy gate, re-enables the HEAD-equality
# gate, or consults the reflog fails the suite instead of passing it.
#
# Most cases stub both binaries. The branch-deletion case uses a real local Git
# repository and a gh stub. Every gh call is traced, so negative cases can
# assert which question gh was never asked — silence alone cannot distinguish
# a correct skip from a hook that died on line one.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.."
SCRIPT="${ROOT_DIR}/scripts/commit-capture.sh"
PRE="${ROOT_DIR}/scripts/commit-capture-pre.sh"
BIN_DIR=""
STATE_HOME=""
CFG_FILE=""
VAULT_DIR=""
REPO_DIR=""
TRACE_FILE=""
PR_JSON_FILE=""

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
  [ -n "$PR_JSON_FILE" ] && rm -f "$PR_JSON_FILE"
  return 0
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
LOCAL_HEAD="0123456789abcdef0123456789abcdef01234567"

cat > "${BIN_DIR}/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "gh \$*" >> "${TRACE_FILE}"
case "\$*" in
  "pr merge --delete-branch")
    [ -n "\${GH_STUB_REQUIRED_SELECTOR:-}" ] || exit 99
    [ "\$(git symbolic-ref --quiet HEAD)" = "refs/heads/\$GH_STUB_REQUIRED_SELECTOR" ] || exit 1
    git switch --quiet master && git branch --quiet -d "\$GH_STUB_REQUIRED_SELECTOR" ;;
  "pr view "*)
    if [ -n "\${GH_STUB_VIEW_FAIL:-}" ]; then echo "HTTP 401: Bad credentials" >&2; exit 1; fi
    if [ -n "\${GH_STUB_REQUIRED_SELECTOR:-}" ] && [ "\$3" != "\$GH_STUB_REQUIRED_SELECTOR" ]; then
      echo "no PR for selector \$3" >&2; exit 1
    fi
    cat "${PR_JSON_FILE}" ;;
  "api user --jq .login")
    if [ -n "\${GH_STUB_USER_FAIL:-}" ]; then echo "HTTP 401: Bad credentials" >&2; exit 1; fi
    printf 'mergeuser\n' ;;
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
  "rev-parse HEAD") echo ${LOCAL_HEAD} ;;
  "reflog show --format=%H %gs") echo "${LOCAL_HEAD} commit: unrelated local work" ;;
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
  local url="${4-https://github.com/nhangen/claude-obsidian-plugin/pull/123}" nfiles="${5:-0}"
  python3 - "$PR_JSON_FILE" "$state" "$sha" "$who" "$url" "$nfiles" <<'PY'
import json, sys
from datetime import datetime, timezone
path, state, sha, who, url, nfiles = sys.argv[1:]
merge_commit = {"oid": sha} if sha != "null" else None
merged_by = {"login": who} if who != "null" else None
merged_at = (
    datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    if state == "MERGED" and sha != "null"
    else None
)
files = [{"name": "scripts/keeper-core"}, {"name": "tests/x.sh"}]
if int(nfiles):
    files = [{"name": f"f{i}.txt"} for i in range(int(nfiles))]
json.dump({
    "number": 123,
    "state": state,
    "mergeCommit": merge_commit,
    "mergedAt": merged_at,
    "mergedBy": merged_by,
    "url": url,
    "title": "Test title for #123",
    "baseRefName": "master",
    "files": files,
}, open(path, "w"))
PY
}

write_pr_merged_at() {
  local merged_at="$1"
  python3 - "$PR_JSON_FILE" "$merged_at" <<'PY'
import json, sys
path, merged_at = sys.argv[1:]
data = json.load(open(path))
data["mergedAt"] = None if merged_at == "null" else merged_at
json.dump(data, open(path, "w"))
PY
}

# The post-hook only captures when the PreToolUse sibling left a snapshot for
# this exact payload; seed one whose root matches the stub's toplevel and whose
# sha is the stub's HEAD, because a gh pr merge leaves the local tip unmoved.
seed_snapshot() {
  local payload="$1" snapshot_epoch="${2:-}"
  local key
  key="$(
    . "${ROOT_DIR}/scripts/lib/commit-capture-parse.sh"
    cc_snapshot_key "$payload"
  )"
  rm -rf "${STATE_HOME:?}/claude-obsidian"
  : > "$TRACE_FILE"
  mkdir -p "${STATE_HOME}/claude-obsidian/pre-commit-head"
  local snapshot="${STATE_HOME}/claude-obsidian/pre-commit-head/${key}"
  printf 'sha=%s\nroot=%s\nintent=\n' "$LOCAL_HEAD" "$REPO_DIR" > "$snapshot"
  if [ "$snapshot_epoch" = symlink ]; then
    mv "$snapshot" "$STATE_HOME/snapshot-source"
    ln -s "$STATE_HOME/snapshot-source" "$snapshot"
  elif [ -n "$snapshot_epoch" ]; then
    python3 - "$snapshot" "$snapshot_epoch" <<'PYTHON'
import os, sys
timestamp = int(sys.argv[2])
os.utime(sys.argv[1], (timestamp, timestamp))
PYTHON
  fi
}

run_hook() {
  local payload="$1"
  seed_snapshot "$payload" "${2:-}"
  printf '%s' "$payload" | PATH="${BIN_DIR}:$PATH" OBSIDIAN_LOCAL_MD="$CFG_FILE" \
    XDG_STATE_HOME="$STATE_HOME" bash "$SCRIPT" 2>/dev/null || true
}

processing_left() {
  find "${STATE_HOME}/claude-obsidian/pre-commit-processing" \
    \( -type f -o -type l \) -print 2>/dev/null | grep -q .
}

terminal_has() {
  grep -rqF "$1" "${STATE_HOME}/claude-obsidian/pre-commit-terminal" 2>/dev/null
}

run_hook_stderr() {
  local payload="$1" err
  seed_snapshot "$payload"
  err="$(mktemp)"
  printf '%s' "$payload" | PATH="${BIN_DIR}:$PATH" OBSIDIAN_LOCAL_MD="$CFG_FILE" \
    XDG_STATE_HOME="$STATE_HOME" bash "$SCRIPT" 2>"$err" >/dev/null
  [ -s "$err" ] && { local e; e="$(cat "$err")"; rm -f "$err"; fail "hook wrote to stderr: $e"; }
  rm -f "$err"
}

gh_asked() { grep -qxF "gh $1" "$TRACE_FILE"; }
gh_not_asked() { ! grep -qxF "gh $1" "$TRACE_FILE"; }

MERGE_CMD='{"tool_input":{"command":"gh pr merge 123 --squash --delete-branch"},"tool_response":{}}'
MERGE_CMD_NO_NUM='{"tool_input":{"command":"gh pr merge --squash"},"tool_response":{}}'
PV_JSON="--json number,state,mergeCommit,mergedAt,mergedBy,url,title,baseRefName,files"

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
gh_asked "pr view 123 $PV_JSON" \
  || fail "the gh path never asked gh for the PR state"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"
gh_asked "api user --jq .login" \
  || fail "the gh path never attributed the merge to the gh account"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"
grep -q '^git reflog' "$TRACE_FILE" \
  && fail "the gh path read the reflog"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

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

# --- 4. an older snapshot leaves selection to gh ----------------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(run_hook "$MERGE_CMD_NO_NUM")"
case "$OUT" in
  *"hash=$MERGE_SHA"*) : ;;
  *) fail "gh pr merge without a number not captured"$'\n'"got: ${OUT:-<empty>}" ;;
esac
gh_asked "pr view $PV_JSON" \
  || fail "numberless gh pr merge never asked gh for the current PR"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# A matching tag makes Git's shortened symbolic ref ambiguous. The PR selector
# still needs the branch's name after gh switches to master and deletes it.
(
  rm -rf "${STATE_HOME:?}/claude-obsidian"
  : > "$TRACE_FILE"
  mkdir "$BIN_DIR/gh-only" "$REPO_DIR/delete-branch"
  ln -s ../gh "$BIN_DIR/gh-only/gh"
  export PATH="$BIN_DIR/gh-only:$PATH" OBSIDIAN_LOCAL_MD="$CFG_FILE" XDG_STATE_HOME="$STATE_HOME"
  export GH_STUB_REQUIRED_SELECTOR=feature/merged
  cd "$REPO_DIR/delete-branch"
  git init --quiet --initial-branch=master
  git config core.hooksPath /dev/null
  git config core.warnAmbiguousRefs true
  git -c user.name=Tester -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet --allow-empty -m 'base commit'
  git switch --quiet -c "$GH_STUB_REQUIRED_SELECTOR"
  git -c tag.gpgSign=false tag "$GH_STUB_REQUIRED_SELECTOR"
  PAYLOAD='{"tool_use_id":"remove-current-branch","tool_input":{"command":"gh pr merge --delete-branch"},"tool_response":{}}'
  printf '%s' "$PAYLOAD" | bash "$PRE"
  gh pr merge --delete-branch
  [ "$(git symbolic-ref HEAD)" = refs/heads/master ] || fail "merge did not check out the base branch"
  write_pr MERGED "$MERGE_SHA" mergeuser
  OUT="$(printf '%s' "$PAYLOAD" | bash "$SCRIPT")"
  case "$OUT" in
    *"hash=$MERGE_SHA"*) : ;;
    *) fail "numberless --delete-branch merge did not capture using the pre-hook branch"$'\n'"got: ${OUT:-<empty>}" ;;
  esac
  gh_asked "pr view feature/merged $PV_JSON" \
    || fail "numberless --delete-branch merge did not ask gh about the pre-hook branch"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"
)

# --- 5. non-merge gh calls stay silent ---------------------------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(run_hook '{"tool_input":{"command":"gh pr list"},"tool_response":{}}')"
[ -z "$OUT" ] || fail "gh pr list produced output: $OUT"
gh_not_asked "pr view" \
  || fail "gh pr list reached the gh pr view path"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# --- 6. silent paths are clean exits, not crashes -----------------------------
write_pr OPEN "null" "null"
run_hook_stderr "$MERGE_CMD"
gh_asked "pr view 123 $PV_JSON" \
  || fail "the stderr case never reached the gh path"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"

# --- 7. the PR selector is found wherever it sits, and --repo is forwarded ----
# A bare `gh pr view` resolves the *current branch's* PR, so a selector the
# parser misses can attribute a different merged PR to this call.
selector_case() {
  local cmd="$1" want="$2"
  write_pr MERGED "$MERGE_SHA" mergeuser
  OUT="$(run_hook "{\"tool_input\":{\"command\":\"$cmd\"},\"tool_response\":{}}")"
  gh_asked "pr view $want $PV_JSON" \
    || fail "\`$cmd\` did not ask gh about the PR it merged (want: pr view $want)"$'\n'"trace:"$'\n'"$(cat "$TRACE_FILE")"
  case "$OUT" in
    *"hash=$MERGE_SHA"*) : ;;
    *) fail "\`$cmd\` was not captured"$'\n'"got: ${OUT:-<empty>}" ;;
  esac
}
selector_case "gh pr merge --squash 123" "123"
selector_case "gh pr merge --squash --delete-branch 123" "123"
selector_case "gh pr merge --subject release 123" "123"
selector_case "gh pr merge -R o/r 123" "123 --repo o/r"
selector_case "gh pr merge --repo o/r 123 --squash" "123 --repo o/r"
selector_case "gh pr merge 12 -R other/repo" "12 --repo other/repo"
selector_case "gh pr merge https://github.com/o/r/pull/123" "https://github.com/o/r/pull/123"
selector_case "gh pr merge my-branch --squash" "my-branch"
selector_case "gh -R o/r pr merge 123" "123 --repo o/r"
selector_case "gh --repo=o/r pr merge 9" "9 --repo o/r"
selector_case "gh pr merge -Ro/r 5" "5 --repo o/r"
selector_case "gh pr merge 7 --repo=o/r" "7 --repo o/r"
selector_case "gh pr -R o/r merge 9" "9 --repo o/r"

# --- 8. decided non-captures archive the snapshot; lost captures retain it ----
# A queued or foreign merge is a definite "nothing to capture", so leaving the
# snapshot behind would surface as an unresolved commit forever.
write_pr OPEN "null" "null"
run_hook "$MERGE_CMD" >/dev/null
processing_left && fail "a queued merge left its snapshot as unresolved commit evidence"
terminal_has gh_merge_not_captured || fail "a queued merge was not archived as a decided non-capture"
write_pr MERGED "$OTHER_SHA" someonelse
run_hook "$MERGE_CMD" >/dev/null
processing_left && fail "a foreign merge left its snapshot as unresolved commit evidence"
write_pr CLOSED "$OTHER_SHA" mergeuser
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"not captured — PR #123: merge not landed yet (state: CLOSED)"*) : ;;
  *) fail "a closed PR with a merge sha was not rejected"$'\n'"got: ${OUT:-<empty>}" ;;
esac

# --- 9. gh failures say why, and keep the evidence ----------------------------
write_pr MERGED "$MERGE_SHA" mergeuser
OUT="$(GH_STUB_VIEW_FAIL=1 run_hook "$MERGE_CMD")"
case "$OUT" in
  *"could not read PR state via gh"*"HTTP 401"*) : ;;
  *) fail "a failed gh pr view did not report gh's reason"$'\n'"got: ${OUT:-<empty>}" ;;
esac
processing_left || fail "a failed gh pr view discarded the evidence of a possibly missed capture"
OUT="$(GH_STUB_USER_FAIL=1 run_hook "$MERGE_CMD")"
case "$OUT" in
  *"gh api user failed"*"HTTP 401"*) : ;;
  *) fail "a failed gh api user did not report gh's reason"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in *hash=*) fail "an unattributed merge was captured" ;; esac

# --- 10. a response without a PR url is unusable, not filed under local/ ------
write_pr MERGED "$MERGE_SHA" mergeuser ""
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"gh pr view returned no usable PR data"*) : ;;
  *) fail "a PR with no url was not rejected"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in *hash=*) fail "a PR with no url produced a capture record" ;; esac

# --- 10b. a merge sha that is not a full hash is not captured ----------------
write_pr MERGED abcdef12 mergeuser
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"gh returned a malformed merge sha"*) : ;;
  *) fail "a short merge sha was not rejected"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in *hash=*) fail "a short merge sha produced a capture record" ;; esac
processing_left || fail "a short merge sha discarded unresolved evidence"

write_pr MERGED null mergeuser
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in *hash=*) fail "a missing merge sha produced a capture record" ;; esac
processing_left || fail "a missing merge sha discarded unresolved evidence"

write_pr MERGED "$MERGE_SHA" null
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in *hash=*) fail "a missing merger produced a capture record" ;; esac
processing_left || fail "a missing merger discarded unresolved evidence"

# --- 11. a merge older than this invocation is not a new merge ---------------
# `gh pr merge 12` can fail with "already merged" after gh has already recorded
# the merge. The PostToolUse hook then still sees a MERGED state, merge sha and
# matching merger; only GitHub's mergedAt proves it predates the PreToolUse
# snapshot for this call.
write_pr MERGED "$MERGE_SHA" mergeuser
write_pr_merged_at "2000-01-01T00:00:00Z"
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"mergedAt is earlier than this invocation"*) : ;;
  *) fail "an already-merged PR was captured again"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in *hash=*) fail "an already-merged PR produced a capture record" ;; esac
processing_left && fail "an old merge left unresolved capture evidence"
terminal_has gh_merge_not_captured || fail "an old merge was not archived as a decided non-capture"

# The timestamp boundary is relative to the actual snapshot, even for an old
# snapshot. An offset timestamp is equivalent to its UTC instant.
write_pr MERGED "$MERGE_SHA" mergeuser
write_pr_merged_at "2000-01-01T05:30:00+05:30"
OUT="$(run_hook "$MERGE_CMD" 946684805)"
case "$OUT" in *"hash=$MERGE_SHA"*) : ;; *) fail "merge exactly five seconds earlier was rejected" ;; esac
write_pr_merged_at "1999-12-31T23:59:59Z"
OUT="$(run_hook "$MERGE_CMD" 946684805)"
case "$OUT" in
  *"mergedAt is earlier than this invocation"*) : ;;
  *) fail "merge six seconds earlier was accepted or left undecided" ;;
esac
terminal_has gh_merge_not_captured || fail "merge six seconds earlier was not archived"

# An incomplete, unzoned, invalid or future timestamp cannot settle capture.
for merged_at in null malformed '2000-01-01' '2000-01-01T00:00:00' '2099-01-01T00:00:00Z'; do
  write_pr MERGED "$MERGE_SHA" mergeuser
  write_pr_merged_at "$merged_at"
  OUT="$(run_hook "$MERGE_CMD" 946684805)"
  case "$OUT" in *hash=*) fail "unusable mergedAt produced a capture ($merged_at)" ;; esac
  processing_left || fail "unusable mergedAt discarded unresolved evidence ($merged_at)"
  terminal_has gh_merge_not_captured && fail "unusable mergedAt created a terminal record ($merged_at)"
done

# A future or unusable snapshot mtime leaves the event unresolved.
for snapshot_epoch in 4070908800 symlink; do
  write_pr MERGED "$MERGE_SHA" mergeuser
  OUT="$(run_hook "$MERGE_CMD" "$snapshot_epoch")"
  case "$OUT" in *hash=*) fail "unusable snapshot mtime produced a capture ($snapshot_epoch)" ;; esac
  processing_left || fail "unusable snapshot mtime discarded unresolved evidence ($snapshot_epoch)"
  terminal_has gh_merge_not_captured && fail "unusable snapshot mtime created a terminal record"
done

printf '{' > "$PR_JSON_FILE"
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in *hash=*) fail "malformed PR JSON produced a capture" ;; esac
processing_left || fail "malformed PR JSON discarded unresolved evidence"
terminal_has gh_merge_not_captured && fail "malformed PR JSON created a terminal record"

# Multiline title data is scrubbed for the record, without rewriting its fields.
write_pr MERGED "$MERGE_SHA" mergeuser
python3 - "$PR_JSON_FILE" <<'PYTHON'
import json, sys
path = sys.argv[1]
with open(path) as stream:
    data = json.load(stream)
data["title"] = "Cleanup report\nSecond line\u2028Unicode separator"
with open(path, "w") as stream:
    json.dump(data, stream)
PYTHON
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"hash=$MERGE_SHA"*"msg=PR #123 merged: Cleanup report"*"Second line"*"Unicode separator"*) : ;;
  *) fail "multiline metadata lost the capture or its title" ;;
esac
terminal_has gh_merge_not_captured && fail "multiline metadata produced a terminal record"

# --- 12. the file list is capped at 40 ----------------------------------------
write_pr MERGED "$MERGE_SHA" mergeuser "https://github.com/nhangen/claude-obsidian-plugin/pull/123" 45
OUT="$(run_hook "$MERGE_CMD")"
case "$OUT" in
  *"f39.txt"*) : ;;
  *) fail "the 40th file is missing from the capture"$'\n'"got: ${OUT:-<empty>}" ;;
esac
case "$OUT" in *"f40.txt"*) fail "the file list was not capped at 40" ;; esac

# --- 13. a git commit and a gh pr merge in one call ---------------------------
# The git path owns the commit; the merge is reported, never silently dropped.
write_pr MERGED "$MERGE_SHA" mergeuser
for cmd in "git commit -m x && gh pr merge 123" "gh pr merge 123 && git commit -m x"; do
  OUT="$(run_hook "{\"tool_input\":{\"command\":\"$cmd\"},\"tool_response\":{}}")"
  case "$OUT" in
    *"not captured — gh pr merge is in the same call as a git commit"*) : ;;
    *) fail "\`$cmd\` dropped the merge without a message"$'\n'"got: ${OUT:-<empty>}" ;;
  esac
  gh_not_asked "pr view 123 $PV_JSON" || fail "\`$cmd\` took the gh path instead of the git path"
done

printf 'ok   commit-capture-gh-merge.sh (gh pr merge capture: attribution, queued, foreign merges)\n'
