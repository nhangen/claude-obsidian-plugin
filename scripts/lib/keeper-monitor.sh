#!/usr/bin/env bash
# keeper-monitor.sh — stateful transition monitoring and alerting for vaultkeeper.
# Tracks quarantine transitions and flagged note growth across ticks.
# Alerts through CEO/alerts/ and CEO/inbox.md only when CEO/alerts/ exists,
# and strictly on state transitions.
#
# Bash 3.2 and zsh clean. Requires note-hash.sh and keeper-state.sh.

_km_inbox_refuse() {
  printf 'vaultkeeper: monitor refusing inbox escalation; %s is a symlink or does not resolve to itself under the vault\n' "$1" >&2
}

# A destination that does not resolve to a real path under the canonical vault is
# refused rather than followed (#237): >> follows a symlinked CEO/inbox.md leaf and
# an escalation lands in an outside sentinel, while cd+pwd -P resolves every parent
# symlink at once, so both guards check where a write would land at check time;
# alert publication is unlocked, so a swap after the check is a residual window.
# Resolving onto a different directory that is still inside the vault is also
# refused; fail closed is cheap here and keeps every write on the named path.
_km_destination_resolves_under_vault() {
  local canonical="$1" inbox="$2" leaf leaf_parent
  [ ! -L "$inbox" ] || return 1
  leaf_parent="$(dirname "$inbox")"
  leaf="$(cd "$leaf_parent" 2>/dev/null && pwd -P)" || return 1
  [ "$leaf" = "$canonical/CEO" ] || return 1
}

_km_alerts_guarded() {
  local canonical="$1" resolved
  resolved="$(cd "$canonical/CEO/alerts" 2>/dev/null && pwd -P)" || {
    printf 'vaultkeeper: monitor cannot read %s/CEO/alerts\n' "$canonical" >&2
    return 1
  }
  [ "$resolved" = "$canonical/CEO/alerts" ] || return 1
}

# Two ticks can both see the line missing and both append it, so the check is
# repeated under the keeper lock (#190). Returns 2 when the append itself fails, which
# keeper_with_lock passes through, and 3 when the destination fails the guard under
# the lock; its own 1 means the lock was never taken.
_km_append_task_under_lock() {
  local canonical="$1" inbox="$2" pattern="$3" item="$4"
  # Re-guard under the lock: the pre-lock check crosses the acquire-wait window.
  _km_destination_resolves_under_vault "$canonical" "$inbox" || return 3
  grep -qE "$pattern" "$inbox" 2>/dev/null && return 0
  printf '\n%s\n' "$item" >> "$inbox" || return 2
}

# The inbox is only ever appended under the vault lock. When the lock cannot be taken
# the task is parked in a per-vault pending queue (#238) and replayed by a later tick,
# because a cooperating writer that holds the lock may still be holding a staged older
# copy of CEO/inbox.md: publishing that copy over an unlocked append silently drops the
# escalation, and this tick has already recorded the transition that produced it, so no
# later tick would re-derive it.
#
# Returns 3 when the destination is refused, 1 when the append or the park itself fails,
# and 2 when the task is parked for a later tick.
#
# Every exit is an explicit `return`: a trailing `[ ... ] && return N` makes the test the
# function's status, so a passed test would report 0 and a failed one would fall through —
# and here the two codes a caller distinguishes (1 vs 2) are exactly the ones a condition
# could silently re-map.
_km_inbox_escalate() {
  local canonical="$1" pattern="$2" item="$3" inbox="$1/CEO/inbox.md" rc
  if ! _km_destination_resolves_under_vault "$canonical" "$inbox"; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  if grep -qE "$pattern" "$inbox" 2>/dev/null; then
    return 0
  fi
  KEEPER_LOCK_UNAVAILABLE=0
  # Called bare, not behind `!` or in an `if`: both forms report a negated status, so the
  # one code below actually branches on — the callback's own 0/1/2/3 — would be replaced by
  # the inverse. $? immediately after the call is the only unambiguous read.
  keeper_with_lock "$canonical" _km_append_task_under_lock \
    "$canonical" "$inbox" "$pattern" "$item"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    return 0
  fi
  # 3: the leaf or a parent escaped after the pre-lock guard; parking the task would only
  # replay it into the same refused destination on a later tick.
  if [ "$rc" -eq 3 ]; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  # A failed acquire and a failed append both arrive as 1, so the flag is what separates
  # them: only the append failure has its own stderr and belongs to the I/O path.
  if [ "${KEEPER_LOCK_UNAVAILABLE:-0}" != 1 ]; then
    return 1
  fi
  # The lock was never taken: park the task instead of appending without it, so the caller
  # sees a deferral (2) rather than an I/O fault (1).
  printf 'vaultkeeper: inbox lock unavailable; deferring escalation to %s\n' "$inbox" >&2
  if ! _km_inbox_pending_add "$canonical" "$item"; then
    return 1
  fi
  return 2
}

# The queue sits beside monitor.state in the cache dir: a deferred task must outlive the
# tick that produced it, and must not itself be a note Syncthing replicates. Tasks are
# stored verbatim — the replay has no transition to re-derive from — so dedup on replay is
# exact-text against the inbox rather than the transition's pattern.
# Keyed by keeper_cache_dir of the *canonical* vault on both sides — the tick and the
# escalation path are the only two callers, and both hash the resolved path. That is the
# whole point of canonicalising here: the key is a sha of a string, so two spellings of one
# directory (/var/folders/... and /private/var/folders/..., or a doubled slash from
# `mktemp -d`) are two different keys, and a queue split across two cache dirs would park
# tasks nothing ever replays.
_km_pending_file() { printf '%s/pending-escalations.txt' "$1"; }

_km_inbox_pending_add() {
  local vault="$1" item="$2" file
  file="$(_km_pending_file "$(keeper_cache_dir "$vault")")" || return 1
  mkdir -p "$(dirname "$file")" 2>/dev/null || return 1
  if grep -qFx -- "$item" "$file" 2>/dev/null; then
    return 0
  fi
  printf '%s\n' "$item" >>"$file" || return 1
  return 0
}

# Replay parked tasks: append every queued task that is not already in the inbox, under
# the lock, then rewrite the queue with whatever is still undelivered. A task whose text
# is already present counts as delivered — a later writer landed it, or the user typed it
# — so a replay never duplicates.
#
# $1 is the canonical vault, $2 the queue file the caller read: the caller's key, not one
# re-derived here, because the caller already hashed its $vault argument and re-hashing the
# canonical vault can land on a different cache dir (/var/folders vs /private/var/folders).
#
# Returns 3 when the destination is refused (the queue is left intact so the task returns
# with the vault), and 1 when a task could not be delivered or the queue could not be
# rewritten — either way the caller must not report a task it failed to persist.
_km_inbox_pending_replay() {
  # Both arguments are mandatory: a caller that reads the queue from a different key than the
  # one passed here would rewrite the wrong file, so a missing argument is a programming error
  # the guard refuses rather than a condition to recover from. The :- defaults keep the guard
  # reachable under set -u, which is how the monitor is always run.
  local canonical="${1:-}" file="${2:-}" item rc keep="" undelivered=0 read_failed=0
  [ -n "$canonical" ] && [ -n "$file" ] || return 1
  # Distinguish "no tasks" from "cannot look". A nonexistent or empty queue is the drained state
  # and clears the file; a path that exists but is not a regular file — a directory, or a symlink
  # that could not be resolved — cannot be read at all, and reporting that as "nothing was parked"
  # would drop whatever the caller expected to replay without a word.
  if [ -e "$file" ] && [ ! -f "$file" ]; then
    printf 'vaultkeeper: pending-escalation queue is not a readable file: %s\n' "$file" >&2
    return 1
  fi
  [ -s "$file" ] || { rm -f "$file" 2>/dev/null || true; return 0; }
  if ! _km_destination_resolves_under_vault "$canonical" "$canonical/CEO/inbox.md"; then
    _km_inbox_refuse "$canonical/CEO/inbox.md"
    return 3
  fi
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    if grep -qFx -- "$item" "$canonical/CEO/inbox.md" 2>/dev/null; then
      continue
    fi
    KEEPER_LOCK_UNAVAILABLE=0
    # As in _km_inbox_escalate: called bare so $? is the callback's own status — the one that
    # separates "delivered" from "parked again" — and not a negation of it.
    keeper_with_lock "$canonical" _km_append_task_under_lock \
      "$canonical" "$canonical/CEO/inbox.md" '^$' "$item"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      continue
    fi
    if [ "$rc" -eq 3 ]; then
      _km_inbox_refuse "$canonical/CEO/inbox.md"
      return 3
    fi
    # The lock was unavailable again, or the append failed: keep the task queued and report
    # the rewrite as failed, so the caller does not treat a still-parked task as delivered.
    if [ "${KEEPER_LOCK_UNAVAILABLE:-0}" != 1 ]; then
      printf 'vaultkeeper: queued escalation still undelivered: %s\n' "$item" >&2
    fi
    undelivered=1
    keep="${keep}${item}"$'\n'
  done <"$file" || read_failed=1
  # The read failed before a single line arrived: nothing was delivered, nothing was proven
  # undelivered either, so the queue is left exactly as it is and reported as a failure. Clearing
  # it here would destroy the tasks this pass never managed to look at.
  if [ "$read_failed" = 1 ]; then
    return 1
  fi
  # Rewrite the queue with whatever is still undelivered. Every remaining task was kept
  # above, so `keep` is always non-empty here; the branch exists so a future caller cannot
  # silently empty the queue by delivering nothing.
  if [ -n "$keep" ]; then
    printf '%s' "$keep" >"$file" || return 1
  else
    rm -f "$file" 2>/dev/null || true
  fi
  if [ "$undelivered" = 1 ]; then
    return 1
  fi
  return 0
}

_km_read_state_val() {
  local f="$1" k="$2"
  [ -f "$f" ] || return 1
  grep "^${k}=" "$f" 2>/dev/null | head -1 | sed "s/^${k}=//"
}

_km_iso8601() {
  date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date +"%Y-%m-%dT%H:%M:%SZ"
}

# keeper_monitor_tick <vault> <candidates_string> [host] [quarantine-only]
# quarantine-only is for a faulted scan: $cand is truncated, so the gap metrics are
# left exactly as the last healthy tick saved them. Quarantine reads the directory
# and is unaffected.
keeper_monitor_tick() {
  local vault="$1" cand="$2" host="${3:-$(hostname -s)}" scope="${4:-all}"
  local cache_dir state_file now now_iso rc=0 pending_file canonical="" refused_writes=0 pending=0 erc
  cache_dir="$(keeper_cache_dir "$vault")" || {
    printf 'vaultkeeper: monitor skipped: no cache dir\n' >&2; return 0; }
  canonical="$(cd "$vault" 2>/dev/null && pwd -P)" || canonical=""
  mkdir -p "$cache_dir" || {
    printf 'vaultkeeper: monitor skipped: cannot create %s\n' "$cache_dir" >&2; return 0; }
  state_file="$cache_dir/monitor.state"
  # The queue is keyed off the *canonical* vault, not off $vault: monitor.state keeps its
  # long-standing $vault key, but the queue has two writers — this tick and the escalation
  # path, which is only ever handed $canonical — and a queue keyed two different ways is two
  # queues. Spellings of one directory differ enough to hash apart: `cd`+`pwd -P` resolves
  # /var/folders to /private/var/folders, and mktemp -d leaves a doubled slash in TMPDIR
  # (/tmp//x). Keying both sides the same way is the only invariant that survives that.
  if [ -n "$canonical" ]; then
    pending_file="$(_km_pending_file "$(keeper_cache_dir "$canonical")")" || pending_file=""
  else
    # Nothing to escalate to without a resolvable vault, so there is no queue to read.
    pending_file=""
  fi
  now="$(now_epoch)"
  now_iso="$(_km_iso8601)"

  # 0. Deliver escalations an earlier tick could not lock its way to (#238). This runs
  # before any transition is read, so a task parked by the tick that produced it is
  # delivered even when that tick saved no state, and before this tick can record a
  # transition of its own.
  #
  # The transition that produced a parked task is *not* acknowledged here: step 6 withholds
  # the state write whenever anything is still parked, so the next tick still sees the
  # clear -> firing transition and can escalate again if the queue cannot be drained.
  if [ -n "$pending_file" ]; then
    local prc=0
    # Second argument is the queue file the tick will read back below, so the replay rewrites
    # the same path instead of deriving a second key from the canonical vault. Called even
    # when the queue is absent or empty: that is the case where the replay drops the file,
    # and a stale queue would otherwise survive every tick that could have cleaned it.
    _km_inbox_pending_replay "$canonical" "$pending_file" || prc=$?
    # 3 is a refusal: the queued task stays parked and this tick reports it instead of
    # recording a transition whose inbox task was never delivered.
    if [ "$prc" -eq 3 ]; then
      rc=1
      refused_writes=1
    elif [ "$prc" -ne 0 ]; then
      printf 'vaultkeeper: pending escalation queue not rewritten: %s\n' "$pending_file" >&2
      rc=1
      pending=1
    elif [ -s "$pending_file" ]; then
      # The lock was unavailable again: the tasks stay parked and the queue still holds them.
      pending=1
    fi
  fi

  # 1. Count current metrics
  local q_dir="$vault/.vaultkeeper-quarantine"
  local cur_q_count=0 q_files=""
  if [ -d "$q_dir" ]; then
    q_files="$(find "$q_dir" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | sort)"
    if [ -n "$q_files" ]; then
      cur_q_count="$(printf '%s\n' "$q_files" | grep -c . || true)"
    fi
  fi

  local cur_gap_count=0 cur_unfiled_count=0
  if [ -n "$cand" ]; then
    cur_gap_count="$(printf '%s\n' "$cand" | grep -c '^GAP'$'\t' || true)"
    cur_unfiled_count="$(printf '%s\n' "$cand" | grep -c '^UNFILED'$'\t' || true)"
  fi

  # 2. Read previous state
  local prev_q_status prev_q_count prev_q_since
  local prev_gap_status prev_gap_count prev_gap_since
  prev_q_status="$(_km_read_state_val "$state_file" "quarantine_status")" || prev_q_status="clear"
  prev_q_count="$(_km_read_state_val "$state_file" "quarantine_count")" || prev_q_count="0"
  prev_q_since="$(_km_read_state_val "$state_file" "quarantine_since")" || prev_q_since=""
  prev_gap_status="$(_km_read_state_val "$state_file" "gap_status")" || prev_gap_status="clear"
  local have_gap_state=1
  prev_gap_count="$(_km_read_state_val "$state_file" "gap_count")" || { prev_gap_count="$cur_gap_count"; have_gap_state=0; }
  prev_gap_since="$(_km_read_state_val "$state_file" "gap_since")" || prev_gap_since=""

  # 3. Determine new quarantine status & transition
  local new_q_status="clear" q_transition=0
  if [ "$cur_q_count" -gt 0 ]; then
    new_q_status="firing"
    if [ "$prev_q_status" != "firing" ]; then
      q_transition=1
      prev_q_since="$now_iso"
    fi
  else
    if [ "$prev_q_status" = "firing" ]; then
      q_transition=1
    fi
    prev_q_since=""
  fi

  # 4. Determine new gap status & transition (firing if growth >= 5)
  local new_gap_status="clear" gap_transition=0 gap_delta=0
  if [ "$scope" = "quarantine-only" ]; then
    cur_gap_count="$prev_gap_count"
    new_gap_status="$prev_gap_status"
  fi
  gap_delta=$(( cur_gap_count - prev_gap_count ))
  if [ "$scope" = "quarantine-only" ]; then
    :
  elif [ "$gap_delta" -ge 5 ]; then
    new_gap_status="firing"
    if [ "$prev_gap_status" != "firing" ]; then
      gap_transition=1
      prev_gap_since="$now_iso"
    fi
  elif [ "$cur_gap_count" -le "$prev_gap_count" ]; then
    new_gap_status="clear"
    if [ "$prev_gap_status" = "firing" ]; then
      gap_transition=1
    fi
    prev_gap_since=""
  else
    new_gap_status="$prev_gap_status"
  fi

  # 5. Alerting: gated strictly on $vault/CEO/alerts being a real directory under
  # the canonical vault (#237) — a symlinked CEO/alerts publishing outside is
  # refused as a whole rather than followed component by component.
  if [ -d "$vault/CEO/alerts" ]; then
    if [ -z "$canonical" ]; then
      printf 'vaultkeeper: monitor refusing alert writes; %s itself is not resolvable\n' "$vault" >&2
      rc=1
      refused_writes=1
    elif ! _km_alerts_guarded "$canonical"; then
      printf 'vaultkeeper: monitor refusing alert writes; CEO/alerts resolves outside %s\n' "$canonical" >&2
      rc=1
      refused_writes=1
    fi
  fi
  if [ "$refused_writes" = 0 ] && [ -d "$vault/CEO/alerts" ]; then
    # Quarantine alert
    if [ "$q_transition" -eq 1 ] || [ "$new_q_status" = "firing" ]; then
      local q_alert_file="$vault/CEO/alerts/vaultkeeper-quarantine.md"
      local q_tmp
      q_tmp="$(mktemp "$vault/CEO/alerts/.qalert-XXXXXX" 2>/dev/null)" || q_tmp=""
      if [ -n "$q_tmp" ]; then
        {
          cat <<EOF
---
status: ${new_q_status}
since: ${prev_q_since:-$now_iso}
last_check: ${now_iso}
host: ${host}
---

# Vaultkeeper Quarantine

<!-- alert: [[CEO/alerts/vaultkeeper-quarantine]] -->

EOF
          if [ "$cur_q_count" -gt 0 ]; then
            printf 'Quarantined sync conflict copies awaiting resolution (%s):\n' "$cur_q_count"
            while IFS= read -r f; do
              [ -n "$f" ] || continue
              printf '  - `%s`\n' "$(basename "$f" | LC_ALL=C tr -d '`[:cntrl:]')"
            done <<<"$q_files"
            printf '\nRun `scripts/vaultkeeper-resolve-quarantine.sh` to review, diff, or discard.\n'
          else
            printf 'Quarantine is clear (no conflicting note copies).\n'
          fi
        } > "$q_tmp"
        keeper_swap_or_clean "$q_tmp" "$q_alert_file" || rc=1
      fi

      # Escalate to inbox.md strictly on clear -> firing transition
      if [ "$q_transition" -eq 1 ] && [ "$new_q_status" = "firing" ] && [ -f "$vault/CEO/inbox.md" ]; then
        _km_inbox_escalate "$canonical" '^- \[ \] Resolve [0-9]+ quarantined sync conflict' \
          "- [ ] Resolve ${cur_q_count} quarantined sync conflict(s) in .vaultkeeper-quarantine/ (run scripts/vaultkeeper-resolve-quarantine.sh)" \
          || { erc=$?; rc=1; [ "$erc" -eq 3 ] && refused_writes=1; [ "$erc" -eq 2 ] && pending=1; }
      fi
    fi

    # Gaps alert (written if firing or if transitioning)
    if [ "$scope" != "quarantine-only" ] && { [ "$gap_transition" -eq 1 ] || [ "$new_gap_status" = "firing" ]; }; then
      local gap_alert_file="$vault/CEO/alerts/vaultkeeper-gaps.md"
      local g_tmp
      g_tmp="$(mktemp "$vault/CEO/alerts/.galert-XXXXXX" 2>/dev/null)" || g_tmp=""
      if [ -n "$g_tmp" ]; then
        {
          cat <<EOF
---
status: ${new_gap_status}
since: ${prev_gap_since:-$now_iso}
last_check: ${now_iso}
host: ${host}
---

# Vaultkeeper Frontmatter Gaps

<!-- alert: [[CEO/alerts/vaultkeeper-gaps]] -->

Current gaps: ${cur_gap_count} (growth delta: +${gap_delta})
Unfiled notes: ${cur_unfiled_count}

EOF
          if [ "$new_gap_status" = "firing" ]; then
            printf 'Frontmatter gap count grew significantly. Run `scripts/vaultkeeper-backfill-frontmatter.sh` to backfill missing tags.\n'
          else
            printf 'Frontmatter gaps are stable or trending down.\n'
          fi
        } > "$g_tmp"
        keeper_swap_or_clean "$g_tmp" "$gap_alert_file" || rc=1
      fi

      # Escalate to inbox.md strictly on clear -> firing transition
      if [ "$gap_transition" -eq 1 ] && [ "$new_gap_status" = "firing" ] && [ -f "$vault/CEO/inbox.md" ]; then
        _km_inbox_escalate "$canonical" '^- \[ \] Frontmatter gaps grew' \
          "- [ ] Frontmatter gaps grew (+${gap_delta}, total ${cur_gap_count}) (run scripts/vaultkeeper-backfill-frontmatter.sh)" \
          || { erc=$?; rc=1; [ "$erc" -eq 3 ] && refused_writes=1; [ "$erc" -eq 2 ] && pending=1; }
      fi
    fi
  fi

  # 6. Save state in cache. A refused alert destination is not persisted: the
  # transition it belongs to must still be refirable on the next tick, or a
  # repaired symlink would lose the escalation for that incident forever (#237).
  #
  # The status is decided here rather than by a caller's `|| { rc=1; ... }`: a tick that
  # parked an escalation has not failed, it deferred — the alerts were written, the task is
  # queued, and a non-zero status would make a scheduled tick look like a crash. rc stays 1
  # only when something actually failed.
  if [ "$refused_writes" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: alert destinations refused\n' >&2
    return "$rc"
  fi
  # A parked escalation means its transition is not acknowledged: the inbox task the
  # transition earned has not landed, so the next tick must still derive it (#238). The
  # queue holds the task either way, so nothing is lost by re-deriving it.
  if [ "$pending" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: escalations deferred to the pending queue\n' >&2
    return 0
  fi
  local s_tmp
  s_tmp="$(mktemp "$cache_dir/.state-XXXXXX" 2>/dev/null)" || {
    printf 'vaultkeeper: monitor state not saved: cannot write %s\n' "$cache_dir" >&2; return 0; }
  {
    printf 'quarantine_status=%s\n' "$new_q_status"
    printf 'quarantine_count=%s\n' "$cur_q_count"
    printf 'quarantine_since=%s\n' "${prev_q_since}"
    if [ "$scope" != "quarantine-only" ] || [ "$have_gap_state" -eq 1 ]; then
      printf 'gap_status=%s\n' "$new_gap_status"
      printf 'gap_count=%s\n' "$cur_gap_count"
      printf 'gap_since=%s\n' "${prev_gap_since}"
    fi
    printf 'last_tick=%s\n' "$now"
  } > "$s_tmp"
  keeper_swap_or_clean "$s_tmp" "$state_file" || rc=1
  return "$rc"
}
