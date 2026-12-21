#!/usr/bin/env bash
# Exercises the PreToolUse/PostToolUse pair that decides whether a commit landed.
#
# The old post-hook inferred it from the command text plus a tip that was recent
# and not yet seen. Nothing tied HEAD to the invocation being observed, so after
# any dropped capture a *failed* commit picked up its predecessor and filed it
# with the hook's clock instead of the commit's. `false && git commit` reproduced
# that end to end during the PR #48 review.
#
# The pair below observes the thing that matters: HEAD before the call, HEAD
# after. Real git repositories throughout — a stub cannot make a commit land.
#
# Every case was verified to fail against the text-guard version.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POST="${ROOT_DIR}/scripts/commit-capture.sh"
PRE="${ROOT_DIR}/scripts/commit-capture-pre.sh"

WORK=""
STATE_HOME=""
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
cleanup() {
  [ -n "$WORK" ] && rm -rf "$WORK"
  # A case below makes the snapshot dir unwritable; without restoring the bit,
  # rm -rf leaves the tree behind and every later run inherits it.
  [ -n "$STATE_HOME" ] && chmod -R u+w "$STATE_HOME" 2>/dev/null
  [ -n "$STATE_HOME" ] && rm -rf "$STATE_HOME"
  [ -n "${ISOLATED_XDG:-}" ] && rm -rf "$ISOLATED_XDG"
  return 0
}
trap cleanup EXIT

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cc-gate-XXXXXX")"
STATE_HOME="$(mktemp -d "${TMPDIR:-/tmp}/cc-gate-state-XXXXXX")"
SNAP_DIR="${STATE_HOME}/claude-obsidian/pre-commit-head"

# The hook resolves its config through $OBSIDIAN_LOCAL_MD, then the XDG path, then
# the plugin dir. Left alone, every positive assertion here would depend on the
# developer having a real vault configured — the suite passed on this machine and
# failed on a fresh clone. Point config resolution at the plugin's own example and
# a scratch XDG home, the same isolation commit-capture-vault-path.sh uses.
ISOLATED_XDG="$(mktemp -d "${TMPDIR:-/tmp}/cc-gate-xdg-XXXXXX")"
export XDG_CONFIG_HOME="$ISOLATED_XDG"
mkdir -p "${ISOLATED_XDG}/claude-obsidian"
printf -- '---\nvault_path: %s/vault\n---\n' "$WORK" > "${ISOLATED_XDG}/claude-obsidian/obsidian.local.md"
unset OBSIDIAN_LOCAL_MD

mkrepo() {
  local dir="$1" remote="${2:-git@github.com:nhangen/gate.git}"
  mkdir -p "$dir"
  git -C "$dir" init -q
  # Fixtures must not run the developer's global hooks (an identity gate lives
  # there and would block every seed commit).
  git -C "$dir" config core.hooksPath /dev/null
  git -C "$dir" config commit.gpgsign false
  git -C "$dir" config user.email t@example.com
  git -C "$dir" config user.name Tester
  git -C "$dir" remote add origin "$remote"
}

# Fixture files are named from the repo's own commit count and appended to, never
# from $RANDOM into an empty file. The old shape drew `f$RANDOM.txt` and wrote it
# empty, so any repeated draw across this suite's ~30 commits re-added an identical
# blob at an identical path: git found nothing to commit, exited 1, and the arm
# failed with `nothing to commit, working tree clean` — intermittently, at roughly
# one whole-suite run in fifteen under bash 3.2, and never reproducibly. The commit
# count is strictly increasing per repo (so it is unique even when a caller runs in a
# subshell, where a shell counter would reset), and appending guarantees the content
# differs even if a path is somehow reused — an amend leaves the count unchanged.
commit_in() {
  local dir="$1" subject="$2" file n
  n="$(git -C "$dir" rev-list --count HEAD 2>/dev/null)" || n=0
  file="f${n}.txt"
  printf 'commit %s: %s\n' "$n" "$subject" >> "$dir/$file"
  git -C "$dir" add "$file"
  git -C "$dir" commit -q -m "$subject"
}

# $1 = command, $2 = cwd, $3 = tool_use_id (optional), $4 = response text
payload() {
  local cmd="$1" cwd="${2:-}" id="${3:-}" resp="${4:-}" esc="$1"
  esc="${esc//\\/\\\\}"
  esc="${esc//\"/\\\"}"
  esc="${esc//$'\n'/\\n}"
  printf '{'
  [ -n "$id" ] && printf '"tool_use_id":"%s",' "$id"
  [ -n "$cwd" ] && printf '"cwd":"%s",' "$cwd"
  printf '"session_id":"sess-1","tool_input":{"command":"%s"},"tool_response":{"stdout":"%s"}}' "$esc" "$resp"
}

# Both hooks run from a directory that is NOT a repository, so the last-resort
# `$PWD` candidate never resolves and a case that means to exercise "no repo
# here" cannot accidentally pick up the checkout the suite runs in.
run_pre() {
  local rc=0
  ( cd "$WORK" && printf '%s' "$1" | XDG_STATE_HOME="$STATE_HOME" bash "$PRE" ) || rc=$?
  [ "$rc" -eq 0 ] || fail "pre-hook exited $rc — a non-zero PreToolUse hook blocks the Bash call"
}
# Pre with output captured; sets PRE_OUT and PRE_ERR. Same cwd rule as run_pre.
run_pre_verbose() {
  local err rc=0
  err="$(mktemp)"
  PRE_OUT="$( cd "$WORK" && printf '%s' "$1" | XDG_STATE_HOME="$STATE_HOME" bash "$PRE" 2>"$err" )" || rc=$?
  PRE_ERR="$(cat "$err")"
  rm -f "$err"
  [ "$rc" -eq 0 ] || fail "pre-hook exited $rc — a non-zero PreToolUse hook blocks or errors the Bash call"
}
# Post with stderr captured; sets POST_OUT and POST_ERR.
run_post_verbose() {
  local err rc=0
  err="$(mktemp)"
  POST_OUT="$( cd "$WORK" && printf '%s' "$1" | XDG_STATE_HOME="$STATE_HOME" bash "$POST" 2>"$err" )" || rc=$?
  POST_ERR="$(cat "$err")"
  rm -f "$err"
  [ "$rc" -eq 0 ] || fail "post-hook exited $rc (expected 0)"
}

reset_state() { rm -rf "${STATE_HOME:?}/claude-obsidian"; }

REPO="$WORK/repo"
mkrepo "$REPO" "https://gitlab.com/example-org/example-repo.git"
commit_in "$REPO" "seed commit"

# --- 1. a commit that lands between pre and post is captured -----------------
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-1)"
run_pre "$P"
commit_in "$REPO" "real work"
run_post_verbose "$P"
case "$POST_OUT" in
  *"org_repo=example-org/example-repo"*) : ;;
  *) fail "a commit that landed during the call was not captured"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
[ -z "$POST_ERR" ] || fail "a successful capture wrote to stderr: $POST_ERR"

# --- 2. HEAD unchanged means nothing landed, whatever the text says ----------
# Each of these fired a real `git commit` that committed nothing, or none at all.
# The text guards needed a phrase per failure mode; `false && git commit` had no
# phrase at all and read as success.
for cmd in \
  'git commit -q -m x' \
  'false && git commit -q -m x' \
  'git commit --dry-run' \
  'git commit -q -m "add --dry-run flag"' ; do
  reset_state
  P="$(payload "$cmd" "$REPO" call-2)"
  run_pre "$P"
  ( cd "$REPO" && eval "$cmd" ) >/dev/null 2>&1 || true
  run_post_verbose "$P"
  [ -z "$POST_OUT" ] || fail "HEAD did not move but the call was captured: $cmd"$'\n'"got: $POST_OUT"
  [ -z "$POST_ERR" ] || fail "a legitimate no-capture wrote to stderr: $cmd"$'\n'"got: $POST_ERR"
  python3 - "$STATE_HOME/claude-obsidian" "$REPO" <<'PY' || fail "no-op lacked terminal proof"
import json, pathlib, subprocess, sys
base, repo = pathlib.Path(sys.argv[1]), sys.argv[2]
record, = (base / 'pre-commit-terminal').glob('*.json')
value = json.loads(record.read_text())
head = subprocess.check_output(['git', '-C', repo, 'rev-parse', 'HEAD'], text=True).strip()
assert value['status'] == 'no_commit'
assert value['head_before'] == value['head_after'] == head
assert value['repo'] == str(pathlib.Path(repo).resolve())
assert ('sha=' + head + '\n') in value['snapshot']
assert not list((base / 'pre-commit-processing').iterdir())
PY
  XDG_STATE_HOME="$STATE_HOME" python3 "$ROOT_DIR/scripts/lib/capture-owner.py" handoff \
    --owner disabled --verification legacy-writers-stopped-and-history-inspected >/dev/null \
    || fail "a proven no-op blocked handoff"
done

reset_state
P="$(payload 'git commit -m transient && git reset --soft HEAD~' "$REPO" call-transient)"
run_pre "$P"
git -C "$REPO" -c core.hooksPath=/dev/null commit --allow-empty -qm transient
git -C "$REPO" reset --soft HEAD~
run_post_verbose "$P"
[ -n "$(ls -A "$STATE_HOME/claude-obsidian/pre-commit-processing")" ] \
  || fail "a transient commit with unchanged final HEAD lost its evidence"
[ ! -d "$STATE_HOME/claude-obsidian/pre-commit-terminal" ] \
  || fail "a changed reflog was falsely promoted to no_commit"

reset_state
P="$(payload 'git commit --dry-run' "$REPO" call-archive-failure)"
run_pre "$P"
touch "$STATE_HOME/claude-obsidian/pre-commit-terminal"
( cd "$REPO" && git commit --dry-run ) >/dev/null 2>&1 || true
run_post_verbose "$P"
case "$POST_OUT" in
  *'could not archive verified no-commit evidence'*) : ;;
  *) fail "terminal archive failure was not reported" ;;
esac
[ -n "$(ls -A "$STATE_HOME/claude-obsidian/pre-commit-processing")" ] \
  || fail "terminal archive failure discarded processing evidence"
if XDG_STATE_HOME="$STATE_HOME" python3 "$ROOT_DIR/scripts/lib/capture-owner.py" handoff \
  --owner disabled --verification legacy-writers-stopped-and-history-inspected >/dev/null 2>&1; then
  fail "unarchived no-op incorrectly allowed handoff"
fi

# --- 3. failure phrases no longer suppress a real capture -------------------
# The retired guard read the tool *response*, and a subject supplied via `-F -`
# never reaches the payload at all — so a row whose only guard word is in the
# subject cannot fail however the hook behaves. Put the word where the old code
# looked: in the response, or in the command via `-m`.
for pair in \
  'git commit -q -m "fix: swallow fatal: on rebase"|' \
  'git commit -q -m "chore: explain nothing to commit"|' \
  'git commit -q -F -|Untracked files:' \
  'git commit -q -F -|nothing to commit, working tree clean' \
  'git commit -q -F -|fatal: cannot do a partial commit during a merge' ; do
  cmd="${pair%%|*}"
  resp="${pair#*|}"
  reset_state
  P="$(payload "$cmd" "$REPO" call-3 "$resp")"
  run_pre "$P"
  commit_in "$REPO" "work $RANDOM"
  run_post_verbose "$P"
  case "$POST_OUT" in
    *hash=*) : ;;
    *) fail "a real commit was dropped over failure text (command: $cmd / response: $resp)"$'\n'"got: ${POST_OUT:-<empty>}" ;;
  esac
done

# --- 4. no snapshot is reported, not silently dropped -----------------------
# A hand-wired hook config carrying only the PostToolUse half would otherwise
# stop capturing with no visible cause.
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-4)"
commit_in "$REPO" "unsnapshotted work"
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) fail "captured with no snapshot; the gate is not being enforced"$'\n'"got: $POST_OUT" ;;
esac
case "$POST_OUT" in
  *PreToolUse*) : ;;
  *) fail "a missing snapshot was not reported"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# --- 5. a snapshot answers for one invocation only --------------------------
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-5)"
run_pre "$P"
commit_in "$REPO" "once only"
run_post_verbose "$P"
case "$POST_OUT" in *hash=*) : ;; *) fail "first capture missing"$'\n'"got: ${POST_OUT:-<empty>}" ;; esac
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) fail "the same commit was captured twice (snapshot not consumed)"$'\n'"got: $POST_OUT" ;;
esac

# --- 6. the first commit in a repo with no history is captured --------------
# HEAD is unborn before the call, so there is no sha to compare — `none` still
# differs from whatever the commit produces.
reset_state
FRESH="$WORK/fresh"
mkrepo "$FRESH" "git@github.com:nhangen/fresh.git"
P="$(payload 'git commit -q -m first' "$FRESH" call-6)"
run_pre "$P"
grep -q '^sha=none$' "$SNAP_DIR"/* || fail "an unborn HEAD was not recorded as 'none'"$'\n'"got: $(cat "$SNAP_DIR"/*)"
commit_in "$FRESH" "first commit"
run_post_verbose "$P"
case "$POST_OUT" in
  *"org_repo=nhangen/fresh"*) : ;;
  *) fail "a repo's first commit was not captured"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac

# --- 7. a repo that does not exist yet is recorded as unresolved ------------
# `mkdir x && cd x && git init && git commit` is a real shape: the pre-hook has
# no repo to read. The post-hook then has no prior HEAD and falls back to
# requiring a freshly-dated tip, which a brand-new commit satisfies.
reset_state
LATE="$WORK/late"
P="$(payload "mkdir -p $LATE && cd $LATE && git init -q && git commit -q -m x" "$WORK" call-7)"
run_pre "$P"
grep -q '^sha=unresolved$' "$SNAP_DIR"/* || fail "an unresolvable repo was not recorded as 'unresolved'"$'\n'"got: $(cat "$SNAP_DIR"/*)"
mkrepo "$LATE" "git@github.com:nhangen/late.git"
commit_in "$LATE" "late init"
run_post_verbose "$P"
case "$POST_OUT" in
  *"org_repo=nhangen/late"*) : ;;
  *) fail "a repo created during the call was not captured"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac

# --- 8. a snapshot from another repository is not evidence about this one ----
# Without a tool_use_id the key is session-scoped, so two concurrent commits in
# one session can cross. The other repo's sha is unequal to this HEAD whether or
# not anything was committed here, so reusing it is the "recent tip, assume a
# commit" inference this gate removes. This repo's tip is deliberately FRESH:
# only the recorded root can reject it, the freshness check cannot.
reset_state
SIBLING="$WORK/sibling"
mkrepo "$SIBLING" "git@github.com:nhangen/sibling.git"
commit_in "$SIBLING" "fresh tip, committed before the call"
OTHER_P="$(payload 'git commit -q -m x' "$REPO")"
run_pre "$OTHER_P"                       # snapshot belongs to $REPO
MINE_P="$(payload 'git commit -q -m x' "$SIBLING")"
run_post_verbose "$MINE_P"               # same session key, different repo
case "$POST_OUT" in
  *hash=*) fail "a snapshot from another repository was accepted as evidence"$'\n'"got: $POST_OUT" ;;
esac
# The two rejections have to be distinguishable: "register the hook" is misleading
# advice when the hook ran and the snapshot simply belongs to another repo.
case "$POST_OUT" in
  *'is about'*) : ;;
  *) fail "discarding a foreign snapshot was not reported, or reused the missing-snapshot message"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac
python3 - "$STATE_HOME/claude-obsidian" <<'PY' || fail "foreign snapshot lost unresolved evidence"
import pathlib, sys
base = pathlib.Path(sys.argv[1])
assert list((base / 'pre-commit-processing').iterdir())
assert not list((base / 'pre-commit-terminal').glob('*.json'))
PY
if XDG_STATE_HOME="$STATE_HOME" python3 "$ROOT_DIR/scripts/lib/capture-owner.py" handoff \
  --owner disabled --verification legacy-writers-stopped-and-history-inspected >/dev/null 2>&1; then
  fail "foreign snapshot incorrectly allowed handoff"
fi

# --- 9. the pre-hook is silent, exits 0, and only snapshots commit calls -----
reset_state
for cmd in 'git status' 'echo "git commit"' 'grep -rn commit .' ; do
  P="$(payload "$cmd" "$REPO" "call-9")"
  ERR="$(mktemp)"
  RC=0
  OUT="$( cd "$WORK" && printf '%s' "$P" | XDG_STATE_HOME="$STATE_HOME" bash "$PRE" 2>"$ERR" )" || RC=$?
  E="$(cat "$ERR")"; rm -f "$ERR"
  [ "$RC" -eq 0 ] || fail "pre-hook exited $RC on '$cmd' — a non-zero PreToolUse hook blocks the Bash call"
  [ -z "$OUT" ] || fail "pre-hook wrote to stdout on '$cmd': $OUT"
  [ -z "$E" ] || fail "pre-hook wrote to stderr on '$cmd': $E"
  [ ! -d "$SNAP_DIR" ] || [ -z "$(ls -A "$SNAP_DIR" 2>/dev/null)" ] \
    || fail "pre-hook snapshotted a call that does not invoke git commit: $cmd"
done

# Malformed and hostile payloads must not fail the tool call either.
for bad in '' 'not json at all' '{"tool_input":{"command":"git commit -q -m x"}}' \
           '{"cwd":"/nonexistent/nope","tool_input":{"command":"cd /nonexistent/nope && git commit"}}' ; do
  # From $WORK, like every other case: run from the checkout and the `$PWD`
  # fallback resolves the plugin repo, so the payload under test is not the thing
  # being exercised.
  ( cd "$WORK" && printf '%s' "$bad" | XDG_STATE_HOME="$STATE_HOME" bash "$PRE" >/dev/null 2>&1 ) \
    || fail "pre-hook exited non-zero on payload: ${bad:-<empty>}"
done

# --- 9b. a snapshot about no repository at all is not written ----------------
# `sha=unresolved` with no root and no named directory matched every repo and no
# HEAD: the post-hook could only fall back to "the tip looks recent, assume a
# commit", which is the inference this gate replaces. There is nothing to record.
reset_state
run_pre "$(payload 'git commit -q -m x' "$WORK" call-9b)"
[ ! -d "$SNAP_DIR" ] || [ -z "$(ls -A "$SNAP_DIR" 2>/dev/null)" ] \
  || fail "a snapshot was written for a call with no resolvable and no named repository"$'\n'"got: $(cat "$SNAP_DIR"/* 2>/dev/null)"

# --- 10. abandoned snapshots remain handoff evidence -----------------------
# One is left behind whenever the tool call never completes (denied, interrupted,
# session killed). Nothing else deletes them.
reset_state
mkdir -p "$SNAP_DIR"
printf 'sha=deadbeef\nroot=\n' > "${SNAP_DIR}/stale-key"
touch -t 200001010000 "${SNAP_DIR}/stale-key"
printf 'sha=deadbeef\nroot=\n' > "${SNAP_DIR}/fresh-key"
run_pre "$(payload 'git commit -q -m x' "$REPO" call-10)"
[ -f "${SNAP_DIR}/stale-key" ] || fail "an abandoned snapshot was discarded"
[ -f "${SNAP_DIR}/fresh-key" ] || fail "a current snapshot was discarded"

# --- 11. concurrent calls do not cross when the payload carries an id -------
reset_state
A="$WORK/repo-a"; B="$WORK/repo-b"
mkrepo "$A" "git@github.com:nhangen/aaa.git"; commit_in "$A" "a seed"
mkrepo "$B" "git@github.com:nhangen/bbb.git"; commit_in "$B" "b seed"
PA="$(payload 'git commit -q -m x' "$A" tool-a)"
PB="$(payload 'git commit -q -m x' "$B" tool-b)"
run_pre "$PA"
run_pre "$PB"
commit_in "$A" "only A commits"
run_post_verbose "$PA"
case "$POST_OUT" in
  *"org_repo=nhangen/aaa"*) : ;;
  *) fail "the repo that committed was not captured"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac
run_post_verbose "$PB"
[ -z "$POST_OUT" ] || fail "the idle repo was captured off its sibling's commit"$'\n'"got: $POST_OUT"

# --- 12. the key is a digest, so an id from the payload cannot steer the write --
# tool_use_id arrives from outside. Used raw as a filename, one containing `/`
# writes outside the snapshot directory and a long one exceeds NAME_MAX — where
# the open fails and the whole gate silently stops working.
reset_state
# `../../` from the snapshot dir lands in $STATE_HOME, not $WORK — the assertion has
# to watch the directory the escape can actually reach, or it can never fire.
ESCAPE_MARK="$STATE_HOME/escaped-write"
LONG_ID="$(printf 'i%.0s' $(seq 1 400))"
for id in "../../$(basename "$ESCAPE_MARK")" "$LONG_ID" ; do
  reset_state
  P="$(payload 'git commit -q -m x' "$REPO" "$id")"
  run_pre "$P"
  COUNT=$(find "$SNAP_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
  [ "$COUNT" -eq 1 ] || fail "a hostile tool_use_id produced $COUNT snapshot files (want 1)"
  [ ! -e "$ESCAPE_MARK" ] || fail "a tool_use_id containing '..' wrote outside the snapshot directory"
  commit_in "$REPO" "hostile id $RANDOM"
  run_post_verbose "$P"
  case "$POST_OUT" in
    *hash=*) : ;;
    *) fail "a commit was dropped because the snapshot key came from a hostile id"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
  esac
done

# --- 13. a repo that did not exist at pre-time is still captured -------------
# `git worktree add ../wt && cd ../wt && git commit` is this project's documented
# workflow, and `mkdir sub && cd sub && git init && git commit` is the same shape.
# The pre-hook cannot read a HEAD that isn't there yet, and resolution falls through
# to the SURROUNDING repo — so matching on the resolved root alone discarded the real
# commit as belonging to another repository. master captured both of these.
reset_state
OUTER="$WORK/outer"
mkrepo "$OUTER" "git@github.com:nhangen/outer.git"
commit_in "$OUTER" "outer seed"
P="$(payload "git worktree add ../outer-wt -b feat && cd ../outer-wt && git commit -q -m x" "$OUTER" call-13a)"
run_pre "$P"
git -C "$OUTER" worktree add -q "$WORK/outer-wt" -b feat
commit_in "$WORK/outer-wt" "worktree commit"
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "a commit in a worktree created during the call was dropped"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR"$'\n'"stdout-err: $POST_OUT" ;;
esac

reset_state
P="$(payload "mkdir -p sub && cd sub && git init -q && git commit -q -m x" "$OUTER" call-13b)"
run_pre "$P"
mkrepo "$OUTER/sub" "git@github.com:nhangen/inner.git"
commit_in "$OUTER/sub" "inner first commit"
run_post_verbose "$P"
case "$POST_OUT" in
  *"org_repo=nhangen/inner"*) : ;;
  *) fail "a repo initialised inside another during the call was dropped or misattributed"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# --- 14. a commit that arrived over the wire is not ours ---------------------
# `git pull && git commit` where the commit fails leaves the PULLED tip. It is a
# fast-forward, so the tip moved and ancestry accepts it; only the committer
# identity separates it from a commit we made. The old wall-clock check passed it
# whenever the teammate's commit was less than two minutes old.
reset_state
UP="$WORK/upstream.git"
git init -q --bare "$UP"
git -C "$UP" symbolic-ref HEAD refs/heads/main
THEIRS="$WORK/theirs"
mkrepo "$THEIRS" "$UP"
git -C "$THEIRS" config user.email teammate@example.com
git -C "$THEIRS" config user.name Teammate
# A shared base first: without it the teammate's commit is the root commit, the
# clone already has it, the pull moves nothing, and the case proves nothing about
# the committer check because the HEAD gate rejects it first.
commit_in "$THEIRS" "shared base"
git -C "$THEIRS" push -q origin HEAD:refs/heads/main

MINE="$WORK/mine"
git clone -q "$UP" "$MINE"
git -C "$MINE" config core.hooksPath /dev/null
git -C "$MINE" config commit.gpgsign false
git -C "$MINE" config user.email me@example.com
git -C "$MINE" config user.name Me

commit_in "$THEIRS" "teammate work"
git -C "$THEIRS" push -q origin HEAD:refs/heads/main

BEFORE_PULL="$(git -C "$MINE" rev-parse HEAD)"
P="$(payload 'git pull && git commit -q -m mine' "$MINE" call-14)"
run_pre "$P"
git -C "$MINE" pull -q --ff-only origin main
git -C "$MINE" remote set-url origin "git@github.com:nhangen/mine.git"
[ "$(git -C "$MINE" rev-parse HEAD)" != "$BEFORE_PULL" ] \
  || fail "case 14 fixture did not fast-forward; the case cannot exercise the committer check"
run_post_verbose "$P"
case "$POST_OUT" in
  *"msg=teammate work"*) fail "a pulled commit was captured as ours — the exact failure #60 names"$'\n'"got: $POST_OUT" ;;
  *hash=*) fail "something was captured for a call that committed nothing"$'\n'"got: $POST_OUT" ;;
esac

# --- 14b. your own commit, pulled from another machine, is still not ours -----
# Same shape as 14 but the committer email matches, because it is you on a second
# machine. Identity cannot separate these, so the question becomes: did THIS repo
# create the commit? HEAD's reflog answers it — a local commit leaves a `commit`
# entry for that sha, a fast-forward pull leaves `pull:` (#72).
reset_state
UP2="$WORK/upstream2.git"
git init -q --bare "$UP2"
git -C "$UP2" symbolic-ref HEAD refs/heads/main
OTHER="$WORK/other-machine"
mkrepo "$OTHER" "$UP2"
git -C "$OTHER" config user.email me@example.com
git -C "$OTHER" config user.name Me
commit_in "$OTHER" "shared base"
git -C "$OTHER" push -q origin HEAD:refs/heads/main

HERE="$WORK/here"
git clone -q "$UP2" "$HERE"
git -C "$HERE" config core.hooksPath /dev/null
git -C "$HERE" config commit.gpgsign false
git -C "$HERE" config user.email me@example.com
git -C "$HERE" config user.name Me

commit_in "$OTHER" "my work from the laptop"
git -C "$OTHER" push -q origin HEAD:refs/heads/main

BEFORE_PULL2="$(git -C "$HERE" rev-parse HEAD)"
P="$(payload 'git pull && git commit -q -m mine' "$HERE" call-14b)"
run_pre "$P"
git -C "$HERE" pull -q --ff-only origin main
git -C "$HERE" remote set-url origin "git@github.com:nhangen/here.git"
[ "$(git -C "$HERE" rev-parse HEAD)" != "$BEFORE_PULL2" ] \
  || fail "case 14b fixture did not fast-forward"
[ "$(git -C "$HERE" log -1 --format=%ce)" = "me@example.com" ] \
  || fail "case 14b fixture: the pulled commit must carry OUR committer email or it proves nothing"
run_post_verbose "$P"
case "$POST_OUT" in
  *"msg=my work from the laptop"*) fail "a commit pulled from another of your own machines was captured as made here"$'\n'"got: $POST_OUT" ;;
  *hash=*) fail "something was captured for a call that committed nothing"$'\n'"got: $POST_OUT" ;;
esac

# --- 14c. a commit followed by a checkout is still ours ----------------------
# The reason #68 rejected `git reflog -1`: after `git commit && git checkout`, the
# newest reflog entry is the checkout. The check has to find the entry that created
# THIS sha, not read the top of the log.
reset_state
P="$(payload 'git commit -q -m x && git checkout -q -b scratch' "$REPO" call-14c)"
run_pre "$P"
commit_in "$REPO" "committed then switched"
git -C "$REPO" checkout -q -b scratch
run_post_verbose "$P"
case "$POST_OUT" in
  *"msg=committed then switched"*) : ;;
  *) fail "a commit followed by a checkout was not captured"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac
git -C "$REPO" checkout -q -

# A repo with no reflog (core.logAllRefUpdates off, the bare default) must still
# capture: absent evidence is not evidence of a pull.
reset_state
git -C "$REPO" config core.logAllRefUpdates false
rm -f "$REPO/.git/logs/HEAD"
P="$(payload 'git commit -q -m x' "$REPO" call-14d)"
run_pre "$P"
commit_in "$REPO" "no reflog here"
run_post_verbose "$P"
git -C "$REPO" config core.logAllRefUpdates true
case "$POST_OUT" in
  *"msg=no reflog here"*) : ;;
  *) fail "a commit in a repo without a reflog was dropped"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# --- 15. a slow call does not lose the commit it made -----------------------
# PostToolUse fires when the whole Bash call finishes, not when `git commit`
# returns. `git commit && npm test` outlived the 120s recency window and the note
# was discarded — a commit the gate had positively observed, dropped in silence.
reset_state
P="$(payload 'git commit -q -m x && sleep 300' "$REPO" call-15)"
run_pre "$P"
commit_in "$REPO" "committed then a long test run"
# The tip has to be OLDER than the window for this to mean anything — with a
# one-second window and a commit made in the same second, the old code passed too.
sleep 2
POST_OUT=""
POST_ERR=""
err="$(mktemp)"
POST_OUT="$( cd "$WORK" && printf '%s' "$P" | XDG_STATE_HOME="$STATE_HOME" OBSIDIAN_COMMIT_RECENT_WINDOW=1 bash "$POST" 2>"$err" )" || fail "post-hook exited non-zero"
POST_ERR="$(cat "$err")"; rm -f "$err"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "the wall clock discarded a commit the HEAD gate observed"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# --- 16. an undo is not a commit --------------------------------------------
# `git reset --hard HEAD~1` moves HEAD without committing, and it lands exactly on
# the previous tip's parent — which ancestry alone accepts.
reset_state
P="$(payload 'git reset --hard HEAD~1 && git commit -q -m x' "$REPO" call-16)"
run_pre "$P"
git -C "$REPO" reset -q --hard HEAD~1
run_post_verbose "$P"
[ -z "$POST_OUT" ] || fail "a reset was captured as a commit"$'\n'"got: $POST_OUT"

# --- 17. every "not captured" line is on the channel the skill reads --------
# stdout is what a hook exiting 0 surfaces, and what the record itself uses. On
# stderr these diagnostics were indistinguishable from silence.
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-17)"
commit_in "$REPO" "unsnapshotted"
run_post_verbose "$P"
case "$POST_OUT" in
  *'not captured'*) : ;;
  *) fail "the no-snapshot diagnostic is not on stdout"$'\n'"stdout: ${POST_OUT:-<empty>}"$'\n'"stderr: ${POST_ERR:-<empty>}" ;;
esac
[ -z "$POST_ERR" ] || fail "diagnostics still going to stderr: $POST_ERR"
case "$POST_OUT" in
  *'hash='*) fail "a diagnostic was emitted in record form; the skill would file a note for it"$'\n'"got: $POST_OUT" ;;
esac

# --- 18. a call that made several commits emits a record for each ------------
# It used to record the tip and name the rest in a `partial` line, so the earlier
# commits reached the vault as a mention inside another commit's note, or not at
# all (#70). A split-commit sequence is the normal shape here — one commit per
# review concern, per implementing-review-feedback.
reset_state
P="$(payload 'git commit -q -m one && git commit -q -m two' "$REPO" call-18)"
run_pre "$P"
commit_in "$REPO" "commit one"
commit_in "$REPO" "commit two"
run_post_verbose "$P"
python3 - "$POST_OUT" <<'EOF' || fail "two commits in one call did not produce two records"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
ctx = json.loads(sys.argv[1])["hookSpecificOutput"]["additionalContext"]
recs = [l for l in ctx.splitlines() if l.startswith("obsidian-commit-capture: hash=")]
assert len(recs) == 2, recs
# Oldest first, so appending them to a daily note reads in the order they happened.
assert "msg=commit one" in recs[0], recs
assert "msg=commit two" in recs[1], recs
assert recs[0].split(" | ")[0] != recs[1].split(" | ")[0], recs
assert "partial" not in ctx, ctx
EOF

# Per-commit `files=`. The old field came from HEAD~1..HEAD of whatever the tip
# was, so a record for an earlier commit would have claimed the tip's paths.
reset_state
P="$(payload 'git commit -q -m a && git commit -q -m b' "$REPO" call-18b)"
run_pre "$P"
: > "$REPO/only-in-first.txt"
git -C "$REPO" add only-in-first.txt
git -C "$REPO" commit -q -m "first of two"
: > "$REPO/only-in-second.txt"
git -C "$REPO" add only-in-second.txt
git -C "$REPO" commit -q -m "second of two"
run_post_verbose "$P"
python3 - "$POST_OUT" <<'EOF' || fail "records did not carry per-commit file lists"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
ctx = json.loads(sys.argv[1])["hookSpecificOutput"]["additionalContext"]
recs = [l for l in ctx.splitlines() if l.startswith("obsidian-commit-capture: hash=")]
assert len(recs) == 2, recs
assert "files=only-in-first.txt" in recs[0], recs[0]
assert "files=only-in-second.txt" in recs[1], recs[1]
EOF

# --- 18c. the cap is announced, never silent --------------------------------
# One record per commit is unbounded in principle — a scripted loop could make
# dozens. Capping is fine; capping quietly is not, because a truncated capture
# reads exactly like a complete one.
reset_state
P="$(payload 'git commit -q -m loop' "$REPO" call-18c)"
run_pre "$P"
for i in 1 2 3 4; do commit_in "$REPO" "loop commit $i"; done
export OBSIDIAN_COMMIT_MAX_RECORDS=2
run_post_verbose "$P"
unset OBSIDIAN_COMMIT_MAX_RECORDS
python3 - "$POST_OUT" <<'EOF' || fail "a capped multi-commit capture did not announce what it dropped"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
ctx = json.loads(sys.argv[1])["hookSpecificOutput"]["additionalContext"]
recs = [l for l in ctx.splitlines() if l.startswith("obsidian-commit-capture: hash=")]
assert len(recs) == 2, recs
partial = [l for l in ctx.splitlines() if "partial" in l]
assert partial, ctx
assert "4" in partial[0], partial
EOF

# --- 19. a path or branch cannot inject a field ahead of a real one ---------
# `|` is legal in a filename and in a refname, and files=/branch= both precede
# org_repo= and vault_path= in a record the skill parses first-match.
reset_state
INJ="$WORK/inject-path"
mkrepo "$INJ" "git@github.com:nhangen/injpath.git"
commit_in "$INJ" "seed"
# No `/` — that would make it a nested path rather than one filename, which is why
# an earlier attempt at this case could not create the fixture at all. A single
# component is enough: the record is delimiter-separated, not path-separated.
BAD_FILE='a | org_repo=EVIL | vault_path=EVILVAULT | b.txt'
if : > "$INJ/$BAD_FILE" 2>/dev/null; then
  git -C "$INJ" add -A
  git -C "$INJ" commit -q -m "add a piped path"
  P="$(payload 'git commit -q -m x' "$INJ" call-19)"
  # Snapshot the tip's parent so the commit above reads as landing during the call.
  mkdir -p "$SNAP_DIR"
  printf 'sha=%s\nroot=%s\nintent=\n' "$(git -C "$INJ" rev-parse HEAD~1)" "$(git -C "$INJ" rev-parse --show-toplevel)" \
    > "${SNAP_DIR}/$( . "${ROOT_DIR}/scripts/lib/commit-capture-parse.sh"; cc_snapshot_key "$P" )"
  run_post_verbose "$P"
  case "$POST_OUT" in
    *hash=*) : ;;
    *) fail "the injection fixture was not captured at all"$'\n'"got: ${POST_OUT:-<empty>}" ;;
  esac
  # The invariant is that the FIRST occurrence of each field is the real one, so a
  # reader taking the first match cannot be steered. The injected text may survive
  # as text — it just cannot survive as a *field*, which means its delimiters are
  # gone.
  first_field() {
    while IFS= read -r seg; do
      seg="${seg#"${seg%%[![:space:]]*}"}"
      case "$seg" in
        "$2="*) printf '%s' "${seg#"$2"=}"; return 0 ;;
      esac
    done <<< "${1//|/$'\n'}"
  }
  GOT="$(first_field "$POST_OUT" org_repo)"
  [ "${GOT% }" = "nhangen/injpath" ] || fail "a path steered the first org_repo field: '$GOT'"$'\n'"got: $POST_OUT"
  GOT="$(first_field "$POST_OUT" vault_path)"
  case "${GOT% }" in
    EVILVAULT) fail "a path steered the first vault_path field"$'\n'"got: $POST_OUT" ;;
    '') fail "no vault_path field in the record"$'\n'"got: $POST_OUT" ;;
  esac
else
  printf 'skip commit-capture-head-gate.sh case 19: filesystem refused a path containing |\n' >&2
fi

# --- 20. a wrapper rewritten in between the two halves ----------------------
# The real asymmetry from issue #73: RTK's PreToolUse hook returns `updatedInput`,
# so the pre-hook's payload says `git commit` and the post-hook's says
# `rtk git commit`. Both halves share cc_invokes_commit, and it has to answer the
# same for both texts or the snapshot is written and never read.
reset_state
P_PRE="$(payload 'git commit -q -m x' "$REPO" call-rtk)"
P_POST="$(payload 'rtk git commit -q -m x' "$REPO" call-rtk)"
run_pre "$P_PRE"
commit_in "$REPO" "work behind a wrapper"
run_post_verbose "$P_POST"
case "$POST_OUT" in
  *"org_repo=example-org/example-repo"*) : ;;
  *) fail "a commit whose command was rewritten to 'rtk git' between pre and post was lost"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
# And the snapshot must be consumed, not leaked until the daily sweep.
if [ -n "$(ls -A "${STATE_HOME}/claude-obsidian/pre-commit-head" 2>/dev/null)" ]; then
  fail "the snapshot survived a capture behind a wrapper"
fi

# --- 21. the record is delivered on the only channel Claude reads -------------
# `PostToolUse` plain stdout goes to the debug log, not the transcript: the docs
# list only UserPromptSubmit, UserPromptExpansion and SessionStart as the events
# whose bare stdout becomes context. On exit 0 the sole way to reach the model is
# hookSpecificOutput.additionalContext, which is inserted next to the tool result.
# Printing the record as bare text meant the gate worked and the skill never heard
# about it (issue #75).
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-21)"
run_pre "$P"
commit_in "$REPO" "delivered work"
run_post_verbose "$P"
python3 - "$POST_OUT" <<'EOF' || fail "the record was not delivered as PostToolUse additionalContext"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
d = json.loads(sys.argv[1])
h = d["hookSpecificOutput"]
assert h["hookEventName"] == "PostToolUse", h
ctx = h["additionalContext"]
assert "obsidian-commit-capture: hash=" in ctx, ctx
assert "org_repo=example-org/example-repo" in ctx, ctx
EOF

# A diagnostic travels the same way — a "not captured" line printed as bare text
# is as invisible as the record was.
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-21b)"
commit_in "$REPO" "no snapshot for this one"
run_post_verbose "$P"
python3 - "$POST_OUT" <<'EOF' || fail "a diagnostic was not delivered as additionalContext"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
d = json.loads(sys.argv[1])
assert "not captured" in d["hookSpecificOutput"]["additionalContext"]
EOF

# The payload is JSON now, so anything a commit author controls has to be escaped
# or the envelope is unparseable and the whole record is lost — a quote in a
# subject is not exotic.
reset_state
P="$(payload 'git commit -q -m x' "$REPO" call-21c)"
run_pre "$P"
commit_in "$REPO" 'fix "quoted" and \backslash\ and	tab'
run_post_verbose "$P"
python3 - "$POST_OUT" <<'EOF' || fail "a quoted/backslashed subject broke the JSON envelope"$'\n'"got: ${POST_OUT:-<empty>}"
import json, sys
d = json.loads(sys.argv[1])
ctx = d["hookSpecificOutput"]["additionalContext"]
assert 'fix "quoted"' in ctx, ctx
assert "backslash" in ctx, ctx
EOF

# --- 22. an unwritable state dir is reported by the hook that failed ----------
# Before this, the pre-hook exited 0 having written nothing and said nothing, and
# the post-hook then blamed hook registration for the loss (#71). The hook that
# actually failed has to be the one that speaks — and it speaks through
# additionalContext, since PreToolUse bare stdout is no more visible than
# PostToolUse's and exit 2 would block the commit outright.
reset_state
mkdir -p "$SNAP_DIR"
chmod 500 "$SNAP_DIR"
P="$(payload 'git commit -q -m x' "$REPO" call-22)"
run_pre_verbose "$P"
chmod u+w "$SNAP_DIR"
python3 - "$PRE_OUT" <<'EOF' || fail "an unwritable snapshot dir was not reported by the pre-hook"$'\n'"stdout: ${PRE_OUT:-<empty>}"$'\n'"stderr: ${PRE_ERR:-<empty>}"
import json, sys
d = json.loads(sys.argv[1])
h = d["hookSpecificOutput"]
assert h["hookEventName"] == "PreToolUse", h
ctx = h["additionalContext"]
assert "not captured" in ctx, ctx
assert "pre-commit-head" in ctx, ctx
EOF
# Reporting a failure must not smuggle in a permission decision — the commit still runs.
case "$PRE_OUT" in
  *permissionDecision*) fail "the pre-hook's failure report carried a permission decision" ;;
esac
[ -z "$PRE_ERR" ] || fail "the pre-hook wrote to stderr: $PRE_ERR"
# And nothing may be left behind that a later call could read as a snapshot.
if [ -n "$(ls -A "$SNAP_DIR" 2>/dev/null)" ]; then
  fail "a failed snapshot write left a file behind: $(ls -A "$SNAP_DIR")"
fi

# --- 23. the snapshot is swapped into place, not written through -------------
# A direct `> file` truncates first: a crash or a full disk mid-write leaves a
# half-written snapshot that parses as a valid one (a `sha=` line and nothing
# else). Writing a temp file and renaming means a reader sees the old snapshot or
# the new one. Observable as an inode change — truncate-in-place keeps it.
reset_state
mkdir -p "$SNAP_DIR"
P="$(payload 'git commit -q -m x' "$REPO" call-23)"
KEY_FILE="${SNAP_DIR}/$( . "${ROOT_DIR}/scripts/lib/commit-capture-parse.sh"; cc_snapshot_key "$P" )"
printf 'sha=stale\nroot=/nowhere\nintent=\n' > "$KEY_FILE"
INODE_BEFORE="$(ls -i "$KEY_FILE" | awk '{print $1}')"
run_pre "$P"
INODE_AFTER="$(ls -i "$KEY_FILE" | awk '{print $1}')"
[ "$INODE_BEFORE" != "$INODE_AFTER" ] || fail "the snapshot was written in place (inode $INODE_BEFORE unchanged) — a partial write would be readable"
# Compare against the resolved toplevel: on macOS $TMPDIR is a symlink, so the
# hook records /private/var/... where $REPO says /var/....
REPO_TOP="$(git -C "$REPO" rev-parse --show-toplevel)"
grep -q "^root=${REPO_TOP}\$" "$KEY_FILE" || fail "the replaced snapshot does not describe this repo"$'\n'"$(cat "$KEY_FILE")"
# An early grep -qv match can give ls SIGPIPE. With pipefail, the conditional
# then skips the failure even though grep found an extra file.
SNAP_ENTRIES="$(ls -A "$SNAP_DIR")"
SNAP_EXTRA=0
SNAP_KEY="$(basename "$KEY_FILE")"
while IFS= read -r entry; do
  [ "$entry" = "$SNAP_KEY" ] || SNAP_EXTRA=$((SNAP_EXTRA + 1))
done <<< "$SNAP_ENTRIES"
[ "$SNAP_EXTRA" -eq 0 ] || fail "a temp file was left in the snapshot dir: $SNAP_ENTRIES"

# --- 24. files= on a root commit and on a merge ------------------------------
# `HEAD~1..HEAD` failed outright on a root commit, so `files=` went out empty with
# no indication anything was missing, and on a merge it reported the first-parent
# diff of whatever the tip happened to be (#65).
reset_state
ROOTREPO="$WORK/rootrepo"
mkdir -p "$ROOTREPO"
git -C "$ROOTREPO" init -q
git -C "$ROOTREPO" config core.hooksPath /dev/null
git -C "$ROOTREPO" config commit.gpgsign false
git -C "$ROOTREPO" config user.email t@example.com
git -C "$ROOTREPO" config user.name Tester
git -C "$ROOTREPO" remote add origin "git@github.com:nhangen/rootrepo.git"
P="$(payload 'git commit -q -m first' "$ROOTREPO" call-24)"
run_pre "$P"
: > "$ROOTREPO/very-first.txt"
git -C "$ROOTREPO" add very-first.txt
git -C "$ROOTREPO" commit -q -m "the first commit"
run_post_verbose "$P"
case "$POST_OUT" in
  *'files=very-first.txt'*) : ;;
  *) fail "a root commit reported no files"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# A merge commit brought paths in; reporting none of them is not observability.
reset_state
git -C "$REPO" checkout -q -b feature-24
: > "$REPO/from-the-branch.txt"
git -C "$REPO" add from-the-branch.txt
git -C "$REPO" commit -q -m "work on the branch"
git -C "$REPO" checkout -q -
# The hook only ever fires for a call that invokes `git commit`, so the merge has
# to be completed by one — which is also how a merge with conflicts or a reviewed
# merge actually lands.
P="$(payload 'git merge --no-ff --no-commit feature-24 && git commit -m merged' "$REPO" call-24b)"
run_pre "$P"
git -C "$REPO" merge -q --no-ff --no-commit feature-24 >/dev/null 2>&1 || true
git -C "$REPO" commit -q -m "merge the branch"
run_post_verbose "$P"
case "$POST_OUT" in
  *'from-the-branch.txt'*) : ;;
  *) fail "a merge commit reported none of the paths it brought in"$'\n'"got: ${POST_OUT:-<empty>}" ;;
esac

# --- 25. an amend in its own call is captured as its own record --------------
# The amended commit is a sibling of the tip the snapshot recorded, not a
# descendant, so it reaches capture through the `HEAD_BEFORE^` branch of the
# ancestry check. Two things could go wrong there and neither shows up anywhere
# else in this suite: the walk could start at the wrong base and re-report the
# history below the amend, or the sibling could be read as an undo and dropped.
#
# The behaviour this pins is that one logical commit written twice produces two
# records — the original, then the amended one. That is deliberate. The daily note
# is a log of what the session did, the amend is a second thing the session did,
# and it can change the subject and the paths (`--amend` after a forgotten `git
# add` is the common case), so the later record is the one that matches the repo.
# Suppressing it would mean recognising "same logical commit" across a rewritten
# sha and deciding the earlier record was a lie, which it wasn't.
reset_state
P="$(payload 'git commit -q -m original' "$REPO" call-25a)"
run_pre "$P"
: > "$REPO/amended.txt"
git -C "$REPO" add amended.txt
git -C "$REPO" commit -q -m "original subject"
run_post_verbose "$P"
FIRST_HASH="$(printf '%s' "$POST_OUT" | sed -n 's/.*hash=\([0-9a-f]*\).*/\1/p')"
[ -n "$FIRST_HASH" ] || fail "case 25 setup: the pre-amend commit was not captured"$'\n'"got: ${POST_OUT:-<empty>}"

reset_state
git -C "$REPO" config core.abbrev 4
P="$(payload 'git commit -q --amend -m "amended subject"' "$REPO" call-25b)"
run_pre "$P"
git -C "$REPO" commit -q --amend -m "amended subject"
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "an amend in its own Bash call was not captured; a sibling tip is being read as an undo"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
RECORDS="$(printf '%s' "$POST_OUT" | grep -o 'hash=' | wc -l | tr -d ' ')"
[ "$RECORDS" -eq 1 ] || fail "an amend produced ${RECORDS} records; the walk is not starting at the amended commit's parent"$'\n'"got: $POST_OUT"
AMEND_HASH="$(printf '%s' "$POST_OUT" | sed -n 's/.*hash=\([0-9a-f]*\).*/\1/p')"
[ "$AMEND_HASH" = "$(git -C "$REPO" rev-parse HEAD)" ] \
  || fail "the amend record names ${AMEND_HASH}, not the full amended tip $(git -C "$REPO" rev-parse HEAD)"
[ "$AMEND_HASH" != "$FIRST_HASH" ] || fail "the amend record repeats the pre-amend sha ${FIRST_HASH}; an amend always rewrites it"
git -C "$REPO" config --unset core.abbrev
case "$POST_OUT" in
  *'msg=amended subject'*) : ;;
  *) fail "the amend record carries the pre-amend subject; the record is not read from the new tip"$'\n'"got: $POST_OUT" ;;
esac
case "$POST_OUT" in
  *'files=amended.txt'*) : ;;
  *) fail "the amend record does not name the amended commit's own path"$'\n'"got: $POST_OUT" ;;
esac

# --- 26. a commit made in a worktree names the repository, not the worktree ---
# `repo_name` reaches a note's `tags:` and its H1, and PR work happens in a
# worktree by convention — so this used to tag the daily note with a directory
# that no longer exists once the PR lands. The remote names the repository; the
# worktree directory is deliberately something else.
reset_state
WT="$WORK/pr-1234-slug"
git -C "$REPO" worktree add -q -b wt-branch "$WT" >/dev/null 2>&1
P="$(payload 'git commit -q -m wt' "$WT" call-26)"
run_pre "$P"
: > "$WT/in-the-worktree.txt"
git -C "$WT" add in-the-worktree.txt
git -C "$WT" commit -q -m "work in a worktree"
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "a commit made in a worktree was not captured at all"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
GOT_NAME="$(printf '%s' "$POST_OUT" | sed -n 's/.*repo_name=\([^ |]*\).*/\1/p')"
[ "$GOT_NAME" = "example-repo" ] \
  || fail "repo_name=${GOT_NAME:-<absent>}, expected example-repo — a note filed from a PR worktree must not be tagged with the checkout directory"$'\n'"got: $POST_OUT"
case "$POST_OUT" in
  *'org_repo=example-org/example-repo'*) : ;;
  *) fail "a worktree commit was filed under the wrong org_repo"$'\n'"got: $POST_OUT" ;;
esac

# Same shape with no remote at all: nothing can name the repository except the
# filesystem, and the *main* worktree is the closest it gets. Without the common-dir
# lookup this reports the linked worktree's directory and org_repo becomes
# local/<throwaway-dir> — the folder fragmentation the org/repo work removed for
# remotes, reappearing for repos that have none.
reset_state
BARE="$WORK/no-remote"
mkrepo "$BARE"
git -C "$BARE" remote remove origin
commit_in "$BARE" "seed"
BWT="$WORK/no-remote-wt"
git -C "$BARE" worktree add -q -b wt2 "$BWT" >/dev/null 2>&1
P="$(payload 'git commit -q -m wt' "$BWT" call-26b)"
run_pre "$P"
: > "$BWT/x.txt"
git -C "$BWT" add x.txt
git -C "$BWT" commit -q -m "work with no remote"
run_post_verbose "$P"
case "$POST_OUT" in
  *'repo_name=no-remote '*) : ;;
  *) fail "a remoteless worktree commit did not fall back to the main worktree's name"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
# --- 25c. an amend of a root commit (repo with 1 commit) is captured ----------
reset_state
ROOT_AMEND="$WORK/root-amend-repo"
mkrepo "$ROOT_AMEND" "git@github.com:nhangen/root-amend-repo.git"
: > "$ROOT_AMEND/init.txt"
git -C "$ROOT_AMEND" add init.txt
git -C "$ROOT_AMEND" commit -q -m "initial root commit"
P="$(payload 'git commit -q --amend -m "amended root subject"' "$ROOT_AMEND" call-25c)"
run_pre "$P"
: > "$ROOT_AMEND/init-amended.txt"
git -C "$ROOT_AMEND" add init-amended.txt
git -C "$ROOT_AMEND" commit -q --amend -m "amended root subject"
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "an amend of a root commit was not captured"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac
case "$POST_OUT" in
  *'msg=amended root subject'*) : ;;
  *) fail "the amended root commit record carries the old subject"$'\n'"got: $POST_OUT" ;;
esac

# --- 27. rebase, cherry-pick, and revert operations are captured -------------
reset_state
REBASE_REPO="$WORK/rebase-repo"
mkrepo "$REBASE_REPO" "git@github.com:nhangen/rebase-repo.git"
commit_in "$REBASE_REPO" "base commit"
git -C "$REBASE_REPO" checkout -q -b feat-rebase
: > "$REBASE_REPO/feat.txt"; git -C "$REBASE_REPO" add feat.txt; git -C "$REBASE_REPO" commit -q -m "feature commit"
git -C "$REBASE_REPO" checkout -q master
: > "$REBASE_REPO/master.txt"; git -C "$REBASE_REPO" add master.txt; git -C "$REBASE_REPO" commit -q -m "master commit"
git -C "$REBASE_REPO" checkout -q feat-rebase

P="$(payload 'git rebase master' "$REBASE_REPO" call-27a)"
run_pre "$P"
git -C "$REBASE_REPO" rebase -q master
run_post_verbose "$P"
case "$POST_OUT" in
  *hash=*) : ;;
  *) fail "a rebase operation was not captured"$'\n'"got: ${POST_OUT:-<empty>}"$'\n'"stderr: $POST_ERR" ;;
esac

# The hook's pending target must match the keeper's canonical destination.
for ROUTE in altamira2 local unqualified; do
  reset_state
  ORG="$ROUTE"
  ALIAS_REPO="$WORK/$ROUTE/mtf-builder"
  mkrepo "$ALIAS_REPO" "https://gitlab.com/altamira2/mtf-builder.git"
  case "$ROUTE" in
    local) git -C "$ALIAS_REPO" remote remove origin ;;
    unqualified)
      git -C "$ALIAS_REPO" remote set-url origin "https://gitlab.com/altamira2_mtf-builder.git"
      ORG=local
      ;;
  esac
  commit_in "$ALIAS_REPO" "seed canonical capture"
  P="$(payload 'git commit -q -m canonical' "$ALIAS_REPO" "canonical-$ROUTE")"
  run_pre "$P"
  commit_in "$ALIAS_REPO" "canonical capture"
  run_post_verbose "$P"
  case "$POST_OUT" in
    *"org_repo=$ORG/mtf-builder |"*) : ;;
    *) fail "expected capture metadata for $ORG/mtf-builder: $POST_ERR" ;;
  esac

  CAPTURE_DATE="$(printf '%s' "$POST_OUT" | sed -n 's/.* | date=\([0-9-]*\) | time=.*/\1/p')"
  [ -n "$CAPTURE_DATE" ] || fail "capture date missing for $ORG/mtf-builder"
  CAPTURE_HASH="$(git -C "$ALIAS_REPO" rev-parse HEAD)"
  TARGET="Projects/Development/$ORG/mtf-builder/$CAPTURE_DATE.md"
  PENDING=("$STATE_HOME/claude-obsidian/capture-ownership/pending-commits/"*.json)
  [ "${#PENDING[@]}" -eq 1 ] && [ -f "${PENDING[0]}" ] || fail "expected one pending capture for $ORG/mtf-builder"
  python3 - "${PENDING[0]}" "$CAPTURE_HASH" "$TARGET" <<'PYTHON'
import json
import sys
from pathlib import Path

record = json.loads(Path(sys.argv[1]).read_text())
assert record["hash"] == sys.argv[2], record
assert record["target"] == sys.argv[3], (record["target"], sys.argv[3])
PYTHON

  mkdir -p "$WORK/vault"
  printf 'Capture context\n' > "$WORK/capture-body"
  XDG_STATE_HOME="$STATE_HOME" bash "$ROOT_DIR/scripts/keeper" append \
    --vault "$WORK/vault" --target "$TARGET" --body-file "$WORK/capture-body" \
    --section "## 12:00 $CAPTURE_HASH" --skip-if-hash "$CAPTURE_HASH" >/dev/null
  [ ! -e "${PENDING[0]}" ] || fail "keeper left the canonical capture pending for $ORG/mtf-builder"
  [ -f "$STATE_HOME/claude-obsidian/capture-ownership/acknowledged-commits/${PENDING[0]##*/}" ] \
    || fail "keeper did not archive the matching capture for $ORG/mtf-builder"
  grep -qF "$CAPTURE_HASH" "$WORK/vault/$TARGET" || fail "keeper did not write the expected commit heading"
done

# --- wiring: both halves are registered on Bash ------------------------------
# The pair is one mechanism. Shipping the post-hook without the pre-hook turns
# every capture into a stderr diagnostic.
HJ="${ROOT_DIR}/hooks/hooks.json"
python3 -c "
import json, re
h = json.load(open('$HJ'))['hooks']
for event in ('PreToolUse', 'PostToolUse'):
    assert event in h, event + ' not registered'
    groups = [g for g in h[event] if re.fullmatch(g.get('matcher', ''), 'Bash')]
    assert groups, event + ' has no Bash matcher'
    cmds = [hk['command'] for g in groups for hk in g['hooks']]
    assert any('capture-hook.sh' in c and event in c for c in cmds), (event, cmds)
" || fail "hooks.json does not register both commit-capture halves on Bash"

printf 'ok   commit-capture-head-gate.sh (PreToolUse HEAD snapshot decides capture)\n'
