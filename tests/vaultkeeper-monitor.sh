#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "${ROOT_DIR}/scripts/lib/note-hash.sh"
. "${ROOT_DIR}/scripts/lib/keeper-state.sh"
. "${ROOT_DIR}/scripts/lib/keeper-monitor.sh"
_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vk-monitor-XXXXXX")"; trap 'rm -rf "$TMP"' EXIT

export XDG_CACHE_HOME="$TMP/cache"
V="$TMP/vault"
mkdir -p "$V/.vaultkeeper-quarantine"

# 1. Non-CEO vault run: cache state recorded, no errors
keeper_monitor_tick "$V" "GAP	a.md	tags" "test-host"
CACHE_DIR="$(keeper_cache_dir "$V")"
[ -f "$CACHE_DIR/monitor.state" ] || fail "monitor.state not written to cache"
[ ! -d "$V/CEO" ] || fail "CEO directory must not be created on non-CEO vault"

# 2. CEO vault: setup CEO/alerts and CEO/inbox.md
mkdir -p "$V/CEO/alerts"
touch "$V/CEO/inbox.md"

# Quarantine is currently empty
keeper_monitor_tick "$V" "GAP	a.md	tags" "test-host"
# Quarantine is empty, so no firing alert written yet
[ ! -f "$V/CEO/alerts/vaultkeeper-quarantine.md" ] || fail "quarantine alert should not fire on empty quarantine"

# Add a quarantined conflict
echo "conflict" > "$V/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"

# Run tick: should detect transition clear -> firing
keeper_monitor_tick "$V" "GAP	a.md	tags" "test-host"
[ -f "$V/CEO/alerts/vaultkeeper-quarantine.md" ] || fail "quarantine alert file not written"
grep -q "status: firing" "$V/CEO/alerts/vaultkeeper-quarantine.md" || fail "quarantine alert should be firing"
grep -q "Resolve" "$V/CEO/inbox.md" || fail "inbox task should be created on transition"
INBOX_COUNT="$(grep -c "Resolve" "$V/CEO/inbox.md")"
[ "$INBOX_COUNT" -eq 1 ] || fail "inbox should have exactly 1 task, got $INBOX_COUNT"

# Second tick with unchanged quarantine: must NOT duplicate inbox task
keeper_monitor_tick "$V" "GAP	a.md	tags" "test-host"
INBOX_COUNT_2="$(grep -c "Resolve" "$V/CEO/inbox.md")"
[ "$INBOX_COUNT_2" -eq 1 ] || fail "unchanged tick duplicated inbox task: $INBOX_COUNT_2"

# 3. Clear quarantine; the alert rewrite keeps the alert's mode
rm -f "$V/.vaultkeeper-quarantine/"*
chmod 644 "$V/CEO/alerts/vaultkeeper-quarantine.md"
keeper_monitor_tick "$V" "GAP	a.md	tags" "test-host"
[ "$(_mode "$V/CEO/alerts/vaultkeeper-quarantine.md")" = "644" ] || fail "quarantine alert rewrite changed its mode"
grep -q "status: clear" "$V/CEO/alerts/vaultkeeper-quarantine.md" || fail "quarantine alert should transition to clear"

# 4. Gap growth alert: introduce 6 new gaps (delta >= 5)
CAND_GAPS="$(printf 'GAP\t%s\ttags\n' 1 2 3 4 5 6 7)"
keeper_monitor_tick "$V" "$CAND_GAPS" "test-host"
[ -f "$V/CEO/alerts/vaultkeeper-gaps.md" ] || fail "gaps alert not written on growth"
grep -q "status: firing" "$V/CEO/alerts/vaultkeeper-gaps.md" || fail "gaps alert should be firing on growth >= 5"
grep -q "Frontmatter gaps grew" "$V/CEO/inbox.md" || fail "gaps growth task not escalated to inbox"

# Unchanged gap tick: must NOT duplicate inbox task, and the alert rewrite keeps its mode
chmod 644 "$V/CEO/alerts/vaultkeeper-gaps.md"
keeper_monitor_tick "$V" "$CAND_GAPS" "test-host"
[ "$(_mode "$V/CEO/alerts/vaultkeeper-gaps.md")" = "644" ] || fail "gaps alert rewrite changed its mode"
GAP_INBOX_COUNT="$(grep -c "Frontmatter gaps grew" "$V/CEO/inbox.md")"
[ "$GAP_INBOX_COUNT" -eq 1 ] || fail "unchanged gap tick duplicated inbox task"

# 5. A faulted (quarantine-only) tick must not move the gap baseline, so the next healthy tick raises no false alert
V2="$TMP/vault2"; mkdir -p "$V2/.vaultkeeper-quarantine" "$V2/CEO/alerts"; touch "$V2/CEO/inbox.md"
HUNDRED="$(printf 'GAP\t%s\ttags\n' $(seq 1 100))"
keeper_monitor_tick "$V2" "$HUNDRED" "test-host"
keeper_monitor_tick "$V2" "" "test-host" quarantine-only
keeper_monitor_tick "$V2" "$HUNDRED" "test-host"
[ ! -f "$V2/CEO/alerts/vaultkeeper-gaps.md" ] || fail "fault tick poisoned the gap baseline: $(cat "$V2/CEO/alerts/vaultkeeper-gaps.md")"
grep -q "Frontmatter gaps grew" "$V2/CEO/inbox.md" && fail "false gap-growth task after a faulted tick"
# quarantine is still monitored on the faulted tick
echo "c" > "$V2/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
keeper_monitor_tick "$V2" "" "test-host" quarantine-only
grep -q "status: firing" "$V2/CEO/alerts/vaultkeeper-quarantine.md" || fail "quarantine not monitored on a faulted tick"

# 6. A later clear -> firing transition escalates again once the earlier task was ticked off
V3="$TMP/vault3"; mkdir -p "$V3/.vaultkeeper-quarantine" "$V3/CEO/alerts"; touch "$V3/CEO/inbox.md"
QF3="$V3/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
echo c > "$QF3"; keeper_monitor_tick "$V3" "" "test-host"
sed -i.bak 's/^- \[ \] Resolve/- [x] Resolve/' "$V3/CEO/inbox.md"; rm -f "$V3/CEO/inbox.md.bak"
rm -f "$QF3"; keeper_monitor_tick "$V3" "" "test-host"
echo c > "$QF3"; keeper_monitor_tick "$V3" "" "test-host"
[ "$(grep -c -- '^- \[ \] Resolve' "$V3/CEO/inbox.md")" -eq 1 ] || fail "second transition did not re-escalate; inbox: $(cat "$V3/CEO/inbox.md")"

# 7. A faulted tick with no saved state must not seed the gap baseline at zero
V4="$TMP/vault4"; mkdir -p "$V4/.vaultkeeper-quarantine" "$V4/CEO/alerts"; touch "$V4/CEO/inbox.md"
keeper_monitor_tick "$V4" "" "test-host" quarantine-only
keeper_monitor_tick "$V4" "$HUNDRED" "test-host"
[ ! -f "$V4/CEO/alerts/vaultkeeper-gaps.md" ] || fail "first-ever faulted tick seeded a zero gap baseline"

# 8. The inbox escalation re-checks under the lock: a line another tick appended while
# this one waited for the lock is not duplicated
V5="$TMP/vault5"; mkdir -p "$V5/.vaultkeeper-quarantine" "$V5/CEO/alerts"; touch "$V5/CEO/inbox.md"
echo c > "$V5/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
PAUSE="$TMP/pause5"
( KEEPER_TEST_PAUSE_POINT=before_lock_owner KEEPER_TEST_PAUSE_DIR="$PAUSE" \
    keeper_monitor_tick "$V5" "" "test-host" ) &
TICK_PID=$!
for _i in $(seq 1 500); do [ -e "$PAUSE/ready" ] && break; sleep 0.01; done
[ -e "$PAUSE/ready" ] || { kill "$TICK_PID" 2>/dev/null; fail "tick never reached the inbox lock"; }
printf '\n- [ ] Resolve 1 quarantined sync conflict(s) from another tick\n' >> "$V5/CEO/inbox.md"
: > "$PAUSE/continue"
wait "$TICK_PID" || fail "paused tick failed"
[ "$(grep -c -- '^- \[ \] Resolve' "$V5/CEO/inbox.md")" -eq 1 ] \
  || fail "escalation duplicated a line appended while it waited for the lock: $(cat "$V5/CEO/inbox.md")"

# 9. With the lock held elsewhere the escalation is parked, never appended unlocked (#238),
# and the tick does not acknowledge the transition that earned it
V6="$TMP/vault6"; mkdir -p "$V6/.vaultkeeper-quarantine" "$V6/CEO/alerts"; touch "$V6/CEO/inbox.md"
echo c > "$V6/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
HELD="$(keeper_lock_acquire "$(cd "$V6" && pwd -P)")" || fail "could not hold the keeper lock"
ERR6="$(KEEPER_LOCK_TIMEOUT_SECONDS=1 keeper_monitor_tick "$V6" "" "test-host" 2>&1 >/dev/null)" \
  || { keeper_lock_release "$HELD"; fail "tick failed while the lock was held: $ERR6"; }
keeper_lock_release "$HELD"
[ ! -s "$V6/CEO/inbox.md" ] || fail "unlocked fallback appended past a held lock: $(cat "$V6/CEO/inbox.md")"
PENDING6="$(_km_pending_file "$(keeper_cache_dir "$(cd "$V6" && pwd -P)")")"
[ -s "$PENDING6" ] || fail "locked-out escalation was not parked; got: $(cat "$PENDING6" 2>&1)"
grep -qF "inbox lock unavailable" <<<"$ERR6" || fail "deferral was silent; got: $ERR6"
grep -qF "escalations deferred" <<<"$ERR6" || fail "deferral did not report the withheld acknowledgement; got: $ERR6"
[ ! -f "$(keeper_cache_dir "$V6")/monitor.state" ] \
  || fail "a deferred escalation acknowledged its transition; state was saved"

# 9b. The parked task is delivered by a later tick, exactly once, and the queue empties
keeper_monitor_tick "$V6" "" "test-host" || { fail "delivery tick failed"; cat "$V6/CEO/inbox.md" >&2; }
[ "$(grep -c -- '^- \[ \] Resolve' "$V6/CEO/inbox.md")" -eq 1 ] \
  || fail "parked task did not land exactly once; inbox: $(cat "$V6/CEO/inbox.md")"
[ ! -e "$PENDING6" ] || fail "queue still holds a delivered task: $(cat "$PENDING6")"
[ -f "$(keeper_cache_dir "$V6")/monitor.state" ] || fail "state not saved once the escalation was delivered"
keeper_monitor_tick "$V6" "" "test-host"
[ "$(grep -c -- '^- \[ \] Resolve' "$V6/CEO/inbox.md")" -eq 1 ] || fail "delivery duplicated the task"

# 9c. The regression #238 describes: a cooperating writer holds the lock with a staged older
# copy of the inbox. An unlocked append would be published over and lost while the monitor had
# already recorded the transition, so the task would never come back. Parking keeps it.
V6C="$TMP/vault6c"; mkdir -p "$V6C/.vaultkeeper-quarantine" "$V6C/CEO/alerts"
echo c > "$V6C/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
printf '# Inbox\n' > "$V6C/CEO/inbox.md"
C6C="$(cd "$V6C" && pwd -P)"
HELD="$(keeper_lock_acquire "$C6C")" || fail "could not hold the keeper lock"
STAGED="$TMP/staged6c.md"; cp "$V6C/CEO/inbox.md" "$STAGED"
# The held lock is reaped as stale after KEEPER_LOCK_STALE_SECONDS, so the timeout has to be
# shorter than that for the first tick to observe a genuinely unavailable lock rather than
# waiting out the reaper. One second models the issue's one-second-timeout repro.
PENDING6C="$(_km_pending_file "$(keeper_cache_dir "$C6C")")"
ERR6C="$(KEEPER_LOCK_TIMEOUT_SECONDS=1 keeper_monitor_tick "$V6C" "" "test-host" 2>&1 >/dev/null)" \
  || fail "locked-out tick failed instead of deferring: $ERR6C"
grep -qF "inbox lock unavailable" <<<"$ERR6C" || fail "the staged-inbox tick never hit the lock: $ERR6C"
[ -s "$PENDING6C" ] || fail "the escalation was neither appended nor parked; inbox: $(cat "$V6C/CEO/inbox.md")"
keeper_swap_or_clean "$STAGED" "$V6C/CEO/inbox.md" || fail "staged inbox could not be published"
keeper_lock_release "$HELD"
keeper_monitor_tick "$V6C" "" "test-host" || fail "delivery tick failed"
[ "$(grep -c -- '^- \[ \] Resolve' "$V6C/CEO/inbox.md")" -eq 1 ] \
  || fail "escalation was lost to a staged older inbox; inbox: $(cat "$V6C/CEO/inbox.md")"

# A parked incident survives a blank inbox line and a cleared trigger.
V6D="$TMP/vault6d"; mkdir -p "$V6D/.vaultkeeper-quarantine" "$V6D/CEO/alerts"
touch "$V6D/.vaultkeeper-quarantine/conflict.md"
printf '# Inbox\n\n' > "$V6D/CEO/inbox.md"
C6D="$(cd "$V6D" && pwd -P)"
HELD="$(keeper_lock_acquire "$C6D")" || fail "could not hold the keeper lock"
KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$V6D" "" "test-host" 2>/dev/null || fail "parking failed"
keeper_lock_release "$HELD"
rm "$V6D/.vaultkeeper-quarantine/conflict.md"
keeper_monitor_tick "$V6D" "" "test-host" || fail "delivery tick failed after the trigger cleared"
grep -qF 'Resolve 1 quarantined' "$V6D/CEO/inbox.md" || fail "blank line acknowledged an undelivered task"

# 10. A symlinked CEO/inbox.md leaf must be refused, not followed (#237)
V7="$TMP/vault7"; mkdir -p "$V7/.vaultkeeper-quarantine" "$V7/CEO/alerts"
SENTINEL7="$TMP/sentinel7"; : > "$SENTINEL7"
ln -s "$SENTINEL7" "$V7/CEO/inbox.md"
echo c > "$V7/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
ERR7="$(keeper_monitor_tick "$V7" "" "test-host" 2>&1 >/dev/null)" && fail "symlinked inbox tick reported success"
[ "$(grep -c . "$SENTINEL7")" -eq 0 ] || fail "symlinked inbox followed; outside sentinel has: $(cat "$SENTINEL7")"
grep -qF "is a symlink or does not resolve to itself" <<<"$ERR7" || fail "symlinked inbox refusal was silent; got: $ERR7"

# 10b. Once the leaf is repaired the refused transition must still refire, so the
# refused tick (which saves no state — see #237) does not eat the escalation
rm -f "$V7/CEO/inbox.md"; touch "$V7/CEO/inbox.md"
keeper_monitor_tick "$V7" "" "test-host" || fail "repaired-inbox tick failed: $?"
grep -q "Resolve" "$V7/CEO/inbox.md" || fail "refused transition never refired after leaf repair; sent: $(cat "$V7/CEO/inbox.md")"

# 11. A symlinked CEO/alerts parent must not publish quarantine alerts outside (#237)
V8="$TMP/vault8"; mkdir -p "$V8/.vaultkeeper-quarantine" "$V8/CEO"
ALERTS8="$TMP/alerts8"; mkdir -p "$ALERTS8"
ln -s "$ALERTS8" "$V8/CEO/alerts"
echo c > "$V8/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
ERR8="$(keeper_monitor_tick "$V8" "" "test-host" 2>&1 >/dev/null)" && fail "symlinked alerts tick reported success"
[ -z "$(ls -A "$ALERTS8")" ] || fail "symlinked alerts dir received quarantine alert bytes: $(ls -A "$ALERTS8")"
grep -qF "CEO/alerts resolves outside" <<<"$ERR8" || fail "symlinked alerts refusal was silent; got: $ERR8"

# 12. A symlinked CEO/alerts parent must not publish gap alerts outside either (#237);
# a seeding tick is required or the first-ever tick just seeds the gap baseline
V9="$TMP/vault9"; mkdir -p "$V9/.vaultkeeper-quarantine" "$V9/CEO/alerts"
ALERTS9="$TMP/alerts9"; mkdir -p "$ALERTS9"
keeper_monitor_tick "$V9" "GAP	a.md	tags" "test-host" || fail "gap seeding tick failed"
rm -rf "$V9/CEO/alerts"; ln -s "$ALERTS9" "$V9/CEO/alerts"
ERR9="$(keeper_monitor_tick "$V9" "$HUNDRED" "test-host" 2>&1 >/dev/null)" && fail "symlinked gaps tick reported success"
[ -z "$(ls -A "$ALERTS9")" ] || fail "symlinked alerts dir received gap alert bytes: $(ls -A "$ALERTS9")"
grep -qF "CEO/alerts resolves outside" <<<"$ERR9" || fail "symlinked gaps refusal was silent; got: $ERR9"

# 13. A symlinked CEO itself is caught by the same guard, for the whole parent chain:
# quarantine alert and inbox escalation stay off the resolved target.
# The outside target mirrors the attacker's shape (their own alerts/ and inbox.md) so
# the tick would publish there if the guard did not refuse it. The alerts guard refuses
# first, so this pins the quarantine alert and inbox only; the inbox guard is pinned by 14.
V10="$TMP/vault10"; mkdir -p "$V10/.vaultkeeper-quarantine" "$V10/CEO/alerts"
CEO10="$TMP/ceo10"; mkdir -p "$CEO10/alerts"; : > "$CEO10/inbox.md"
rm -rf "$V10/CEO"; ln -s "$CEO10" "$V10/CEO"
echo c > "$V10/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
ERR10="$(keeper_monitor_tick "$V10" "$HUNDRED" "test-host" 2>&1 >/dev/null)" && fail "symlinked CEO tick reported success"
[ -z "$(ls -A "$CEO10/alerts")" ] || fail "symlinked CEO received alert files: $(ls -A "$CEO10/alerts")"
[ ! -s "$CEO10/inbox.md" ] || fail "symlinked CEO received inbox escalation bytes"
grep -qF "CEO/alerts resolves outside" <<<"$ERR10" || fail "symlinked CEO refusal was silent; got: $ERR10"

# 14. The inbox guard on its own: a CEO that resolves elsewhere, an inbox leaf symlink,
# and a missing parent are each refused, and a real inbox passes. The tick never reaches
# the inbox guard behind a symlinked CEO (13), so call it directly.
V11="$TMP/vault11"; mkdir -p "$V11/CEO"; : > "$V11/CEO/inbox.md"
C11="$(cd "$V11" && pwd -P)"
_km_destination_resolves_under_vault "$C11" "$C11/CEO/inbox.md" || fail "real inbox refused by guard"
V12="$TMP/vault12"; mkdir -p "$V12"; OUT12="$TMP/out12"; mkdir -p "$OUT12"; : > "$OUT12/inbox.md"
ln -s "$OUT12" "$V12/CEO"; C12="$(cd "$V12" && pwd -P)"
! _km_destination_resolves_under_vault "$C12" "$C12/CEO/inbox.md" || fail "symlinked CEO passed inbox guard"
V13="$TMP/vault13"; mkdir -p "$V13"; C13="$(cd "$V13" && pwd -P)"
! _km_destination_resolves_under_vault "$C13" "$C13/CEO/inbox.md" || fail "missing CEO passed inbox guard"

# 15. The under-lock re-guard returns 3 and leaves an outside target untouched, and the
# escalate wrapper surfaces a refusal as 3 (not the 1 an append failure returns)
V14="$TMP/vault14"; mkdir -p "$V14/CEO"; S14="$TMP/sentinel14"; : > "$S14"
ln -s "$S14" "$V14/CEO/inbox.md"; C14="$(cd "$V14" && pwd -P)"
RC15=0; _km_append_task_under_lock "$C14" "$C14/CEO/inbox.md" '^- ' '- [ ] x' || RC15=$?
[ "$RC15" -eq 3 ] || fail "locked escalate on symlinked leaf returned $RC15, want 3"
RC15=0; _km_inbox_escalate "$C14" '^- ' '- [ ] x' 2>/dev/null || RC15=$?
[ "$RC15" -eq 3 ] || fail "escalate on symlinked leaf returned $RC15, want 3"
[ ! -s "$S14" ] || fail "outside sentinel received bytes: $(cat "$S14")"

# 15b. Both post-lock re-guards: the pre-lock guard passes, then the destination goes bad.
# The guard is replaced with a call-counted stub that reports PASS results so each branch is
# reached alone, and later blocks redefine it back to a stand-in rather than "restoring" it:
# a definition shadows its name completely, so `command <name>` cannot reach the original once
# it is gone, and `eval "$(declare -f <name>)"` dumps the stub instead of the definition. A
# delegation helper does not work either — it resolves its inner call at call time and recurses
# straight back into whatever stub is installed, which takes the whole file down with it.
_km_destination_resolves_under_vault() { GUARD_N=$((GUARD_N + 1)); [ "$GUARD_N" -le "$PASS_N" ]; }
V16="$TMP/vault16"; mkdir -p "$V16/CEO"; C16="$(cd "$V16" && pwd -P)"
# The queue is keyed by the vault string the escalation path is handed, which is the
# canonical one here — the same key _km_inbox_pending_add parks under.
PENDING16="$(_km_pending_file "$(keeper_cache_dir "$C16")")"
# lock unavailable (keeper_with_lock rc 1): the task is parked, not appended (#238)
: > "$C16/CEO/inbox.md"; GUARD_N=0; PASS_N=1
# The stub has to leave the flag the real acquire-failure path sets: it is the only thing
# that separates "the lock was never taken" from "the append failed", so a stub that omits
# it is modelling a callback failure rather than a lock outage.
# Captured before the stub below is installed. `declare -f` can only produce a renamed copy
# while the original definition is still in place, so a capture placed after the stub copies the
# stub — and the copy then reads as a real acquire that always fails, which is a far more
# confusing failure than a missing capture.
eval "$(declare -f keeper_with_lock | sed '1s/^keeper_with_lock/keeper_lock_real/')"
keeper_with_lock() {
  if [ "$1" = "$C16" ]; then
    KEEPER_LOCK_UNAVAILABLE=1
    return 1
  fi
  keeper_lock_real "$@"
}
RC15=0; ERR15="$(_km_inbox_escalate "$C16" '^- ' '- [ ] x' 2>&1 >/dev/null)" || RC15=$?
[ "$RC15" -eq 2 ] || fail "parked escalation returned $RC15, want 2"
[ ! -s "$C16/CEO/inbox.md" ] || fail "parked escalation appended without the lock"
grep -qF "inbox lock unavailable" <<<"$ERR15" || fail "deferral was silent; got: $ERR15"
[ "$(grep -cFx -- '- [ ] x' "$PENDING16")" -eq 1 ] || fail "task not queued for replay: $(cat "$PENDING16" 2>&1)"
# a second escalation of the same task text does not queue a second copy. GUARD_N is reset
# with PASS_N so this reaches the park a second time: the stubbed guard is call-counted, and
# letting it run out here would make the call a refusal instead of a duplicate park.
GUARD_N=0; PASS_N=1
RC15=0; _km_inbox_escalate "$C16" '^- ' '- [ ] x' 2>/dev/null || RC15=$?
[ "$RC15" -eq 2 ] || fail "duplicate park returned $RC15, want 2"
[ "$(grep -cFx -- '- [ ] x' "$PENDING16")" -eq 1 ] || fail "queue holds a duplicate task"
# The lock comes back, and the queued task is delivered exactly once and leaves the queue.
# Two stubs stop here. The guard is redefined to a stand-in that always accepts this vault's
# CEO/inbox.md, because the call-counted stub above has run out and would answer the replay's
# pre-lock check with a refusal; the lock is re-pointed at the captured original, because the
# acquire-failure stub never runs the callback, so nothing would ever append.
# The queue is re-seeded, because the section above left the task both queued and in the inbox,
# where the replay's pre-lock grep would treat it as already delivered and never exercise the append.
_km_destination_resolves_under_vault() { [ -d "$1/CEO" ]; }
keeper_with_lock() { keeper_lock_real "$@"; }
: > "$C16/CEO/inbox.md"
printf -- '- [ ] x\n' >"$PENDING16"
RC15=0; _km_inbox_pending_replay "$C16" "$PENDING16" || RC15=$?
[ "$RC15" -eq 0 ] || fail "replay returned $RC15, want 0"
[ "$(grep -cFx -- '- [ ] x' "$C16/CEO/inbox.md")" -eq 1 ] \
  || fail "replay did not deliver the queued task exactly once; inbox: $(cat "$C16/CEO/inbox.md")"
[ ! -e "$PENDING16" ] || fail "queue still holds a delivered task: $(cat "$PENDING16" 2>&1)"

# A task whose text is already in the inbox counts as delivered and is dropped, not appended
# twice: the user may have typed it while the lock was unavailable.
printf -- '- [ ] z\n- [ ] already there\n' >"$PENDING16"
printf -- '- [ ] already there\n' >>"$C16/CEO/inbox.md"
RC15=0; _km_inbox_pending_replay "$C16" "$PENDING16" 2>/dev/null || RC15=$?
[ "$RC15" -eq 0 ] || fail "replay with a pre-present task returned $RC15, want 0"
[ "$(grep -cFx -- '- [ ] already there' "$C16/CEO/inbox.md")" -eq 1 ] \
  || fail "a pre-present task was appended again; inbox: $(cat "$C16/CEO/inbox.md")"
[ ! -e "$PENDING16" ] || fail "queue still holds a delivered task: $(cat "$PENDING16" 2>&1)"

# The append failing under the lock keeps the task queued and reports the rewrite as failed, so
# a tick is never told a task was persisted when it was not.
# 15c. Replay bookkeeping: a queue that is read successfully but not delivered stays queued.
# The locked callback is the one thing that has to fail here, so it is stubbed by name. The
# original is captured under a distinct name first — `declare -f` only produces a renamed copy
# while the original is still in place — so the block below can stop stubbing the append.
eval "$(declare -f _km_append_task_under_lock | sed '1s/^_km_append_task_under_lock/_km_append_task_real/')"
_km_append_task_under_lock() { return 1; }
rm -f "$PENDING16"
printf -- '- [ ] y\n' >"$PENDING16"
: > "$C16/CEO/inbox.md"
RC15=0; _km_inbox_pending_replay "$C16" "$PENDING16" 2>/dev/null || RC15=$?
[ "$RC15" -eq 1 ] || fail "undelivered replay returned $RC15, want 1"
[ "$(cat "$PENDING16")" = "- [ ] y" ] || fail "the task was dropped from the queue when it could not be delivered: $(cat "$PENDING16" 2>&1)"
# The append stub stops here so the blocks below are not left running against a callback that
# always reports failure; the lock stub is left alone, since the refusal block below replaces it
# with a bare `return 3` and no later block needs a real acquire.
_km_append_task_under_lock() { _km_append_task_real "$@"; }
# A queue that cannot be read at all is a reported failure, not a silently dropped task. The
# empty-queue short-circuit answers a *nonexistent* path with the same success it returns for a
# drained queue, which is right for a first run; a path that exists but cannot be opened is a
# different state and must not be reported as "nothing was parked". A directory stands in for
# the unreadable case: it is non-empty to `-s`, and opening it for reading fails.
mkdir -p "$TMP/not-a-file"
: > "$C16/CEO/inbox.md"
RC15=0; _km_inbox_pending_replay "$C16" "$TMP/not-a-file" 2>/dev/null || RC15=$?
[ "$RC15" -eq 1 ] || fail "unreadable queue returned $RC15, want 1"

# locked callback refused (rc 3): the wrapper must refuse, not park or append.
# GUARD_N starts past the count, so the pre-lock guard passes and the refusal that is
# exercised is the one the locked callback reports.
rm -f "$PENDING16"
: > "$C16/CEO/inbox.md"; GUARD_N=0; PASS_N=1
keeper_with_lock() { return 3; }
RC15=0; _km_inbox_escalate "$C16" '^- ' '- [ ] x' 2>/dev/null || RC15=$?
[ "$RC15" -eq 3 ] || fail "locked-refusal branch returned $RC15, want 3"
[ ! -s "$C16/CEO/inbox.md" ] || fail "locked refusal fell through to an append"
[ ! -e "$PENDING16" ] || fail "a refused destination was parked for replay"
. "${ROOT_DIR}/scripts/lib/note-hash.sh"
. "${ROOT_DIR}/scripts/lib/keeper-monitor.sh"

# 16. A failed inbox append is not a refusal: the tick fails but still saves state
# (#237 withholds state only for refused destinations)
V15="$TMP/vault15"; mkdir -p "$V15/CEO"; : > "$V15/CEO/inbox.md"; chmod 444 "$V15/CEO/inbox.md"
if [ ! -w "$V15/CEO/inbox.md" ]; then
  mkdir -p "$V15/.vaultkeeper-quarantine" "$V15/CEO/alerts"
  echo c > "$V15/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
  ERR16="$(keeper_monitor_tick "$V15" "" "test-host" 2>&1 >/dev/null)" && fail "unwritable inbox tick reported success"
  grep -qF "Permission denied" <<<"$ERR16" || fail "append failure cause not surfaced; got: $ERR16"
  ! grep -qF "alert destinations refused" <<<"$ERR16" || fail "append failure reported as a refusal; got: $ERR16"
  [ -f "$(keeper_cache_dir "$V15")/monitor.state" ] || fail "state not saved after an append failure"
  chmod 644 "$V15/CEO/inbox.md"
fi

# A final record without a line terminator still has to reach the inbox.
(
  vault="$TMP/unterminated"; mkdir -p "$vault/CEO/alerts"
  : > "$vault/CEO/inbox.md"
  canonical="$(cd "$vault" && pwd -P)"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  mkdir -p "$(dirname "$file")"
  printf '%s' '- [ ] unterminated' > "$file"
  keeper_monitor_tick "$vault" "" "test-host" || fail "unterminated queue tick failed"
  grep -qxF -- '- [ ] unterminated' "$vault/CEO/inbox.md" || fail "unterminated task was dropped"
  [ ! -e "$file" ] || fail "delivered unterminated task stayed queued"
)

# A malformed queue may be diagnosed even when there is no new transition.
(
  vault="$TMP/invalid-queue"; mkdir -p "$vault/CEO/alerts"
  canonical="$(cd "$vault" && pwd -P)"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  mkdir -p "$file"
  err="$(keeper_monitor_tick "$vault" "" "test-host" 2>&1)" && fail "directory queue reported success"
  grep -qF 'pending-escalation queue is not a readable file' <<<"$err" || fail "directory queue failed silently"
  [ -d "$file" ] || fail "directory queue was removed"
)

# A parking error with no prior queue must leave a firing transition eligible for retry.
(
  vault="$TMP/failed-parking"; mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  : > "$vault/CEO/inbox.md"
  keeper_monitor_tick "$vault" "" "test-host"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  canonical="$(cd "$vault" && pwd -P)"
  HELD="$(keeper_lock_acquire "$canonical")" || fail "could not hold the keeper lock"
  (
    _km_inbox_pending_add() { return 1; }
    rc=0
    KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$vault" "" "test-host" 2>/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "failed parking reported success"
  )
  keeper_lock_release "$HELD"
  grep -qx 'quarantine_status=clear' "$(keeper_cache_dir "$vault")/monitor.state" || fail "failed parking acknowledged its transition"
  keeper_monitor_tick "$vault" "" "test-host" || fail "parking retry failed"
  grep -qF 'Resolve 1 quarantined' "$vault/CEO/inbox.md" || fail "failed parking lost the task on retry"
)

# A safely queued escalation cannot mask a separate alert publication failure.
(
  vault="$TMP/mixed-status"; mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  : > "$vault/CEO/inbox.md"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  ln -s "$TMP/mixed-alert-target" "$vault/CEO/alerts/vaultkeeper-quarantine.md"
  canonical="$(cd "$vault" && pwd -P)"
  HELD="$(keeper_lock_acquire "$canonical")" || fail "could not hold the keeper lock"
  rc=0
  err="$(KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$vault" "" "test-host" 2>&1)" || rc=$?
  keeper_lock_release "$HELD"
  [ "$rc" -ne 0 ] || fail "durable deferral masked an alert publication failure"
  grep -qF 'target is a symlink' <<<"$err" || fail "mixed fixture never failed alert publication"
  grep -qF 'deferring escalation' <<<"$err" || fail "mixed fixture never deferred the escalation"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  grep -qF 'Resolve 1 quarantined' "$file" || fail "mixed fixture lost its parked task"
)

# A failed enqueue publish leaves the prior queue readable for retry.
(
  vault="$TMP/queue-publish"; mkdir -p "$vault/CEO/alerts"
  : > "$vault/CEO/inbox.md"
  canonical="$(cd "$vault" && pwd -P)"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  _km_inbox_pending_add "$canonical" '- [ ] already parked'
  (
    mv() {
      [ "${!#}" != "$file" ] || return 1
      command mv "$@"
    }
    _km_inbox_pending_add "$canonical" '- [ ] failed publish' 2>/dev/null \
      && fail "failed queue publish reported success"
    :
  )
  [ "$(cat "$file")" = '- [ ] already parked' ] || fail "failed publish replaced the existing queue"
  [ -z "$(find "$(dirname "$file")" -name 'pending-escalations.txt.??????' -print)" ] \
    || fail "failed queue publish leaked its staged file"
  keeper_monitor_tick "$vault" "" "test-host" || fail "queue could not replay after failed publish"
  grep -qxF -- '- [ ] already parked' "$vault/CEO/inbox.md" || fail "failed publish lost the already parked task"
)

# Pause deletion after replay has delivered an initial task. A concurrent enqueue must
# wait for the same queue lock before publishing its independent task.
(
  vault="$TMP/queue-race"; mkdir -p "$vault/CEO/alerts"
  : > "$vault/CEO/inbox.md"
  canonical="$(cd "$vault" && pwd -P)"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  _km_inbox_pending_add "$canonical" '- [ ] first task'
  (
    rm() {
      if [ "${!#}" = "$file" ]; then
        : > "$vault/replaying"
        while [ ! -e "$vault/continue" ]; do command sleep 0.01; done
      fi
      command rm "$@"
    }
    _km_inbox_pending_replay "$canonical" "$file"
  ) &
  replay_pid=$!
  for _i in $(seq 1 500); do [ -e "$vault/replaying" ] && break; sleep 0.01; done
  if [ ! -e "$vault/replaying" ]; then
    : > "$vault/continue"
    wait "$replay_pid" || :
    fail "replay did not reach cleanup"
  fi
  (
    sleep() { : > "$vault/waiting"; command sleep "$@"; }
    _km_inbox_pending_add "$canonical" '- [ ] concurrent task'
    : > "$vault/enqueued"
  ) &
  enqueue_pid=$!
  for _i in $(seq 1 500); do
    if [ -e "$vault/waiting" ] || [ -e "$vault/enqueued" ]; then break; fi
    sleep 0.01
  done
  : > "$vault/continue"
  wait "$replay_pid" || fail "paused replay failed"
  wait "$enqueue_pid" || fail "concurrent enqueue failed"
  grep -qxF -- '- [ ] concurrent task' "$file" || fail "replay erased the concurrent task"
  [ -e "$vault/waiting" ] || fail "concurrent enqueue never waited for replay"
  keeper_monitor_tick "$vault" "" "test-host" || fail "concurrent task retry failed"
  grep -qxF -- '- [ ] concurrent task' "$vault/CEO/inbox.md" || fail "concurrent task never reached the inbox"
)

# Bash 3.2 can fail while reading the file or feeding its contents to a loop.
if [ "${BASH_VERSINFO[0]}" -eq 3 ]; then
  for limit in 4 5; do (
    vault="$TMP/queue-fd-$limit"; mkdir -p "$vault/CEO/alerts"
    : > "$vault/CEO/inbox.md"
    canonical="$(cd "$vault" && pwd -P)"
    file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
    _km_inbox_pending_add "$canonical" '- [ ] first parked task'
    _km_inbox_pending_add "$canonical" '- [ ] second parked task'
    cp "$file" "$vault/before"
    # Isolate the queue reader from descriptor use in the inbox append callback.
    "$BASH" -c '
      . "$1"
      delivered=()
      _km_append_task_under_lock() { delivered+=("$4"); }
      ulimit -n "$4" || exit 2
      if _km_pending_replay_locked "$2" "$3"; then
        [ "${#delivered[@]}" -eq 2 ] && [ "${delivered[0]}" = "$5" ] \
          && [ "${delivered[1]}" = "$6" ] && [ ! -e "$3" ]
      else
        cmp -s "$3" "$7"
      fi
    ' _ "$ROOT_DIR/scripts/lib/keeper-monitor.sh" "$canonical" "$file" "$limit" \
      '- [ ] first parked task' '- [ ] second parked task' "$vault/before" \
      2>"$vault/err" || fail "descriptor limit $limit acknowledged undelivered tasks"
    if [ "$limit" -eq 5 ]; then
      [ ! -s "$vault/err" ] || fail "replay reported a descriptor error after reading the queue"
    fi
  ); done
fi

# Contention on either replay lock is a retryable deferral of the already durable queue.
for lock_kind in vault queue; do (
  vault="$TMP/replay-lock-$lock_kind"; mkdir -p "$vault/CEO/alerts"
  : > "$vault/CEO/inbox.md"
  canonical="$(cd "$vault" && pwd -P)"
  file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  _km_inbox_pending_add "$canonical" '- [ ] parked while lock is busy'
  lock_key="$canonical"
  [ "$lock_kind" != queue ] || lock_key="$file"
  HELD="$(keeper_lock_acquire "$lock_key")" || fail "could not hold the $lock_kind lock"
  rc=0
  KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$vault" "" "test-host" 2>/dev/null || rc=$?
  keeper_lock_release "$HELD"
  [ "$rc" -eq 0 ] || fail "busy $lock_kind lock failed a tick with durable deferral"
  grep -qxF -- '- [ ] parked while lock is busy' "$file" || fail "busy $lock_kind lock discarded the queue"
  [ ! -s "$vault/CEO/inbox.md" ] || fail "busy $lock_kind lock allowed delivery"
  keeper_monitor_tick "$vault" "" "test-host" || fail "replay failed after releasing the $lock_kind lock"
  grep -qxF -- '- [ ] parked while lock is busy' "$vault/CEO/inbox.md" || fail "task lost while $lock_kind lock was busy"
); done

# 17. A dangling CEO/inbox.md symlink is a refusal, not an absent inbox (#251). The old
# `-f "$vault/CEO/inbox.md"` gate read a broken link as "no inbox" and skipped the
# escalation with nothing logged, while the state write still recorded the transition —
# so the clear->firing edge was consumed and the next tick, seeing no transition, never
# escalated. The task was silently lost. A refusal must instead withhold state, exactly
# as a live symlink does (#237), so the transition stays refirable.
V17="$TMP/vault17"; mkdir -p "$V17/.vaultkeeper-quarantine" "$V17/CEO/alerts"
OUT17="$TMP/outside17"
ln -s "$OUT17" "$V17/CEO/inbox.md"
echo c > "$V17/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
ERR17="$(keeper_monitor_tick "$V17" "" "test-host" 2>&1 >/dev/null)" \
  && fail "dangling inbox symlink reported success"
[ ! -e "$OUT17" ] || fail "dangling inbox symlink created its target"
grep -qF "is a symlink or does not resolve to itself" <<<"$ERR17" \
  || fail "dangling inbox symlink was silent; got: $ERR17"
[ ! -f "$(keeper_cache_dir "$V17")/monitor.state" ] \
  || fail "state saved after a refused inbox; the transition would be eaten"
[ -f "$V17/CEO/alerts/vaultkeeper-quarantine.md" ] \
  || fail "refused inbox suppressed the quarantine alert itself"

# 17b. Once the link is repaired the withheld transition must still escalate, which is the
# point of withholding state: the incident is published late rather than never.
rm -f "$V17/CEO/inbox.md"; touch "$V17/CEO/inbox.md"
keeper_monitor_tick "$V17" "" "test-host" || fail "repaired-inbox tick failed"
grep -q "Resolve" "$V17/CEO/inbox.md" || fail "refused transition never refired after repair"

# 18. Fail each mktemp independently so another failed write cannot hide a quiet skip.
for kind in qalert galert state; do (
  vault="$TMP/vault18-$kind"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  keeper_monitor_tick "$vault" "" "test-host"
  candidates=""
  case "$kind" in
    qalert) touch "$vault/.vaultkeeper-quarantine/conflict.md" ;;
    galert) candidates="$CAND_GAPS" ;;
  esac
  state="$(keeper_cache_dir "$vault")/monitor.state"
  cp "$state" "$vault/before.state"
  mktemp() {
    case "$1" in
      */."$kind"-XXXXXX) return 1 ;;
    esac
    command mktemp "$@"
  }
  err="$(keeper_monitor_tick "$vault" "$candidates" "test-host" 2>&1 >/dev/null)" \
    && fail "$kind staging failure reported success"
  [ -z "$(ls -A "$vault/CEO/alerts")" ] || fail "$kind staging failure left an alert or temp"
  case "$kind" in
    qalert)
      grep -qF "cannot stage a temp file" <<<"$err" || fail "quarantine staging failure was silent"
      grep -qx 'quarantine_status=firing' "$state" || fail "quarantine staging failure suppressed state"
      ;;
    galert)
      grep -qF "cannot stage a temp file" <<<"$err" || fail "gaps staging failure was silent"
      grep -qx 'gap_status=firing' "$state" || fail "gaps staging failure suppressed state"
      grep -qx 'quarantine_status=clear' "$state" || fail "gap-only fixture triggered quarantine"
      ;;
    state)
      grep -qF "monitor state not saved" <<<"$err" || fail "state staging failure was silent"
      cmp -s "$state" "$vault/before.state" || fail "state staging failure replaced prior state"
      ;;
  esac
); done

# 19. An inbox that exists but is not a regular file is named and failed, not skipped.
# The old `[ -f ... ]` gate was false for a directory, so the escalation vanished with no
# message and the transition was consumed. The fixture must make CEO/inbox.md itself a
# non-regular file: a directory named CEO/inbox never makes the .md path exist at all,
# which is arm 20's shape.
V19="$TMP/vault19"; mkdir -p "$V19/.vaultkeeper-quarantine" "$V19/CEO/alerts" "$V19/CEO"
echo c > "$V19/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
mkdir "$V19/CEO/inbox.md"
# The quarantine file drives a clear -> firing transition, which is the only thing that
# reaches an escalation site; CEO/alerts must exist because those sites live inside the
# alerts block.
ERR19="$(keeper_monitor_tick "$V19" "" "test-host" 2>&1 >/dev/null)" \
  && fail "non-file inbox reported success"
grep -qF "is not a regular file" <<<"$ERR19" || fail "non-file inbox was silent; got: $ERR19"
! grep -qF "alert destinations refused" <<<"$ERR19" \
  || fail "a non-file inbox reported as a refusal; got: $ERR19"
[ -f "$V19/CEO/alerts/vaultkeeper-quarantine.md" ] \
  || fail "a non-file inbox suppressed the alert that does not depend on it"
# A failure, not a refusal: the state is still written so the incident is not refired as
# fresh every tick, unlike the symlink refusal above.
[ -f "$(keeper_cache_dir "$V19")/monitor.state" ] || fail "state withheld for a non-file inbox"

# 20. The one legitimate skip: an absent inbox escalates nothing and says nothing, so the
# control for arms 17-19 stays quiet. Driven by a quarantine transition, the same shape
# those arms use, so the only difference between them is the inbox.
V20="$TMP/vault20"; mkdir -p "$V20/.vaultkeeper-quarantine" "$V20/CEO/alerts" "$V20/CEO"
echo c > "$V20/.vaultkeeper-quarantine/1700000000-Pending.sync-conflict-20261010-010101-MBP.md"
OUT20="$(keeper_monitor_tick "$V20" "" "test-host" 2>&1)" \
  || fail "absent inbox must not fail the tick"
[ -z "$OUT20" ] || fail "absent inbox produced output: $OUT20"
[ -f "$V20/CEO/alerts/vaultkeeper-quarantine.md" ] \
  || fail "absent inbox suppressed the alert that does not depend on it"
[ -f "$(keeper_cache_dir "$V20")/monitor.state" ] || fail "absent inbox withheld state"

# 21. A failed quarantine append still allows an independent gaps escalation.
(
  vault="$TMP/vault21"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  touch "$vault/CEO/inbox.md"
  keeper_monitor_tick "$vault" "" "test-host"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  lock_calls=0
  keeper_with_lock() {
    lock_calls=$((lock_calls + 1))
    [ "$lock_calls" -ne 1 ] || return 2
    shift
    "$@"
  }
  rc=0
  keeper_monitor_tick "$vault" "$CAND_GAPS" "test-host" || rc=$?
  [ "$rc" -ne 0 ] || fail "quarantine append failure reported success"
  [ "$lock_calls" -eq 2 ] || fail "quarantine append failure skipped the gaps lock"
  grep -qF 'Frontmatter gaps grew' "$vault/CEO/inbox.md" || fail "quarantine append failure suppressed gaps escalation"
  ! grep -qF 'Resolve' "$vault/CEO/inbox.md" || fail "failed quarantine append reached the inbox"
  state="$(keeper_cache_dir "$vault")/monitor.state"
  grep -qx 'quarantine_status=firing' "$state" || fail "failed quarantine append suppressed quarantine state"
  grep -qx 'gap_status=firing' "$state" || fail "failed quarantine append suppressed gaps state"
)

# 22. A producer that writes partial content and then fails cannot replace a complete file.
for kind in quarantine-header quarantine-body gaps-header gaps-body state-early state-late; do (
  vault="$TMP/vault22-$kind"
  alerts="$vault/CEO/alerts"
  mkdir -p "$alerts" "$vault/.vaultkeeper-quarantine"
  keeper_monitor_tick "$vault" "" "test-host"
  state="$(keeper_cache_dir "$vault")/monitor.state"
  candidates=""
  case "$kind" in
    quarantine-*)
      touch "$vault/.vaultkeeper-quarantine/conflict.md"
      target="$alerts/vaultkeeper-quarantine.md"
      ;;
    gaps-*)
      candidates="$CAND_GAPS"
      target="$alerts/vaultkeeper-gaps.md"
      ;;
    state-*) target="$state" ;;
  esac
  [ "$target" = "$state" ] || printf 'previous alert\n' > "$target"
  cp "$target" "$vault/before"
  cat() {
    if [ "$#" -eq 0 ] && [[ "$kind" == *-header ]]; then
      builtin printf 'partial header\n'
      return 1
    fi
    command cat "$@"
  }
  printf() {
    case "$kind:$1" in
      'quarantine-body:Quarantined sync conflict copies'*|'gaps-body:Frontmatter gap count grew'*|'state-early:quarantine_count='*|'state-late:last_tick='*)
        builtin printf 'partial output\n'
        return 1
        ;;
    esac
    builtin printf "$@"
  }
  err="$(keeper_monitor_tick "$vault" "$candidates" "test-host" 2>&1 >/dev/null)" \
    && fail "$kind output failure reported success"
  grep -qF "could not write $target" <<<"$err" || fail "$kind output failure was silent: $err"
  cmp -s "$target" "$vault/before" || fail "$kind output failure replaced prior contents"
  [ -z "$(find "$alerts" "$(dirname "$state")" -name '.*-??????' -print)" ] \
    || fail "$kind output failure leaked staging files"
  case "$kind" in
    quarantine-*) grep -qx 'quarantine_status=firing' "$state" || fail "$kind failure suppressed quarantine state" ;;
    gaps-*) grep -qx 'gap_status=firing' "$state" || fail "$kind failure suppressed gaps state" ;;
  esac
); done

# 23. Cache setup failures must report a failed tick before any alert or state write.
for kind in lookup vault-id mkdir; do (
  export XDG_CACHE_HOME="$TMP/cache23-$kind"
  vault="$TMP/vault23-$kind"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  cache="$(keeper_cache_dir "$vault")"
  case "$kind" in
    lookup)
      keeper_cache_dir() { printf '%s\n' "$cache"; return 1; }
      expected="no cache dir"
      ;;
    vault-id)
      keeper_vault_id() { return 1; }
      expected="no cache dir"
      ;;
    mkdir)
      mkdir -p "$(dirname "$cache")"
      touch "$cache"
      expected="cannot create"
      ;;
  esac
  err="$(keeper_monitor_tick "$vault" "" "test-host" 2>&1 >/dev/null)" \
    && fail "$kind cache failure reported success"
  grep -qF "$expected" <<<"$err" || fail "$kind cache failure was silent: $err"
  [ -z "$(ls -A "$vault/CEO/alerts")" ] || fail "$kind cache failure created an alert"
  if [ "$kind" = mkdir ]; then
    [ -f "$cache" ] || fail "cache setup replaced the blocking file"
  else
    [ ! -e "$XDG_CACHE_HOME" ] || fail "$kind cache failure created a cache directory"
  fi
); done

# A durable deferral preserves the task even when staging its alert fails.
(
  vault="$TMP/staging-and-deferral"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  : > "$vault/CEO/inbox.md"
  keeper_monitor_tick "$vault" "" "test-host"
  state="$(keeper_cache_dir "$vault")/monitor.state"
  cp "$state" "$vault/before.state"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  canonical="$(cd "$vault" && pwd -P)"
  held="$(keeper_lock_acquire "$canonical")" || fail "could not hold vault lock"
  rc=0
  err="$(
    mktemp() {
      [[ "$1" != */.qalert-XXXXXX ]] || return 1
      command mktemp "$@"
    }
    KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$vault" "" "test-host" 2>&1 >/dev/null
  )" || rc=$?
  keeper_lock_release "$held"
  [ "$rc" -ne 0 ] || fail "durable deferral masked alert staging failure"
  grep -qF 'cannot stage a temp file' <<<"$err" || fail "alert staging failure was silent"
  grep -qF 'deferring escalation' <<<"$err" || fail "staging failure prevented durable deferral"
  [ ! -s "$vault/CEO/inbox.md" ] || fail "first tick appended without the vault lock"
  cmp -s "$state" "$vault/before.state" || fail "deferred tick acknowledged the transition"
  queue="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  grep -qF 'Resolve 1 quarantined' "$queue" || fail "failed alert staging lost the queued task"
  rm "$vault/.vaultkeeper-quarantine/conflict.md"
  keeper_monitor_tick "$vault" "" "test-host" || fail "queued task did not replay after staging failure"
  [ "$(grep -cF 'Resolve 1 quarantined' "$vault/CEO/inbox.md")" -eq 1 ] || fail "queued task was lost or duplicated"
  [ ! -e "$queue" ] || fail "delivered task stayed queued"
)

# A queued task keeps the same non-file destination guard as a fresh escalation.
(
  vault="$TMP/queued-non-file"
  mkdir -p "$vault/CEO/alerts" "$vault/CEO/inbox.md"
  canonical="$(cd "$vault" && pwd -P)"
  queue="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  _km_inbox_pending_add "$canonical" '- [ ] pending while inbox is unavailable'
  err="$(keeper_monitor_tick "$vault" "" "test-host" 2>&1 >/dev/null)" && fail "queued replay with non-file inbox reported success"
  grep -qF 'is not a regular file' <<<"$err" || fail "queued replay did not diagnose unsafe inbox"
  grep -qxF -- '- [ ] pending while inbox is unavailable' "$queue" || fail "unsafe inbox consumed a queued task"
  rmdir "$vault/CEO/inbox.md"
  : > "$vault/CEO/inbox.md"
  keeper_monitor_tick "$vault" "" "test-host" || fail "queued replay failed for a restored inbox"
  grep -qxF -- '- [ ] pending while inbox is unavailable' "$vault/CEO/inbox.md" || fail "queued task was lost after inbox repair"
  [ ! -e "$queue" ] || fail "delivered replay stayed queued"
)

# A failed inbox lookup must not be confused with a lookup that found no matching task.
for delivery in replay fresh missing; do (
  vault="$TMP/inbox-read-$delivery"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  canonical="$(cd "$vault" && pwd -P)"
  inbox="$canonical/CEO/inbox.md"
  queue="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  item='- [ ] Resolve 1 quarantined sync conflicts from this fixture'
  if [ "$delivery" != missing ]; then
    printf '%s\n' "$item" > "$inbox"
    cp "$inbox" "$vault/before-inbox"
  fi
  if [ "$delivery" = fresh ]; then
    touch "$vault/.vaultkeeper-quarantine/conflict.md"
  else
    _km_inbox_pending_add "$canonical" "$item"
    cp "$queue" "$vault/before-queue"
  fi
  (
    grep() {
      if [ "${!#}" = "$inbox" ]; then
        : > "$vault/grep-called"
        return 2
      fi
      command grep "$@"
    }
    rc=0
    err="$(keeper_monitor_tick "$vault" "" "test-host" 2>&1 >/dev/null)" || rc=$?
    if [ "$delivery" = missing ]; then
      [ "$rc" -eq 0 ] || fail "missing inbox could not be recreated: $err"
      [ ! -e "$vault/grep-called" ] || fail "missing inbox was passed to grep"
    else
      [ "$rc" -ne 0 ] || fail "$delivery read failure reported success"
      [ -e "$vault/grep-called" ] || fail "$delivery fixture did not reach the inbox read"
      command grep -qF 'could not read inbox' <<<"$err" || fail "$delivery read failure was not diagnosed: $err"
    fi
  )
  case "$delivery" in
    replay)
      cmp -s "$inbox" "$vault/before-inbox" || fail "failed replay changed the inbox"
      cmp -s "$queue" "$vault/before-queue" || fail "failed replay drained or modified the queue"
      keeper_monitor_tick "$vault" "" "test-host" || fail "replay failed after reads resumed"
      cmp -s "$inbox" "$vault/before-inbox" || fail "recovered replay duplicated a delivered task"
      [ ! -e "$queue" ] || fail "recovered replay did not drain the queue"
      ;;
    fresh)
      cmp -s "$inbox" "$vault/before-inbox" || fail "failed fresh escalation changed the inbox"
      [ ! -e "$queue" ] || fail "an inbox read failure was misreported as lock deferral"
      grep -qx 'quarantine_status=firing' "$(keeper_cache_dir "$vault")/monitor.state" \
        || fail "fresh delivery failure changed the existing state handling"
      ;;
    missing)
      [ "$(grep -cFx -- "$item" "$inbox")" -eq 1 ] || fail "recreated inbox lost or duplicated the queued task"
      [ ! -e "$queue" ] || fail "queue was retained after recreating the inbox"
      ;;
  esac
); done

# A failed match lookup while parking against an existing queue is an error.
(
  vault="$TMP/queue-grep-error"
  mkdir -p "$vault/CEO/alerts" "$vault/.vaultkeeper-quarantine"
  : > "$vault/CEO/inbox.md"
  keeper_monitor_tick "$vault" "" "test-host"
  state="$(keeper_cache_dir "$vault")/monitor.state"
  cp "$state" "$vault/before.state"
  touch "$vault/.vaultkeeper-quarantine/conflict.md"
  canonical="$(cd "$vault" && pwd -P)"
  queue="$(_km_pending_file "$(keeper_cache_dir "$canonical")")"
  _km_inbox_pending_add "$canonical" '- [ ] already parked'
  cp "$queue" "$vault/before-queue"
  held="$(keeper_lock_acquire "$canonical")" || fail "could not hold vault lock"
  rc=0
  err="$(
    grep() {
      if [ "${1:-}" = -qFx ] && [[ "${3:-}" == '- [ ] Resolve 1 quarantined'* ]]; then
        : > "$vault/grep-called"
        return 2
      fi
      command grep "$@"
    }
    KEEPER_LOCK_TIMEOUT_SECONDS=0 keeper_monitor_tick "$vault" "" "test-host" 2>&1 >/dev/null
  )" || rc=$?
  keeper_lock_release "$held"
  [ -e "$vault/grep-called" ] || fail "fixture did not reach queue lookup"
  [ "$rc" -ne 0 ] || fail "failed queue lookup reported a successful deferral"
  grep -qF 'could not check pending escalation queue' <<<"$err" || fail "failed queue lookup was not diagnosed"
  cmp -s "$queue" "$vault/before-queue" || fail "failed queue lookup changed the queue"
  cmp -s "$state" "$vault/before.state" || fail "failed queue lookup acknowledged the transition"
  [ ! -s "$vault/CEO/inbox.md" ] || fail "failed queue lookup wrote without the vault lock"
  keeper_monitor_tick "$vault" "" "test-host" || fail "retry after queue lookup failed"
  [ "$(grep -cFx -- '- [ ] already parked' "$vault/CEO/inbox.md")" -eq 1 ] || fail "retry lost or duplicated the parked task"
  [ "$(grep -cF 'Resolve 1 quarantined' "$vault/CEO/inbox.md")" -eq 1 ] || fail "retry lost or duplicated the new task"
  [ ! -e "$queue" ] || fail "recovered replay did not drain the queue"
)

echo "PASS: vaultkeeper-monitor"
