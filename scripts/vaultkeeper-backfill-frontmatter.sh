#!/usr/bin/env bash
# vaultkeeper-backfill-frontmatter.sh — safely backfill missing frontmatter
# (tags, and date from a filename date) in bounded batches with dry-run mode,
# note body preservation, and mtime preservation. Required keys come from the
# vault config's frontmatter_required (default: tags). Keys the backfill
# cannot infer (everything but tags/date) are reported, never guessed.
#
# Usage:
#   scripts/vaultkeeper-backfill-frontmatter.sh [--vault <dir>] [--limit <N>] [--dry-run|--apply]

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${ROOT}/lib/note-hash.sh"
. "${ROOT}/lib/frontmatter.sh"
. "${ROOT}/lib/vault-scan.sh"
. "${ROOT}/lib/resolve-config.sh"

_resolve_vault() {
  local v="${1:-}"
  if [ -z "$v" ]; then
    v="$(obsidian_config_value vault_path "${CLAUDE_PLUGIN_ROOT:-${ROOT%/scripts}}" || true)"
  fi
  [ -n "$v" ] && [ -d "$v" ] || { printf 'error: vault not found or not specified\n' >&2; exit 1; }
  cd "$v" 2>/dev/null && pwd -P
}

# Sanitize folder token to valid Obsidian tag (lowercase, kebab-case, alphanumeric+dash)
_sanitize_tag() {
  local raw="$1"
  raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr ' _' '--' | tr -cd 'a-z0-9-')"
  # Strip leading and trailing dashes
  raw="${raw#"${raw%%[!-]*}"}"
  raw="${raw%"${raw##*[!-]}"}"
  printf '%s' "$raw"
}

_infer_tags() {
  local vault="$1" f="$2"
  local rel dir
  rel="${f#"$vault"/}"
  dir="$(dirname "$rel")"

  if [ "$dir" = "." ]; then
    printf 'unfiled\n'
    return 0
  fi

  case "$dir" in
    Inbox|Inbox/*)
      printf 'needs-filing\n'
      return 0
      ;;
  esac

  local tags=""
  local IFS='/'
  for part in $dir; do
    [ -n "$part" ] || continue
    local s
    s="$(_sanitize_tag "$part")"
    if [ -n "$s" ]; then
      tags="${tags:+$tags, }$s"
    fi
  done
  [ -n "$tags" ] || tags="unfiled"
  printf '%s\n' "$tags"
}

_patch_frontmatter() {
  local file="$1" lines="$2" tmp="$3"
  local has_fm=0
  if [ -f "$file" ]; then
    local first
    IFS= read -r first < "$file" || first=""
    case "$first" in
      ---*) has_fm=1 ;;
    esac
  fi

  if [ "$has_fm" = "1" ]; then
    # An unclosed frontmatter block is a malformed note, not a tags gap. Both awk
    # rewrites below assume a closing --- exists; run against an unclosed file one of
    # them re-emits the whole body as frontmatter, and the other silently drops the
    # block. The patched-file verification catches the first case, but --dry-run
    # never patches, so it printed [dry-run] for a note --apply would report [failed]
    # (#190): dry-run and apply must agree on which notes are patchable.
    local closing
    closing="$(awk 'NR>1 && $0=="---" { print NR; exit }' "$file")"
    if [ -z "$closing" ]; then
      return 3
    fi
    local keys_have
    keys_have="$(frontmatter_keys "$file" | sort -u)"
    # Drop any line whose key the note already carries — replace nothing the
    # librarian or caller authored.
    local kept="" key line
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      key="${line%%:*}"
      if ! printf '%s\n' "$keys_have" | grep -qxF "$key"; then
        if [ -n "$kept" ]; then
          kept="$kept
$line"
        else
          kept="$line"
        fi
      fi
    done <<< "$lines"
    if [ -z "$kept" ]; then
      # Every requested key is already present: stage a copy so dry-run and
      # apply agree the note needs no change.
      cat "$file" > "$tmp"
      return 0
    fi

    # Insert kept lines before the closing ---
    KEEPER_FM_LINES="$kept" awk '
      NR==1 { print; in_fm=1; next }
      in_fm && $0=="---" && !done {
        n = split(ENVIRON["KEEPER_FM_LINES"], ls, "\n")
        for (i = 1; i <= n; i++) print ls[i]
        done=1
      }
      { print }
    ' "$file" > "$tmp"
  else
    # No frontmatter: prepend frontmatter block preserving entire body
    {
      printf -- '---\n%s\n---\n\n' "$lines"
      cat "$file"
    } > "$tmp"
  fi
}

main() {
  local vault="" limit=50 mode="dry-run"

  while [ $# -gt 0 ]; do
    case "$1" in
      --vault|--limit)
        [ $# -ge 2 ] || { printf 'error: %s requires a value\n' "$1" >&2; exit 1; }
        if [ "$1" = "--vault" ]; then vault="$2"; else limit="$2"; fi
        shift 2
        ;;
      --dry-run) mode="dry-run"; shift ;;
      --apply)   mode="apply";   shift ;;
      *)
        printf 'unknown argument: %s\n' "$1" >&2
        exit 1
        ;;
    esac
  done

  vault="$(_resolve_vault "$vault")"
  local required
  required="$(obsidian_config_value frontmatter_required "${CLAUDE_PLUGIN_ROOT:-${ROOT%/scripts}}" 2>/dev/null || true)"
  [ -n "$required" ] || required="tags"

  case "$limit" in
    ''|*[!0-9]*|0)
      printf 'error: --limit must be a positive integer, got "%s"\n' "$limit" >&2
      exit 1
      ;;
  esac

  printf 'vaultkeeper-backfill: scanning for notes missing frontmatter keys [%s] (mode=%s, limit=%s)\n' \
    "$required" "$mode" "$limit"

  local gaps_found=0 updated=0 failed=0
  local f rel missing missing_key fillable unfillable tags fdate lines summary reason prc tmp="" stage_dir="$vault"
  [ "$mode" = "dry-run" ] && stage_dir="${TMPDIR:-/tmp}"
  trap 'rm -f "${tmp:-}"; exit 130' INT
  trap 'rm -f "${tmp:-}"; exit 143' TERM

  while IFS= read -r f; do
    missing="$(frontmatter_missing "$f" "$required")"
    if [ -n "$missing" ]; then
      gaps_found=$(( gaps_found + 1 ))
      # Split the gap into keys this script can fill (tags/date, with date only
      # from a filename date — file timestamps are reset by sync tools and
      # clones) and keys it cannot (reported, never guessed).
      fillable=""
      unfillable=""
      for missing_key in $missing; do
        case "$missing_key" in
          tags) fillable="$fillable tags" ;;
          date)
            # Same rule as the keeper: an exact or slug-prefixed filename date.
            case "$(basename "$f" .md)" in
              [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-*)
                fillable="$fillable date" ;;
              *) unfillable="$unfillable date" ;;
            esac
            ;;
          *) unfillable="$unfillable $missing_key" ;;
        esac
      done
      if [ -z "$fillable" ]; then
        printf '  [skip] %s (no fillable gap; unfilled keys:%s)\n' "${f#"$vault"/}" "$unfillable"
        continue
      fi
      if [ "$updated" -lt "$limit" ]; then
        rel="${f#"$vault"/}"
        lines=""
        case "$fillable" in *tags*)
          tags="$(_infer_tags "$vault" "$f")"
          lines="tags: [$tags]"
          ;;
        esac
        case "$fillable" in *date*)
          fdate="$(basename "$f" .md)"
          fdate="${fdate:0:10}"
          if [ -n "$lines" ]; then
            lines="$lines
date: $fdate"
          else
            lines="date: $fdate"
          fi
          ;;
        esac

        # Both modes stage and verify the same patch, so dry-run reports [failed] for
        # exactly the notes --apply would refuse (#190). Only --apply swaps, and only
        # the swap needs the temp on the vault's filesystem.
        tmp="$(mktemp "$stage_dir/.backfill-XXXXXX")" || {
          printf 'error: cannot create temp file for %s\n' "$rel" >&2
          failed=$(( failed + 1 ))
          continue
        }
        reason="frontmatter could not be patched"
        if _patch_frontmatter "$f" "$lines" "$tmp"; then prc=0; else prc=$?; fi
        [ "$prc" -eq 3 ] && reason="unclosed frontmatter"
        if [ "$prc" -ne 0 ] \
          || [ -n "$(frontmatter_missing "$tmp" "$fillable")" ] \
          || { [ "$mode" = "apply" ] && {
                 ! touch -r "$f" "$tmp" \
                 || ! keeper_swap_or_clean "$tmp" "$f"; }; }; then
          rm -f "$tmp"
          printf '  [failed] %s (%s; note left unchanged)\n' "$rel" "$reason" >&2
          failed=$(( failed + 1 ))
          continue
        fi
        summary="$(printf '%s\n' "$lines" | awk 'NR>1 { printf "; " } { printf "%s", $0 }')"
        [ -z "$unfillable" ] || summary="$summary; unfilled keys:$unfillable"
        if [ "$mode" = "dry-run" ]; then
          rm -f "$tmp"
          printf '  [dry-run] %s -> %s\n' "$rel" "$summary"
        else
          printf '  [applied] %s -> %s (mtime preserved)\n' "$rel" "$summary"
        fi
        updated=$(( updated + 1 ))
      fi
    fi
  done < <(_scan_find_md "$vault")

  printf 'Summary: %s note(s) identified for update; %s total gap note(s) in vault.\n' \
    "$updated" "$gaps_found"
  if [ "$failed" -gt 0 ]; then
    printf 'vaultkeeper-backfill: %s note(s) failed and were left unchanged\n' "$failed" >&2
    return 1
  fi
}

main "$@"
