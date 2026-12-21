#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vk-res-q-XXXXXX")"; trap 'rm -rf "$TMP"' EXIT

V="$TMP/vault"
Q="$V/.vaultkeeper-quarantine"
mkdir -p "$Q"

SCRIPT="${ROOT_DIR}/scripts/vaultkeeper-resolve-quarantine.sh"

# 1. list on empty
OUT="$("$SCRIPT" list --vault "$V")"
grep -q "Quarantine is empty" <<<"$OUT" || fail "list should report empty quarantine"

# 2. list with items
echo "item" > "$Q/1700000000-Librarian.sync-conflict-20261010-010101-MBP.md"
OUT="$("$SCRIPT" list --vault "$V")"
grep -q "Quarantined conflicts (1):" <<<"$OUT" || fail "list should show 1 conflict"

# 3. diff
echo "# Live" > "$V/Live.md"
echo "# Conflict" > "$Q/1700000000-Live.sync-conflict-20261010-010101-MBP.md"
DIFF_OUT="$("$SCRIPT" diff 1700000000-Live.sync-conflict-20261010-010101-MBP.md --vault "$V")"
grep -q -- "-# Live" <<<"$DIFF_OUT" || fail "diff should show live note content"
grep -q -- "+# Conflict" <<<"$DIFF_OUT" || fail "diff should show conflict content"

# 4. discard
"$SCRIPT" discard 1700000000-Live.sync-conflict-20261010-010101-MBP.md --vault "$V" >/dev/null
[ ! -f "$Q/1700000000-Live.sync-conflict-20261010-010101-MBP.md" ] || fail "discard should delete quarantine copy"

# 5. merge machine file (discarded)
"$SCRIPT" merge 1700000000-Librarian.sync-conflict-20261010-010101-MBP.md --vault "$V" >/dev/null
[ ! -f "$Q/1700000000-Librarian.sync-conflict-20261010-010101-MBP.md" ] || fail "merge should discard machine-owned file"

# 6. merge Pending.md checklists
cat > "$V/Pending.md" <<'EOF'
- [ ] TASK: existing
- [x] TASK: done
EOF

cat > "$Q/1700000000-Pending.sync-conflict-20261010-010101-MBP.md" <<'EOF'
- [ ] TASK: existing
- [ ] TASK: new item from conflict
- [x] TASK: done
EOF

"$SCRIPT" merge 1700000000-Pending.sync-conflict-20261010-010101-MBP.md --vault "$V" >/dev/null
[ ! -f "$Q/1700000000-Pending.sync-conflict-20261010-010101-MBP.md" ] || fail "merge should remove Pending quarantine copy"
grep -qxF -- "- [ ] TASK: new item from conflict" "$V/Pending.md" || fail "missing task not merged into Pending.md"
[ "$(grep -F -c -- "- [ ] TASK: existing" "$V/Pending.md")" -eq 1 ] || fail "duplicate task introduced in Pending.md"

# 7. merge: unterminated last line is merged, and Pending.md without a trailing newline stays line-separated
printf -- '- [ ] a' > "$V/Pending.md"
QF="1700000001-Pending.sync-conflict-20261010-020202-MBP.md"
printf -- '- [x] foo bar\n- [ ] last' > "$Q/$QF"
"$SCRIPT" merge "$QF" --vault "$V" >/dev/null
grep -qxF -- "- [ ] a" "$V/Pending.md" || fail "append glued onto an unterminated Pending.md line"
grep -qxF -- "- [x] foo bar" "$V/Pending.md" || fail "first conflict item not merged"
grep -qxF -- "- [ ] last" "$V/Pending.md" || fail "unterminated last conflict line was dropped"
[ ! -f "$Q/$QF" ] || fail "fully merged copy should be removed"

# 8. merge: a copy with content that cannot be merged is kept, and the skipped lines are reported
printf -- '- [ ] a\n' > "$V/Pending.md"
QF="1700000002-Pending.sync-conflict-20261010-030303-MBP.md"
printf -- '# Hand notes\n- [ ] kept item\n' > "$Q/$QF"
if ERR="$("$SCRIPT" merge "$QF" --vault "$V" 2>&1 >/dev/null)"; then fail "merge with unmergeable lines should exit non-zero"; fi
[ -f "$Q/$QF" ] || fail "quarantine copy with unmerged content was deleted"
grep -qxF -- "- [ ] kept item" "$V/Pending.md" || fail "mergeable item was not merged"
grep -qF -- "# Hand notes" <<<"$ERR" || fail "skipped line not reported; got: $ERR"
rm -f "$Q/$QF"

# 9. merge: Pending.md is written under the keeper lock
printf -- '- [ ] a\n' > "$V/Pending.md"
QF="1700000003-Pending.sync-conflict-20261010-040404-MBP.md"
printf -- '- [ ] locked out\n' > "$Q/$QF"
(
  . "$ROOT_DIR/scripts/lib/note-hash.sh"
  LOCK="$(keeper_lock_acquire "$(cd "$V" && pwd -P)")" || exit 9
  if KEEPER_LOCK_TIMEOUT_SECONDS=1 "$SCRIPT" merge "$QF" --vault "$V" >/dev/null 2>&1; then
    keeper_lock_release "$LOCK"; exit 8
  fi
  keeper_lock_release "$LOCK"
) || fail "merge ran while the keeper lock was held (rc=$?)"
[ -f "$Q/$QF" ] || fail "copy removed although the lock was never acquired"
grep -qF -- "locked out" "$V/Pending.md" && fail "Pending.md written without the lock"
rm -f "$Q/$QF"
[ -z "$(find "$V" -maxdepth 1 -name '.Pending-*')" ] || fail "temp file leaked in the vault root"

# 11. a conflict copy whose extra lines are already in the live file merges cleanly, and Pending.md keeps its mode
printf -- '# Pending\n- [ ] a\n' > "$V/Pending.md"; chmod 644 "$V/Pending.md"
QF="1700000004-Pending.sync-conflict-20261010-050505-MBP.md"
printf -- '# Pending\n- [ ] a\n- [ ] b\n' > "$Q/$QF"
"$SCRIPT" merge "$QF" --vault "$V" >/dev/null || fail "heading already present in Pending.md should not block the merge"
[ ! -f "$Q/$QF" ] || fail "fully covered copy should be removed"
grep -qxF -- "- [ ] b" "$V/Pending.md" || fail "item b not merged"
MODE="$(stat -c %a "$V/Pending.md" 2>/dev/null || stat -f %Lp "$V/Pending.md")"
[ "$MODE" = "644" ] || fail "Pending.md mode changed to $MODE"

# 10. option without a value fails with the script's own message
ERR="$("$SCRIPT" list --vault 2>&1)" && fail "--vault with no value should exit non-zero"
grep -qF -- "--vault requires a value" <<<"$ERR" || fail "missing-value message not shown; got: $ERR"

# 12. diff: an unreadable folder elsewhere in the vault does not hide the nested live note
rm -f "$V/Live.md"
mkdir -p "$V/Notes" "$V/Locked"
echo "# Nested live" > "$V/Notes/Nested.md"
QF="1700000005-Nested.sync-conflict-20261010-060606-MBP.md"
echo "# Nested conflict" > "$Q/$QF"
chmod 000 "$V/Locked"
DIFF_OUT="$("$SCRIPT" diff "$QF" --vault "$V" 2>/dev/null)" || true
chmod 755 "$V/Locked"
grep -q -- "^--- live: .*/Notes/Nested.md$" <<<"$DIFF_OUT" || fail "unreadable folder hid the nested live note; got: $DIFF_OUT"
rm -f "$Q/$QF"

# 13. diff: a vault-root note wins a stem collision, and the collision is reported
echo "# Root dup" > "$V/Dup.md"
mkdir -p "$V/A"; echo "# A dup" > "$V/A/Dup.md"
QF="1700000006-Dup.sync-conflict-20261010-070707-MBP.md"
echo "# Dup conflict" > "$Q/$QF"
DIFF_ERR="$TMP/dup.err"
DIFF_OUT="$("$SCRIPT" diff "$QF" --vault "$V" 2>"$DIFF_ERR")"
grep -q -- "^--- live: .*/vault/Dup.md$" <<<"$DIFF_OUT" || fail "root note should win the stem collision; got: $DIFF_OUT"
grep -qF -- "2 notes named Dup.md" "$DIFF_ERR" || fail "root-wins collision not warned; got: $(cat "$DIFF_ERR")"

# 14. diff: with no root note, the nested pick is deterministic and warned
rm -f "$V/Dup.md"
mkdir -p "$V/Z"; echo "# Z dup" > "$V/Z/Dup.md"
DIFF_OUT="$("$SCRIPT" diff "$QF" --vault "$V" 2>"$DIFF_ERR")"
grep -q -- "^--- live: .*/vault/A/Dup.md$" <<<"$DIFF_OUT" || fail "nested pick should be the sorted first match; got: $DIFF_OUT"
grep -qF -- "2 notes named Dup.md" "$DIFF_ERR" || fail "nested collision not warned; got: $(cat "$DIFF_ERR")"
rm -f "$Q/$QF"

# 15. merge: when Pending.md's mode cannot be read, the merge stops and keeps the copy
REAL_STAT="$(command -v stat)"
mkdir -p "$TMP/stub"
cat > "$TMP/stub/stat" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *%a*|*%Lp*) exit 1 ;;
  *) exec "$REAL_STAT" "\$@" ;;
esac
STUB
chmod +x "$TMP/stub/stat"
printf -- '- [ ] a\n' > "$V/Pending.md"; chmod 644 "$V/Pending.md"
QF="1700000007-Pending.sync-conflict-20261010-080808-MBP.md"
printf -- '- [ ] mode probe\n' > "$Q/$QF"
if ERR="$(PATH="$TMP/stub:$PATH" "$SCRIPT" merge "$QF" --vault "$V" 2>&1 >/dev/null)"; then
  fail "merge should fail when Pending.md's mode cannot be read"
fi
[ -f "$Q/$QF" ] || fail "quarantine copy deleted although the merge was not applied"
grep -qF -- "mode probe" "$V/Pending.md" && fail "Pending.md swapped without its mode"
grep -qF -- "could not read mode" <<<"$ERR" || fail "mode failure not reported; got: $ERR"
rm -f "$Q/$QF"

# 16. discard with symlinked quarantine parent refuses and leaves outside sentinel byte-identical
OUTSIDE="$TMP/outside"
mkdir -p "$OUTSIDE" "$TMP/outside-baseline"
SENTINEL_DISCARD="1700000010-Live.sync-conflict-20261010-090909-MBP.md"
printf 'outside live sentinel content\n' > "$OUTSIDE/$SENTINEL_DISCARD"
cp "$OUTSIDE/$SENTINEL_DISCARD" "$TMP/outside-baseline/$SENTINEL_DISCARD"

V_SYM="$TMP/vault-sym"
mkdir -p "$V_SYM"
ln -s "$OUTSIDE" "$V_SYM/.vaultkeeper-quarantine"

if ERR="$("$SCRIPT" discard "$SENTINEL_DISCARD" --vault "$V_SYM" 2>&1)"; then
  fail "discard should refuse symlinked quarantine parent"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "discard did not report refusing symlink; got: $ERR"
cmp -s "$OUTSIDE/$SENTINEL_DISCARD" "$TMP/outside-baseline/$SENTINEL_DISCARD" || fail "outside sentinel modified by discard"

# 17. machine-owned merge with symlinked quarantine parent refuses and leaves outside sentinel byte-identical
SENTINEL_LIBRARIAN="1700000011-Librarian.sync-conflict-20261010-101010-MBP.md"
printf 'outside librarian sentinel content\n' > "$OUTSIDE/$SENTINEL_LIBRARIAN"
cp "$OUTSIDE/$SENTINEL_LIBRARIAN" "$TMP/outside-baseline/$SENTINEL_LIBRARIAN"

if ERR="$("$SCRIPT" merge "$SENTINEL_LIBRARIAN" --vault "$V_SYM" 2>&1)"; then
  fail "machine-owned merge should refuse symlinked quarantine parent"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "machine-owned merge did not report refusing symlink; got: $ERR"
cmp -s "$OUTSIDE/$SENTINEL_LIBRARIAN" "$TMP/outside-baseline/$SENTINEL_LIBRARIAN" || fail "outside sentinel modified by machine-owned merge"

# 18. Pending merge with symlinked quarantine parent refuses and leaves outside sentinel and Pending.md byte-identical
SENTINEL_PENDING="1700000012-Pending.sync-conflict-20261010-111111-MBP.md"
printf -- '- [ ] outside task\n' > "$OUTSIDE/$SENTINEL_PENDING"
cp "$OUTSIDE/$SENTINEL_PENDING" "$TMP/outside-baseline/$SENTINEL_PENDING"
printf -- '- [ ] vault task\n' > "$V_SYM/Pending.md"
cp "$V_SYM/Pending.md" "$TMP/outside-baseline/Pending.md"

if ERR="$("$SCRIPT" merge "$SENTINEL_PENDING" --vault "$V_SYM" 2>&1)"; then
  fail "Pending merge should refuse symlinked quarantine parent"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "Pending merge did not report refusing symlink; got: $ERR"
cmp -s "$OUTSIDE/$SENTINEL_PENDING" "$TMP/outside-baseline/$SENTINEL_PENDING" || fail "outside sentinel modified by Pending merge"
cmp -s "$V_SYM/Pending.md" "$TMP/outside-baseline/Pending.md" || fail "Pending.md modified by refused Pending merge"

# 19. diff and list with symlinked quarantine parent refuse and exit non-zero
if ERR="$("$SCRIPT" diff "$SENTINEL_DISCARD" --vault "$V_SYM" 2>&1)"; then
  fail "diff should refuse symlinked quarantine parent"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "diff did not report refusing symlink; got: $ERR"

if ERR="$("$SCRIPT" list --vault "$V_SYM" 2>&1)"; then
  fail "list should refuse symlinked quarantine parent"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "list did not report refusing symlink; got: $ERR"

# 20. discard and machine-owned merge are performed under the keeper lock
QF_DISCARD="1700000020-Live.sync-conflict-20261010-121212-MBP.md"
printf 'lock test discard\n' > "$Q/$QF_DISCARD"
(
  . "$ROOT_DIR/scripts/lib/note-hash.sh"
  LOCK="$(keeper_lock_acquire "$(cd "$V" && pwd -P)")" || exit 9
  if KEEPER_LOCK_TIMEOUT_SECONDS=1 "$SCRIPT" discard "$QF_DISCARD" --vault "$V" >/dev/null 2>&1; then
    keeper_lock_release "$LOCK"; exit 8
  fi
  keeper_lock_release "$LOCK"
) || fail "discard ran while the keeper lock was held (rc=$?)"
[ -f "$Q/$QF_DISCARD" ] || fail "discard removed file although the lock was held"
rm -f "$Q/$QF_DISCARD"

QF_MACHINE="1700000021-Librarian.sync-conflict-20261010-131313-MBP.md"
printf 'lock test librarian\n' > "$Q/$QF_MACHINE"
(
  . "$ROOT_DIR/scripts/lib/note-hash.sh"
  LOCK="$(keeper_lock_acquire "$(cd "$V" && pwd -P)")" || exit 9
  if KEEPER_LOCK_TIMEOUT_SECONDS=1 "$SCRIPT" merge "$QF_MACHINE" --vault "$V" >/dev/null 2>&1; then
    keeper_lock_release "$LOCK"; exit 8
  fi
  keeper_lock_release "$LOCK"
) || fail "machine merge ran while the keeper lock was held (rc=$?)"
[ -f "$Q/$QF_MACHINE" ] || fail "machine merge removed file although the lock was held"
rm -f "$Q/$QF_MACHINE"

# 21. target paths prefixed with .vaultkeeper-quarantine/ or absolute path resolve; traversal is refused
QF_PREFIX="1700000022-Live.sync-conflict-20261010-141414-MBP.md"
printf 'prefix test\n' > "$Q/$QF_PREFIX"
"$SCRIPT" diff ".vaultkeeper-quarantine/$QF_PREFIX" --vault "$V" >/dev/null || fail "prefixed target failed to resolve"
"$SCRIPT" diff "$V/.vaultkeeper-quarantine/$QF_PREFIX" --vault "$V" >/dev/null || fail "absolute target failed to resolve"
if "$SCRIPT" diff "../outside/sentinel" --vault "$V" >/dev/null 2>&1; then
  fail "path traversal target should be refused"
fi
rm -f "$Q/$QF_PREFIX"

# 22. leaf symlinks are refused
QF_LEAF_SYM="1700000023-Live.sync-conflict-20261010-151515-MBP.md"
ln -s "$V/Pending.md" "$Q/$QF_LEAF_SYM"
if ERR="$("$SCRIPT" discard "$QF_LEAF_SYM" --vault "$V" 2>&1)"; then
  fail "discard should refuse leaf symlink"
fi
grep -qF -- "refusing symlink" <<<"$ERR" || fail "leaf symlink refusal message missing; got: $ERR"
[ -L "$Q/$QF_LEAF_SYM" ] || fail "leaf symlink was removed"
rm -f "$Q/$QF_LEAF_SYM"

# 23. diff refuses a live note that is a symlink and reads nothing through it
QF_LIVE_SYM="1700000024-LiveLink.sync-conflict-20261010-161616-MBP.md"
printf 'conflict body\n' > "$Q/$QF_LIVE_SYM"
printf 'outside live content\n' > "$TMP/outside-live.md"
ln -s "$TMP/outside-live.md" "$V/LiveLink.md"
if ERR="$("$SCRIPT" diff "$QF_LIVE_SYM" --vault "$V" 2>&1)"; then
  fail "diff should refuse a symlinked live note"
fi
grep -qE -- "refusing symlink .*/vault/LiveLink\.md$" <<<"$ERR" || fail "live symlink refusal message missing; got: $ERR"
grep -qF -- "outside live content" <<<"$ERR" && fail "diff leaked content through the live symlink"
rm -f "$Q/$QF_LIVE_SYM" "$V/LiveLink.md"

# 24. an absolute path outside the quarantine is refused with a containment message
printf 'elsewhere\n' > "$V/elsewhere.md"
if ERR="$("$SCRIPT" discard "$V/elsewhere.md" --vault "$V" 2>&1)"; then
  fail "discard should refuse an absolute path outside the quarantine"
fi
grep -qF -- "refusing path outside .vaultkeeper-quarantine" <<<"$ERR" || fail "outside-path refusal message missing; got: $ERR"
[ -f "$V/elsewhere.md" ] || fail "file outside the quarantine was removed"
rm -f "$V/elsewhere.md"

# 25. #248 — a quarantine copy that cannot be removed is reported, not celebrated.
# discard/machine-merge/Pending-merge all print success right after `rm -f`, which
# returns 0 only when the file is gone. Make rm fail for the quarantine path and each
# arm must exit non-zero, name the file, and leave the copy on disk.
# Only the quarantine copies fail; every other rm (temp files, locks) keeps working,
# so a failure at one site cannot mask the others.
REAL_RM="$(command -v rm)"
mkdir -p "$TMP/stubbin"
cat > "$TMP/stubbin/rm" <<STUB
#!/usr/bin/env bash
if [ "\${STUB_RM_FAIL:-0}" = 1 ]; then
  for arg in "\$@"; do
    case "\$arg" in
      *.vaultkeeper-quarantine/*) exit 1 ;;
    esac
  done
fi
exec "$REAL_RM" "\$@"
STUB
chmod +x "$TMP/stubbin/rm"

rm_arm() {
  local label="$1" sub="$2" qf="$3"
  local out rc=0
  out="$(PATH="$TMP/stubbin:$PATH" STUB_RM_FAIL=1 "$SCRIPT" "$sub" "$qf" --vault "$V" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || fail "$label: a failed rm should exit non-zero, got 0 (output: $out)"
  grep -qF -- "could not remove" <<<"$out" || fail "$label: removal failure not reported; got: $out"
  grep -qF -- "$qf" <<<"$out" || fail "$label: failure message does not name $qf; got: $out"
  [ -f "$Q/$qf" ] || fail "$label: quarantine copy was removed anyway"
  # A later success on the same file must still work — the stub only fails while armed.
  "$SCRIPT" "$sub" "$qf" --vault "$V" >/dev/null || fail "$label: same file could not be resolved once rm worked again"
  [ ! -f "$Q/$qf" ] || fail "$label: quarantine copy left behind after a successful resolve"
}

QF_RM_DISCARD="1700000030-Live.sync-conflict-20261010-171717-MBP.md"
printf 'rm arm discard\n' > "$Q/$QF_RM_DISCARD"
rm_arm "discard" "discard" "$QF_RM_DISCARD"

QF_RM_MACHINE="1700000031-Librarian.sync-conflict-20261010-181818-MBP.md"
printf 'rm arm librarian\n' > "$Q/$QF_RM_MACHINE"
rm_arm "machine-owned merge" "merge" "$QF_RM_MACHINE"

printf -- '- [ ] base task\n' > "$V/Pending.md"
QF_RM_PENDING="1700000032-Pending.sync-conflict-20261010-191919-MBP.md"
printf -- '- [ ] rm arm task\n' > "$Q/$QF_RM_PENDING"
rm_arm "Pending merge" "merge" "$QF_RM_PENDING"

# The Pending arm applies the merge before it clears the copy, so when the clear fails
# the operator must be told the merge landed and the copy survived, and must not be
# told the file was cleared.
printf -- '- [ ] base task\n' > "$V/Pending.md"
printf -- '- [ ] rerun task\n' > "$Q/$QF_RM_PENDING"
rc=0
ERR="$(PATH="$TMP/stubbin:$PATH" STUB_RM_FAIL=1 "$SCRIPT" merge "$QF_RM_PENDING" --vault "$V" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] || fail "Pending clear failure should exit non-zero (got: $ERR)"
[ -f "$Q/$QF_RM_PENDING" ] || fail "quarantine copy removed although the clear failed"
grep -qxF -- "- [ ] rerun task" "$V/Pending.md" || fail "merge was not applied before the failed clear; got: $ERR"
grep -qF -- "could not be cleared" <<<"$ERR" || fail "failure did not say the copy was kept; got: $ERR"
grep -qF -- "and cleared" <<<"$ERR" && fail "reported a clear that did not happen; got: $ERR"
rm -f "$Q/$QF_RM_PENDING"

# 26. #248 — a failed quarantine read is not reported as an empty quarantine.
# `find ... 2>/dev/null` swallowed the error, collapsed to an empty list, and exited 0
# with "Quarantine is empty." The stub stands in for the real find behaviour that made
# this easy to miss: it exits 0 and only mentions the problem on stderr, which is what
# find does on a directory it cannot read.
mkdir -p "$TMP/stubbin"
cat > "$TMP/stubbin/find" <<'STUB'
#!/bin/sh
if [ "${STUB_FIND_FAIL:-0}" = "1" ]; then
  printf '%s: Permission denied\n' "find" >&2
  exit 0
fi
exec /usr/bin/find "$@"
STUB
chmod +x "$TMP/stubbin/find"

READ_Q="$TMP/readable-q-vault"
mkdir -p "$READ_Q/.vaultkeeper-quarantine"
echo "sanity" > "$READ_Q/.vaultkeeper-quarantine/1700000039-Ready.sync-conflict-20261010-191919-MBP.md"
OUT="$(PATH="$TMP/stubbin:$PATH" STUB_FIND_FAIL=0 "$SCRIPT" list --vault "$READ_Q" 2>&1)" ||
  fail "readable quarantine should list; got: $OUT"
grep -qF -- "Quarantined conflicts" <<<"$OUT" || fail "stubbed find did not pass through; got: $OUT"

rc=0
OUT="$(PATH="$TMP/stubbin:$PATH" STUB_FIND_FAIL=1 "$SCRIPT" list --vault "$READ_Q" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] || fail "a failed quarantine read should exit non-zero (got: $OUT)"
grep -qF -- "could not read quarantine directory" <<<"$OUT" || fail "failed read not reported; got: $OUT"
grep -qF -- "Quarantine is empty" <<<"$OUT" && fail "failed read reported as empty; got: $OUT"

rm -rf "$READ_Q"

# A real unwritable quarantine directory must preserve the copy and allow a deduplicated retry.
(
  vault="$TMP/readonly-quarantine"; q_dir="$vault/.vaultkeeper-quarantine"
  mkdir -p "$q_dir"
  q_name="1700000040-Pending.sync-conflict-readonly.md"
  printf -- '- [ ] existing task\n' > "$vault/Pending.md"
  awk 'BEGIN { for (i = 1; i <= 10000; i++) print "- [ ] fixture task " i }' >> "$vault/Pending.md"
  printf -- '- [x] existing task\n- [ ] retry task' > "$q_dir/$q_name"
  cp "$q_dir/$q_name" "$vault/before-copy"
  if ! chmod 500 "$q_dir" || [ -w "$q_dir" ]; then
    printf 'SKIP: cannot enforce an unwritable quarantine directory for this user/filesystem\n'
    exit 0
  fi
  rc=0
  out="$("$SCRIPT" merge "$q_name" --vault "$vault" 2>&1)" || rc=$?
  chmod 700 "$q_dir"
  [ "$rc" -ne 0 ] || fail "unwritable quarantine reported success: $out"
  grep -qF 'could not be cleared' <<<"$out" || fail "unwritable quarantine was not diagnosed"
  cmp -s "$q_dir/$q_name" "$vault/before-copy" || fail "failed cleanup changed or removed the copy"
  grep -qxF -- '- [ ] retry task' "$vault/Pending.md" || fail "merge did not land before failed cleanup"
  "$SCRIPT" merge "$q_name" --vault "$vault" >/dev/null || fail "retry after restoring directory permissions failed"
  [ "$(grep -cF 'existing task' "$vault/Pending.md")" -eq 1 ] || fail "retry duplicated an existing task"
  [ "$(grep -cFx -- '- [ ] retry task' "$vault/Pending.md")" -eq 1 ] || fail "retry duplicated a task from the old copy"
  [ ! -e "$q_dir/$q_name" ] || fail "successful retry did not clear the Pending copy"
)

# A failed Pending read must keep the original even if the containing directory is writable.
(
  vault="$TMP/pending-read"; q_dir="$vault/.vaultkeeper-quarantine"
  mkdir -p "$q_dir"
  q_name="1700000040-Pending.sync-conflict-read.md"
  q_file="$q_dir/$q_name"
  printf -- '- [ ] original\n' > "$vault/Pending.md"
  printf -- '- [ ] first input\n- [ ] final unterminated' > "$q_file"
  cp "$vault/Pending.md" "$vault/before-pending"
  cp "$q_file" "$vault/before-copy"
  chmod 000 "$q_file"
  if [ ! -r "$q_file" ]; then
    rc=0
    out="$("$SCRIPT" merge "$q_name" --vault "$vault" 2>&1)" || rc=$?
    chmod 600 "$q_file" 2>/dev/null || :
    [ "$rc" -ne 0 ] || fail "unreadable Pending copy reported success: $out"
    cmp -s "$q_file" "$vault/before-copy" || fail "unreadable Pending copy was changed or removed"
    cmp -s "$vault/Pending.md" "$vault/before-pending" || fail "unreadable Pending copy changed Pending.md"
    [ -z "$(find "$vault" -maxdepth 1 -name '.Pending-*' -print)" ] || fail "failed read left staged Pending output"
  else
    chmod 600 "$q_file"
  fi

  bin="$TMP/partial-read-bin"; mkdir -p "$bin"
  cat > "$bin/cat" <<'STUB'
#!/bin/sh
if [ "${1##*/}" = "$PENDING_READ_FAIL" ]; then
  printf '%s\n' '- [ ] partial output'
  exit 1
fi
exec /bin/cat "$@"
STUB
  chmod +x "$bin/cat"
  rc=0
  out="$(PENDING_READ_FAIL="$q_name" PATH="$bin:$PATH" "$SCRIPT" merge "$q_name" --vault "$vault" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || fail "partial Pending read reported success: $out"
  grep -qF 'quarantine copy kept' <<<"$out" || fail "partial Pending read was not diagnosed"
  cmp -s "$q_file" "$vault/before-copy" || fail "partial Pending read changed or removed the copy"
  cmp -s "$vault/Pending.md" "$vault/before-pending" || fail "partial Pending read published output"
  [ -z "$(find "$vault" -maxdepth 1 -name '.Pending-*' -print)" ] || fail "partial read left staged Pending output"
  "$SCRIPT" merge "$q_name" --vault "$vault" >/dev/null || fail "retry after a read failure failed"
  [ "$(grep -cFx -- '- [ ] first input' "$vault/Pending.md")" -eq 1 ] || fail "retry lost or duplicated the first task"
  [ "$(grep -cFx -- '- [ ] final unterminated' "$vault/Pending.md")" -eq 1 ] || fail "retry lost or duplicated the final task"
  [ ! -e "$q_file" ] || fail "successful retry did not clear the Pending copy"
)

# Bash cannot carry NUL bytes in task text. Reject that copy before a merge can alter it.
(
  vault="$TMP/pending-nul"; q_dir="$vault/.vaultkeeper-quarantine"
  mkdir -p "$q_dir"
  q_name="1700000042-Pending.sync-conflict-nul.md"
  q_file="$q_dir/$q_name"
  printf -- '- [ ] original\n' > "$vault/Pending.md"
  printf -- '- [ ] valid first task\n- [ ] before\000after\n' > "$q_file"
  cp "$vault/Pending.md" "$vault/before-pending"
  cp "$q_file" "$vault/before-copy"
  rc=0
  out="$("$SCRIPT" merge "$q_name" --vault "$vault" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || fail "Pending input containing NUL reported success: $out"
  grep -qF 'NUL' <<<"$out" || fail "NUL input was not diagnosed"
  cmp -s "$q_file" "$vault/before-copy" || fail "NUL input was changed or removed"
  cmp -s "$vault/Pending.md" "$vault/before-pending" || fail "partial NUL input reached Pending.md"
  [ -z "$(find "$vault" -maxdepth 1 -name '.Pending-*' -print)" ] || fail "NUL input leaked staged files"
)

# Check each list failure independently so an error on one command cannot cover for another.
for problem in stage diagnostics find-status cleanup size; do (
  vault="$TMP/list-$problem"; q_dir="$vault/.vaultkeeper-quarantine"
  bin="$vault/bin"; work="$vault/tmp"
  mkdir -p "$q_dir" "$bin" "$work"
  printf 'list fixture\n' > "$q_dir/1700000041-Example.sync-conflict.md"
  cat > "$bin/mktemp" <<'STUB'
#!/bin/sh
[ "$LIST_PROBLEM" != stage ] || exit 1
exec /usr/bin/mktemp "$@"
STUB
  cat > "$bin/find" <<'STUB'
#!/bin/sh
case "$LIST_PROBLEM" in
  diagnostics) printf '%s\n' 'find: diagnostic fixture' >&2; exit 0 ;;
  find-status) exit 1 ;;
esac
exec /usr/bin/find "$@"
STUB
  cat > "$bin/cat" <<'STUB'
#!/bin/sh
[ "$LIST_PROBLEM" != diagnostics ] || exit 1
exec /bin/cat "$@"
STUB
  cat > "$bin/rm" <<'STUB'
#!/bin/sh
[ "$LIST_PROBLEM" != cleanup ] || exit 1
exec /bin/rm "$@"
STUB
  cat > "$bin/wc" <<'STUB'
#!/bin/sh
[ "$LIST_PROBLEM" != size ] || exit 1
exec /usr/bin/wc "$@"
STUB
  chmod +x "$bin/"*
  rc=0
  out="$(LIST_PROBLEM="$problem" TMPDIR="$work" PATH="$bin:$PATH" "$SCRIPT" list --vault "$vault" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || fail "$problem failure reported a successful list: $out"
  ! grep -qF 'Quarantine is empty' <<<"$out" || fail "$problem failure reported an empty list"
  case "$problem" in
    stage) expected='could not stage quarantine diagnostics' ;;
    diagnostics) expected='could not read quarantine diagnostics' ;;
    find-status) expected='could not read quarantine directory' ;;
    cleanup) expected='could not remove quarantine diagnostics' ;;
    size) expected='could not read size' ;;
  esac
  grep -qF "$expected" <<<"$out" || fail "$problem failure was not diagnosed: $out"
  if [ "$problem" != cleanup ]; then
    [ -z "$(find "$work" -type f -print)" ] || fail "$problem failure leaked staged diagnostics"
  fi
); done

echo "PASS: vaultkeeper-resolve-quarantine"
