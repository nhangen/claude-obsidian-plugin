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

# An empty pattern selects exact task matching for replay.
_km_append_task_under_lock() {
  local canonical="$1" inbox="$2" pattern="$3" item="$4" gate_rc=0 match_rc=0
  _km_destination_resolves_under_vault "$canonical" "$inbox" || return 3
  _km_inbox_gate "$inbox" || gate_rc=$?
  # A queued task can recreate an absent inbox, but an existing non-file is unsafe to open.
  [ "$gate_rc" -lt 2 ] || return "$gate_rc"
  if [ "$gate_rc" -eq 0 ]; then
    if [ -n "$pattern" ]; then
      grep -qE -- "$pattern" "$inbox" 2>/dev/null || match_rc=$?
    else
      grep -qFx -- "$item" "$inbox" 2>/dev/null || match_rc=$?
    fi
    case "$match_rc" in
      0) return 0 ;;
      1) ;;
      *)
        printf 'vaultkeeper: monitor could not read inbox %s\n' "$inbox" >&2
        return 2
        ;;
    esac
  fi
  printf '\n%s\n' "$item" >> "$inbox" || return 2
}

# Returns 1 for an append failure, 2 for a durable deferral, 3 for a refused
# destination, and 4 when the inbox lock is unavailable and parking fails.
_km_inbox_escalate() {
  local canonical="$1" pattern="$2" item="$3" inbox="$1/CEO/inbox.md" rc=0 gate_rc=0
  local KEEPER_LOCK_UNAVAILABLE=0
  _km_inbox_gate "$inbox" || gate_rc=$?
  case "$gate_rc" in
    1) return 0 ;;
    2) return 1 ;;
    3) return 3 ;;
  esac
  if ! _km_destination_resolves_under_vault "$canonical" "$inbox"; then
    _km_inbox_refuse "$inbox"
    return 3
  fi
  keeper_with_lock "$canonical" _km_append_task_under_lock \
    "$canonical" "$inbox" "$pattern" "$item" || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) _km_inbox_refuse "$inbox"; return 3 ;;
  esac
  [ "$KEEPER_LOCK_UNAVAILABLE" = 1 ] || return 1
  if ! _km_inbox_pending_add "$canonical" "$item"; then
    printf 'vaultkeeper: inbox lock unavailable; could not park escalation to %s\n' "$inbox" >&2
    return 4
  fi
  printf 'vaultkeeper: inbox lock unavailable; deferring escalation to %s\n' "$inbox" >&2
  return 2
}

# Hash the canonical vault on both paths so alternate spellings share a queue.
_km_pending_file() { printf '%s/pending-escalations.txt' "$1"; }

_km_pending_file_readable() {
  local file="$1"
  if [ -L "$file" ] || { [ -e "$file" ] && { [ ! -f "$file" ] || [ ! -r "$file" ]; }; }; then
    printf 'vaultkeeper: pending-escalation queue is not a readable file: %s\n' "$file" >&2
    return 1
  fi
}

_km_inbox_pending_add() {
  local canonical="$1" item="$2" dir file
  dir="$(keeper_cache_dir "$canonical")" && [ -n "${dir##*/}" ] || return 1
  file="$(_km_pending_file "$dir")" || return 1
  mkdir -p "$dir" || return 1
  keeper_with_lock "$file" _km_pending_add_locked "$file" "$item"
}

_km_pending_add_locked() {
  local file="$1" item="$2" contents="" tmp match_rc=0
  _km_pending_file_readable "$file" || return 1
  if [ -f "$file" ]; then
    contents="$(cat "$file" && printf '.')" || return 1
    [[ "$contents" == *. ]] || return 1
    contents="${contents%.}"
    contents="${contents%$'\n'}"
    grep -qFx -- "$item" "$file" 2>/dev/null || match_rc=$?
    case "$match_rc" in
      0) return 0 ;;
      1) ;;
      *)
        printf 'vaultkeeper: monitor could not check pending escalation queue %s\n' "$file" >&2
        return 1
        ;;
    esac
  fi
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  if ! printf '%s%s\n' "${contents:+$contents$'\n'}" "$item" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  keeper_swap_or_clean "$tmp" "$file"
}

# Acquire the vault lock before the queue lock. Enqueue only takes the queue lock
# after the attempt to acquire the vault lock has returned.
_km_inbox_pending_replay() {
  local canonical="$1" file="$2" rc=0
  local KEEPER_LOCK_UNAVAILABLE=0
  _km_pending_file_readable "$file" || return 1
  [ -f "$file" ] || return 0
  keeper_with_lock "$canonical" _km_pending_replay_under_vault_lock "$canonical" "$file" || rc=$?
  if [ "$KEEPER_LOCK_UNAVAILABLE" = 1 ]; then
    return 2
  fi
  [ "$rc" -ne 3 ] || _km_inbox_refuse "$canonical/CEO/inbox.md"
  return "$rc"
}

_km_pending_replay_under_vault_lock() {
  local file="$2" rc=0 KEEPER_LOCK_UNAVAILABLE=0
  keeper_with_lock "$file" _km_pending_replay_locked "$@" || rc=$?
  if [ "$KEEPER_LOCK_UNAVAILABLE" = 1 ]; then
    return 2
  fi
  return "$rc"
}

_km_pending_replay_locked() {
  local canonical="$1" file="$2" contents item rc
  _km_pending_file_readable "$file" || return 1
  [ -f "$file" ] || return 0
  # Bash 3.2 may report success for an empty substitution after failing to open a pipe.
  contents="$(cat "$file" && printf '.')" || return 1
  [[ "$contents" == *. ]] || return 1
  contents="${contents%.}"
  # Retain the entire queue on error. A retry recognizes prior deliveries by
  # exact text while holding the vault lock.
  while [ -n "$contents" ]; do
    item="${contents%%$'\n'*}"
    if [ "$item" = "$contents" ]; then
      contents=""
    else
      contents="${contents#*$'\n'}"
    fi
    [ -n "$item" ] || continue
    if _km_append_task_under_lock "$canonical" "$canonical/CEO/inbox.md" "" "$item"; then
      continue
    else
      rc=$?
    fi
    [ "$rc" -ne 3 ] || return 3
    return 1
  done
  rm -f "$file"
}

_km_discard_incomplete() {
  local tmp="$1" target="$2"
  printf 'vaultkeeper: monitor could not write %s\n' "$target" >&2
  rm -f "$tmp" || :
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
  local cache_dir state_file now now_iso rc=0 pending_file canonical="" refused_writes=0 pending=0 park_failed=0 erc
  # A failed vault hash leaves keeper_cache_dir returning the shared parent with a trailing slash.
  if ! cache_dir="$(keeper_cache_dir "$vault")" || [ -z "${cache_dir##*/}" ]; then
    printf 'vaultkeeper: monitor skipped: no cache dir\n' >&2
    return 1
  fi
  if ! mkdir -p "$cache_dir"; then
    printf 'vaultkeeper: monitor skipped: cannot create %s\n' "$cache_dir" >&2
    return 1
  fi
  canonical="$(cd "$vault" 2>/dev/null && pwd -P)" || canonical=""
  state_file="$cache_dir/monitor.state"
  # Preserve the existing monitor.state key while replay and enqueue share the canonical key.
  if [ -n "$canonical" ]; then
    local pending_dir
    if ! pending_dir="$(keeper_cache_dir "$canonical")" || [ -z "${pending_dir##*/}" ]; then
      printf 'vaultkeeper: could not locate pending escalation queue\n' >&2
      return 1
    fi
    pending_file="$(_km_pending_file "$pending_dir")" || return 1
  else
    pending_file=""
  fi
  now="$(now_epoch)"
  now_iso="$(_km_iso8601)"

  # Replay before checking metrics so a cleared trigger still delivers its queued task.
  if [ -n "$pending_file" ]; then
    _km_inbox_pending_replay "$canonical" "$pending_file" || {
      erc=$?
      case "$erc" in
        2) pending=1 ;;
        3) rc=1; refused_writes=1 ;;
        *)
          printf 'vaultkeeper: pending escalation queue not drained: %s\n' "$pending_file" >&2
          rc=1
          pending=1
          ;;
      esac
    }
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
      local q_tmp f filename
      if ! q_tmp="$(mktemp "$vault/CEO/alerts/.qalert-XXXXXX" 2>/dev/null)"; then
        printf 'vaultkeeper: monitor alert failed: cannot stage a temp file in %s\n' "$vault/CEO/alerts" >&2
        rc=1
      elif (
        cat <<EOF || exit 1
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
          printf 'Quarantined sync conflict copies awaiting resolution (%s):\n' "$cur_q_count" || exit 1
          while IFS= read -r f; do
            [ -n "$f" ] || continue
            filename="$(LC_ALL=C tr -d '`[:cntrl:]' <<<"${f##*/}")" || exit 1
            printf '  - `%s`\n' "$filename" || exit 1
          done <<<"$q_files"
          printf '\nRun `scripts/vaultkeeper-resolve-quarantine.sh` to review, diff, or discard.\n' || exit 1
        else
          printf 'Quarantine is clear (no conflicting note copies).\n' || exit 1
        fi
      ) > "$q_tmp"; then
        keeper_swap_or_clean "$q_tmp" "$q_alert_file" || rc=1
      else
        _km_discard_incomplete "$q_tmp" "$q_alert_file"
        rc=1
      fi

      # Escalate to inbox.md strictly on clear -> firing transition
      if [ "$q_transition" -eq 1 ] && [ "$new_q_status" = "firing" ]; then
        _km_inbox_escalate "$canonical" '^- \[ \] Resolve [0-9]+ quarantined sync conflict' \
          "- [ ] Resolve ${cur_q_count} quarantined sync conflict(s) in .vaultkeeper-quarantine/ (run scripts/vaultkeeper-resolve-quarantine.sh)" \
          || {
            erc=$?
            case "$erc" in
              2) pending=1 ;;
              3) rc=1; refused_writes=1 ;;
              4) rc=1; park_failed=1 ;;
              *) rc=1 ;;
            esac
          }
      fi
    fi

    # Gaps alert (written if firing or if transitioning)
    if [ "$scope" != "quarantine-only" ] && { [ "$gap_transition" -eq 1 ] || [ "$new_gap_status" = "firing" ]; }; then
      local gap_alert_file="$vault/CEO/alerts/vaultkeeper-gaps.md"
      local g_tmp
      if ! g_tmp="$(mktemp "$vault/CEO/alerts/.galert-XXXXXX" 2>/dev/null)"; then
        printf 'vaultkeeper: monitor alert failed: cannot stage a temp file in %s\n' "$vault/CEO/alerts" >&2
        rc=1
      elif (
        cat <<EOF || exit 1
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
          printf 'Frontmatter gap count grew significantly. Run `scripts/vaultkeeper-backfill-frontmatter.sh` to backfill missing tags.\n' || exit 1
        else
          printf 'Frontmatter gaps are stable or trending down.\n' || exit 1
        fi
      ) > "$g_tmp"; then
        keeper_swap_or_clean "$g_tmp" "$gap_alert_file" || rc=1
      else
        _km_discard_incomplete "$g_tmp" "$gap_alert_file"
        rc=1
      fi

      # Escalate to inbox.md strictly on clear -> firing transition
      if [ "$gap_transition" -eq 1 ] && [ "$new_gap_status" = "firing" ]; then
        _km_inbox_escalate "$canonical" '^- \[ \] Frontmatter gaps grew' \
          "- [ ] Frontmatter gaps grew (+${gap_delta}, total ${cur_gap_count}) (run scripts/vaultkeeper-backfill-frontmatter.sh)" \
          || {
            erc=$?
            case "$erc" in
              2) pending=1 ;;
              3) rc=1; refused_writes=1 ;;
              4) rc=1; park_failed=1 ;;
              *) rc=1 ;;
            esac
          }
      fi
    fi
  fi

  # Keep the transition eligible for retry while delivery is outstanding.
  if [ "$refused_writes" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: alert destinations refused\n' >&2
    return "$rc"
  fi
  if [ "$park_failed" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: escalation could not be queued\n' >&2
    return 1
  fi
  if [ "$pending" = 1 ]; then
    printf 'vaultkeeper: monitor state not saved: escalations deferred to the pending queue\n' >&2
    return "$rc"
  fi
  local s_tmp
  if ! s_tmp="$(mktemp "$cache_dir/.state-XXXXXX" 2>/dev/null)"; then
    printf 'vaultkeeper: monitor state not saved: cannot write %s\n' "$cache_dir" >&2
    return 1
  fi
  if (
    printf 'quarantine_status=%s\n' "$new_q_status" || exit 1
    printf 'quarantine_count=%s\n' "$cur_q_count" || exit 1
    printf 'quarantine_since=%s\n' "$prev_q_since" || exit 1
    if [ "$scope" != "quarantine-only" ] || [ "$have_gap_state" -eq 1 ]; then
      printf 'gap_status=%s\n' "$new_gap_status" || exit 1
      printf 'gap_count=%s\n' "$cur_gap_count" || exit 1
      printf 'gap_since=%s\n' "$prev_gap_since" || exit 1
    fi
    printf 'last_tick=%s\n' "$now" || exit 1
  ) > "$s_tmp"; then
    keeper_swap_or_clean "$s_tmp" "$state_file" || rc=1
  else
    _km_discard_incomplete "$s_tmp" "$state_file"
    rc=1
  fi
  return "$rc"
}
