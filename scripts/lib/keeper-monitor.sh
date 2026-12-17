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
_km_inbox_guarded() {
  local canonical="$1" inbox="$2" leaf leaf_parent
  [ ! -L "$inbox" ] || return 1
  leaf_parent="$(dirname "$inbox")"
  leaf="$(cd "$leaf_parent" 2>/dev/null && pwd -P)" || return 1
  [ "$leaf" = "$canonical/CEO" ] || return 1
}

# Escalation to CEO/inbox.md is conditional on the inbox existing, so that gate has to
# classify the destination instead of just answering yes/no. `-f` alone reads a dangling
# symlink as "absent" and skips the escalation with no message at all, while the state
# write that follows still records the transition (#251) — so the clear->firing edge is
# consumed and the next tick, which sees no transition, never escalates. A task that was
# never published looks identical to one that was.
# Returns 0 to escalate, 2 for a destination that exists but is not a usable file, 3 for
# a symlinked one — the guard's territory, withheld like any other refusal — and 1 for an
# inbox that is genuinely absent, the one legitimate no-escalation.
_km_inbox_gate() {
  local inbox="$1"
  # -L before -f: a dangling symlink fails -f and would otherwise take the absent branch.
  # Whether the link is broken does not matter to the guard — a dead link is refused as
  # loudly as a live one, so the state above the append is withheld and the transition
  # stays refirable rather than being consumed by a tick that published nothing.
  if [ -L "$inbox" ]; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  [ -e "$inbox" ] || return 1
  # Present but not a regular file: a directory, a device, a FIFO. The append would fail
  # with a cause worth reporting, so report it rather than dropping the task.
  [ -f "$inbox" ] || {
    printf 'vaultkeeper: monitor inbox escalation failed; %s is not a regular file\n' "$inbox" >&2
    return 2
  }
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
_km_inbox_escalate_locked() {
  local canonical="$1" inbox="$2" pattern="$3" item="$4"
  # Re-guard under the lock: the pre-lock check crosses the acquire-wait window.
  _km_inbox_guarded "$canonical" "$inbox" || return 3
  grep -qE "$pattern" "$inbox" 2>/dev/null && return 0
  printf '\n%s\n' "$item" >> "$inbox" || return 2
}

# Without the lock the task is still appended: a duplicate line beats a dropped one.
# Returns 3 when the destination is refused and 1 when the append itself fails, so the
# tick withholds state only for a refusal.
_km_inbox_escalate() {
  local canonical="$1" pattern="$2" item="$3" inbox="$1/CEO/inbox.md" rc
  if ! _km_inbox_guarded "$canonical" "$inbox"; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  grep -qE "$pattern" "$inbox" 2>/dev/null && return 0
  if keeper_with_lock "$canonical" _km_inbox_escalate_locked "$canonical" "$inbox" "$pattern" "$item"; then
    return 0
  else
    rc=$?
  fi
  # 3: the leaf or a parent escaped after the pre-lock guard; re-appending through
  # the unlocked fallback would follow exactly the symlink the guard caught.
  if [ "$rc" -eq 3 ]; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  [ "$rc" -eq 2 ] && return 1
  if ! _km_inbox_guarded "$canonical" "$inbox"; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  printf 'vaultkeeper: inbox lock unavailable; appending to %s without it\n' "$inbox" >&2
  printf '\n%s\n' "$item" >> "$inbox"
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
  # rc is the tick's running result and must stay the last name bound here: a `local`
  # statement returns 0, so the alerts block below — which sets rc=1 and then declares its
  # own locals — only survives when nothing rebinds rc after it. erc is the per-branch
  # scratch used by the inbox gate, empty at entry so a stale `erc=$?` from an earlier
  # branch cannot be read as a live result.
  local cache_dir state_file now now_iso rc=0 erc
  # alert_failed records that an alert could not be published (#251). Every site that sets
  # it also sets rc=1, so the tick reports failure; the flag exists because rc alone does
  # not say why, and because the state write below used to return a literal 0 and discard
  # it. Keep rc the last name bound in the head above: a later `local` would rebind it.
  local alert_failed=0
  cache_dir="$(keeper_cache_dir "$vault")" || {
    printf 'vaultkeeper: monitor skipped: no cache dir\n' >&2; return "$rc"; }
  mkdir -p "$cache_dir" || {
    printf 'vaultkeeper: monitor skipped: cannot create %s\n' "$cache_dir" >&2; return "$rc"; }
  state_file="$cache_dir/monitor.state"
  now="$(now_epoch)"
  now_iso="$(_km_iso8601)"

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
  local canonical="" refused_writes=0
  canonical="$(cd "$vault" 2>/dev/null && pwd -P)" || canonical=""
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
      # An alert that cannot be staged is a failed publication, not a quiet skip. The
      # previous `|| q_tmp=""` with no else branch dropped the alert, and because the
      # escalation below is gated on the transition rather than on the file, the state
      # write still consumed it — the incident went unpublished with nothing logged.
      q_tmp="$(mktemp "$vault/CEO/alerts/.qalert-XXXXXX" 2>/dev/null)" || q_tmp=""
      if [ -z "$q_tmp" ]; then
        # rc, not a refusal: the alerts directory itself resolved and passed the guard,
        # so this is a local staging failure and the state must still be written — a
        # transition withheld here would be refired as a fresh incident every tick.
        printf 'vaultkeeper: monitor alert failed: cannot stage a temp file in %s\n' "$vault/CEO/alerts" >&2
        alert_failed=1; rc=1
      else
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

      # Escalate to inbox.md strictly on clear -> firing transition. The destination is
      # classified rather than tested with -f (#251): a dangling symlink is a refusal and
      # withholds state, a non-file is a failure, and only an absent inbox skips quietly.
      if [ "$q_transition" -eq 1 ] && [ "$new_q_status" = "firing" ]; then
        _km_inbox_gate "$vault/CEO/inbox.md" || erc=$?
        case "${erc:-0}" in
          0)
            _km_inbox_escalate "$canonical" '^- \[ \] Resolve [0-9]+ quarantined sync conflict' \
              "- [ ] Resolve ${cur_q_count} quarantined sync conflict(s) in .vaultkeeper-quarantine/ (run scripts/vaultkeeper-resolve-quarantine.sh)" \
              || { erc=$?; rc=1; [ "$erc" -ne 3 ] || refused_writes=1; }
            ;;
          3) rc=1; refused_writes=1 ;;
          2) rc=1 ;;
        esac
      fi
    fi

    # Gaps alert (written if firing or if transitioning)
    if [ "$scope" != "quarantine-only" ] && { [ "$gap_transition" -eq 1 ] || [ "$new_gap_status" = "firing" ]; }; then
      local gap_alert_file="$vault/CEO/alerts/vaultkeeper-gaps.md"
      local g_tmp
      # Same as the quarantine alert above: an unstaged alert is reported (#251).
      g_tmp="$(mktemp "$vault/CEO/alerts/.galert-XXXXXX" 2>/dev/null)" || g_tmp=""
      if [ -z "$g_tmp" ]; then
        printf 'vaultkeeper: monitor alert failed: cannot stage a temp file in %s\n' "$vault/CEO/alerts" >&2
        alert_failed=1; rc=1
      else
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

      # Escalate to inbox.md strictly on clear -> firing transition, with the same
      # destination classification as the quarantine escalation (#251).
      if [ "$gap_transition" -eq 1 ] && [ "$new_gap_status" = "firing" ]; then
        _km_inbox_gate "$vault/CEO/inbox.md" || erc=$?
        case "${erc:-0}" in
          0)
            _km_inbox_escalate "$canonical" '^- \[ \] Frontmatter gaps grew' \
              "- [ ] Frontmatter gaps grew (+${gap_delta}, total ${cur_gap_count}) (run scripts/vaultkeeper-backfill-frontmatter.sh)" \
              || { erc=$?; rc=1; [ "$erc" -ne 3 ] || refused_writes=1; }
            ;;
          3) rc=1; refused_writes=1 ;;
          2) rc=1 ;;
        esac
      fi
    fi
  fi

  # 6. Save state in cache. A refused alert destination is not persisted: the
  # transition it belongs to must still be refirable on the next tick, or a
  # repaired symlink would lose the escalation for that incident forever (#237).
  if [ "$refused_writes" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: alert destinations refused\n' >&2
    return "$rc"
  fi
  local s_tmp
  # An unstaged state write is a reported failure, never a quiet success (#251). The
  # cache being unwritable means an alert that could not be staged has no record
  # anywhere, so reporting the tick clean would call it done while the incident was
  # published nowhere. `rc` is returned rather than a literal 0 so the alerts block's
  # failure above — which sets rc=1 before this branch runs — survives to the caller.
  if ! s_tmp="$(mktemp "$cache_dir/.state-XXXXXX" 2>/dev/null)"; then
    printf 'vaultkeeper: monitor state not saved: cannot write %s\n' "$cache_dir" >&2
    return "$rc"
  fi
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
