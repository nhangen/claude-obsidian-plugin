#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEEPER="$ROOT_DIR/scripts/keeper"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/keeper-cli-XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
export XDG_STATE_HOME="$TMP/state"
# Keep frontmatter_required at its default (tags) regardless of the host config.
export XDG_CONFIG_HOME="$TMP/cfg"

# A real vault has .obsidian at its root; vault_index_apply finds it to write
# vault-root-relative link targets. Without it the fixture exercises a shape
# production never sees.
V="$TMP/vault"; mkdir -p "$V/.obsidian"
printf '%s\n' '---' 'date: 2026-06-29' '---' '' '# Repo — 2026-06-29' > "$TMP/init.md"
printf 'first body line\nsecond line\n' > "$TMP/body.md"

# 1. create-on-absent with --init-file: header + section + body all present
F="$V/Projects/foo/2026-06-29.md"
bash "$KEEPER" append --vault "$V" --target "Projects/foo/2026-06-29.md" \
  --section '## 14:30 — abc1234' --body-file "$TMP/body.md" --init-file "$TMP/init.md" >/dev/null
[ -f "$F" ] || fail "target not created"
grep -q '^# Repo — 2026-06-29' "$F"  || fail "init header missing"
grep -q '^## 14:30 — abc1234' "$F"   || fail "section heading missing"
grep -q '^first body line'      "$F" || fail "body missing"

# 2. append to existing: header NOT duplicated, both sections present
printf 'next commit body\n' > "$TMP/body2.md"
bash "$KEEPER" append --vault "$V" --target "Projects/foo/2026-06-29.md" \
  --section '## 15:00 — def5678' --body-file "$TMP/body2.md" --init-file "$TMP/init.md" >/dev/null
[ "$(grep -c '^# Repo — 2026-06-29' "$F")" = "1" ] || fail "header duplicated on append"
grep -q '^## 15:00 — def5678' "$F" || fail "second section missing on append"

# 3. create-on-absent WITHOUT --init-file: no header, just the section
printf 'b\n' > "$TMP/b.md"
bash "$KEEPER" append --vault "$V" --target "Notes/x.md" --section '## 09:00 — note' --body-file "$TMP/b.md" >/dev/null
[ -f "$V/Notes/x.md" ]                 || fail "no-init target not created"
grep -q '^## 09:00 — note' "$V/Notes/x.md" || fail "no-init section missing"

# 4. --date resolves to Daily/<date>.md
bash "$KEEPER" append --vault "$V" --date 2026-06-29 --section '## 10:00 — daily' --body-file "$TMP/b.md" >/dev/null
[ -f "$V/Daily/2026-06-29.md" ] || fail "--date did not resolve to Daily/<date>.md"

# 5. default section heading when --section omitted
bash "$KEEPER" append --vault "$V" --target "Notes/y.md" --body-file "$TMP/b.md" >/dev/null
grep -qE '^## [0-9]{2}:[0-9]{2} — entry' "$V/Notes/y.md" || fail "default section heading missing"

# 6. body from stdin when --body-file omitted
printf 'stdin body\n' | bash "$KEEPER" append --vault "$V" --target "Notes/s.md" --section '## s — t' >/dev/null
grep -q '^stdin body' "$V/Notes/s.md" || fail "stdin body not appended"

# 6b. a bare --section title is written as a heading, not a paragraph. Plain
#     text is invisible to Obsidian's outline, and — because the --skip-if-hash
#     gate reads headings — a section written flat cannot be found by the sha
#     dedup either, so the same commit captures twice (#100).
printf 'flat body\n' > "$TMP/flat.md"
bash "$KEEPER" append --vault "$V" --target "Notes/flat.md" \
  --section 'Some title 1234abc' --body-file "$TMP/flat.md" >/dev/null
grep -qxF -- '## Some title 1234abc' "$V/Notes/flat.md" \
  || fail "a bare --section title was not promoted to a heading:"$'\n'"$(cat "$V/Notes/flat.md")"
FLAT_BEFORE="$(cat "$V/Notes/flat.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/flat.md" \
  --section 'Some title 1234abc' --body-file "$TMP/flat.md" --skip-if-hash 1234abc >/dev/null 2>&1
[ "$(cat "$V/Notes/flat.md")" = "$FLAT_BEFORE" ] \
  || fail "a section written from a bare title was not seen by the sha gate"

# 6c. a --section that already carries its own hashes keeps the level it chose;
#     keeper must not double-prefix it.
bash "$KEEPER" append --vault "$V" --target "Notes/level.md" \
  --section '#### deep section' --body-file "$TMP/b.md" >/dev/null
grep -qxF -- '#### deep section' "$V/Notes/level.md" \
  || fail "an explicit heading level was rewritten:"$'\n'"$(cat "$V/Notes/level.md")"

# 6d. a whitespace-only --section falls back to the default heading rather than
#     emitting an empty one.
bash "$KEEPER" append --vault "$V" --target "Notes/blank.md" --section '   ' \
  --body-file "$TMP/b.md" >/dev/null
grep -qE '^## [0-9]{2}:[0-9]{2} — entry' "$V/Notes/blank.md" \
  || fail "a blank --section did not fall back to the default heading:"$'\n'"$(cat "$V/Notes/blank.md")"

# --- --skip-if-hash: the append is idempotent per commit sha ---
#
# The capture gate this replaces lived in a host-local state dir while the vault
# is Syncthing-replicated (#62), so it could not see the note it was protecting.
# The note itself is the shared record, and it is what the guard reads.

# 15. a second append for a sha the target already has a section for is a no-op:
#     no new section, no duplicated body, and the reason goes to stderr.
S="$V/Projects/foo/2026-06-29.md"
BEFORE="$(cat "$S")"
printf 'a second capture of the same commit\n' > "$TMP/dup.md"
bash "$KEEPER" append --vault "$V" --target "Projects/foo/2026-06-29.md" \
  --section '## 16:45 — abc1234' --body-file "$TMP/dup.md" --skip-if-hash abc1234 \
  >"$TMP/skip.out" 2>"$TMP/skip.err" \
  || fail "--skip-if-hash on an already-captured sha must exit 0, not fail"
[ "$(cat "$S")" = "$BEFORE" ] \
  || fail "--skip-if-hash appended anyway; the target changed:"$'\n'"$(diff <(printf '%s\n' "$BEFORE") "$S" || true)"
grep -q 'skipped' "$TMP/skip.err" \
  || fail "the skip was silent — nothing on stderr said why nothing was written:"$'\n'"$(cat "$TMP/skip.err")"
grep -qF "Projects/foo/2026-06-29.md" "$TMP/skip.out" \
  || fail "skip did not print the target path on stdout, so a caller cannot tell which note holds it"

# 16. a sha the target does NOT have appends normally — the guard is per sha, not
#     a blanket "this file already exists" refusal.
bash "$KEEPER" append --vault "$V" --target "Projects/foo/2026-06-29.md" \
  --section '## 17:00 — 99f00d5' --body-file "$TMP/dup.md" --skip-if-hash 99f00d5 >/dev/null
grep -q '^## 17:00 — 99f00d5' "$S" || fail "--skip-if-hash blocked an sha the note did not have"

# 17. the guard reads section headings, not prose. A context bullet is free to
#     mention another commit's sha; matching anywhere in the file would then
#     silently drop that commit's own record.
printf 'reverts deadbee, see also deadbee\n' > "$TMP/prose.md"
bash "$KEEPER" append --vault "$V" --target "Notes/prose.md" \
  --section '## 12:00 — 1111111' --body-file "$TMP/prose.md" >/dev/null
bash "$KEEPER" append --vault "$V" --target "Notes/prose.md" \
  --section '## 12:05 — deadbee' --body-file "$TMP/b.md" --skip-if-hash deadbee >/dev/null
grep -q '^## 12:05 — deadbee' "$V/Notes/prose.md" \
  || fail "a sha mentioned in body prose was read as an existing section, dropping the record"

# 17b. the sha may sit anywhere in the heading. Commit capture writes it at the
#      START ("## <sha> — msg"), and an end-anchored match never fired for that
#      shape, so the only guard against a double capture was dead (#101).
printf 'first capture\n' > "$TMP/lead.md"
bash "$KEEPER" append --vault "$V" --target "Notes/lead.md" \
  --section '## 7ac9556 — repair the two guards (PR #357)' --body-file "$TMP/lead.md" >/dev/null
LEAD_BEFORE="$(cat "$V/Notes/lead.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/lead.md" \
  --section '## 7ac9556 — repair the two guards (PR #357)' --body-file "$TMP/dup.md" \
  --skip-if-hash 7ac9556 >/dev/null 2>&1
[ "$(cat "$V/Notes/lead.md")" = "$LEAD_BEFORE" ] \
  || fail "a sha at the start of the heading was not seen, so the commit was captured twice"

# 17c. the sha is compared case-insensitively — the validator accepts [0-9a-fA-F],
#      so a caller passing an uppercase sha must still hit its own section.
bash "$KEEPER" append --vault "$V" --target "Notes/lead.md" \
  --section '## 7AC9556 — same commit, uppercase' --body-file "$TMP/dup.md" \
  --skip-if-hash 7AC9556 >/dev/null 2>&1
[ "$(cat "$V/Notes/lead.md")" = "$LEAD_BEFORE" ] \
  || fail "an uppercase --skip-if-hash missed the lowercase section it names"

# 17d. an abbreviation/full-hash relation cannot be proven from the vault. It
#      must conflict without changing the note or creating idempotency state.
printf 'longer sha section\n' > "$TMP/long.md"
bash "$KEEPER" append --vault "$V" --target "Notes/boundary.md" \
  --section '## abc12345 — a different commit' --body-file "$TMP/long.md" >/dev/null
BOUNDARY_BEFORE="$(cat "$V/Notes/boundary.md")"
IDEMPOTENCY_BEFORE="$(find "$V/.obsidian" -path '*/keeper-idempotency/*' -type f | wc -l | tr -d ' ')"
set +e
bash "$KEEPER" append --vault "$V" --target "Notes/boundary.md" \
  --section '## abc1234 — the commit we mean' --body-file "$TMP/b.md" --skip-if-hash abc1234 \
  --request-id prefix-short-request --idempotency-key prefix-short-key --format json \
  > "$TMP/prefix-short.json"
PREFIX_SHORT_RC=$?
set -e
[ "$PREFIX_SHORT_RC" = 3 ] || fail "short-to-long hash relation did not conflict"
grep -q '"status":"conflict"' "$TMP/prefix-short.json" \
  || fail "short-to-long relation was not reported as conflict"
grep -q '"error_code":"CONFLICT"' "$TMP/prefix-short.json" \
  || fail "short-to-long relation masqueraded as an idempotency conflict"
grep -q 'verify the existing heading against the full commit' "$TMP/prefix-short.json" \
  || fail "prefix conflict omitted verification guidance"
[ "$(cat "$V/Notes/boundary.md")" = "$BOUNDARY_BEFORE" ] \
  || fail "short-to-long conflict changed the note"
IDEMPOTENCY_AFTER="$(find "$V/.obsidian" -path '*/keeper-idempotency/*' -type f | wc -l | tr -d ' ')"
[ "$IDEMPOTENCY_AFTER" = "$IDEMPOTENCY_BEFORE" ] \
  || fail "short-to-long conflict left a new idempotency record"

# 17daa. A prefix conflict discovered while recovering an existing pending
# append must preserve that pending evidence. The conflict is not retryable
# until the heading identity is verified, but recovery is still required.
PENDING_KEY=prefix-pending-key
PENDING_FULL=bcdefab1234567890bcdefab1234567890bcdefab
bash "$KEEPER" append --vault "$V" --target "Notes/pending-prefix.md" \
  --section '## baseline' --body-file "$TMP/long.md" >/dev/null
set +e
KEEPER_FAULT_INJECT=before_append bash "$KEEPER" append --vault "$V" \
  --target "Notes/pending-prefix.md" --section "## $PENDING_FULL — portable capture" \
  --body-file "$TMP/b.md" --skip-if-hash "$PENDING_FULL" \
  --request-id prefix-pending-first --idempotency-key "$PENDING_KEY" --format json \
  > "$TMP/prefix-pending-first.json"
PENDING_FIRST_RC=$?
set -e
[ "$PENDING_FIRST_RC" = 2 ] || fail "pending prefix fixture did not stop before append"
PENDING_KEY_HASH="$(printf '%s:%s\n' "${#PENDING_KEY}" "$PENDING_KEY" | shasum -a 256 | awk '{print $1}')"
PENDING_RECORD="$V/.obsidian/keeper-idempotency/$PENDING_KEY_HASH"
[ -f "$PENDING_RECORD" ] || fail "pending prefix fixture did not create recovery state"
PENDING_RECORD_BEFORE="$(cat "$PENDING_RECORD")"
bash "$KEEPER" append --vault "$V" --target "Notes/pending-prefix.md" \
  --section '## bcdefab — legacy capture' --body-file "$TMP/long.md" >/dev/null
PENDING_NOTE_BEFORE="$(cat "$V/Notes/pending-prefix.md")"
set +e
bash "$KEEPER" append --vault "$V" --target "Notes/pending-prefix.md" \
  --section "## $PENDING_FULL — portable capture" --body-file "$TMP/b.md" \
  --skip-if-hash "$PENDING_FULL" --request-id prefix-pending-retry \
  --idempotency-key "$PENDING_KEY" --format json > "$TMP/prefix-pending-retry.json"
PENDING_RETRY_RC=$?
set -e
[ "$PENDING_RETRY_RC" = 3 ] || fail "pending prefix recovery did not conflict"
grep -q '"recovery":{"required":true' "$TMP/prefix-pending-retry.json" \
  || fail "pending prefix conflict discarded required recovery state"
grep -q 'verify the existing heading against the full commit, then recover with the same idempotency_key' \
  "$TMP/prefix-pending-retry.json" \
  || fail "pending prefix conflict omitted safe recovery guidance"
grep -q '"retryable":false' "$TMP/prefix-pending-retry.json" \
  || fail "pending prefix conflict was marked retryable before identity verification"
[ "$(cat "$PENDING_RECORD")" = "$PENDING_RECORD_BEFORE" ] \
  || fail "pending prefix conflict changed existing recovery evidence"
[ "$(cat "$V/Notes/pending-prefix.md")" = "$PENDING_NOTE_BEFORE" ] \
  || fail "pending prefix conflict changed the note"

# 17dab. awk uses exit 2 for an input read failure, so the semantic prefix
# relation has a dedicated exit code. An unreadable note must fail closed and
# must not be reported as a hash conflict.
printf '## cdefabc1 — unreadable legacy heading\n' > "$V/Notes/unreadable-prefix.md"
chmod 000 "$V/Notes/unreadable-prefix.md"
set +e
bash "$KEEPER" append --vault "$V" --target "Notes/unreadable-prefix.md" \
  --section '## cdefabc — portable capture' --body-file "$TMP/b.md" \
  --skip-if-hash cdefabc --format json > "$TMP/unreadable-prefix.json" 2>/dev/null
UNREADABLE_PREFIX_RC=$?
set -e
chmod 600 "$V/Notes/unreadable-prefix.md"
[ "$UNREADABLE_PREFIX_RC" = 1 ] || fail "heading read failure did not fail closed"
grep -q '"error_code":"WRITE_FAILED"' "$TMP/unreadable-prefix.json" \
  || fail "heading read failure was misclassified as a prefix conflict"

# 17da. The reverse direction is also a conflict, including SHA-256 widths.
bash "$KEEPER" append --vault "$V" --target "Notes/reverse-boundary.md" \
  --section '## fedcba9 — legacy capture' --body-file "$TMP/long.md" >/dev/null
REVERSE_BEFORE="$(cat "$V/Notes/reverse-boundary.md")"
FULL_SHA1=fedcba9876543210fedcba9876543210fedcba98
set +e
bash "$KEEPER" append --vault "$V" --target "Notes/reverse-boundary.md" \
  --section "## $FULL_SHA1 — portable capture" --body-file "$TMP/b.md" --skip-if-hash "$FULL_SHA1" \
  --format json > "$TMP/prefix-full.json"
PREFIX_FULL_RC=$?
set -e
[ "$PREFIX_FULL_RC" = 3 ] || fail "long-to-short hash relation did not conflict"
grep -q '"error_code":"CONFLICT"' "$TMP/prefix-full.json" \
  || fail "long-to-short relation did not return generic CONFLICT"
[ "$(cat "$V/Notes/reverse-boundary.md")" = "$REVERSE_BEFORE" ] \
  || fail "long-to-short conflict changed the note"

FULL_SHA256=1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef
bash "$KEEPER" append --vault "$V" --target "Notes/sha256-boundary.md" \
  --section '## 1234567890ab — legacy SHA-256 capture' --body-file "$TMP/long.md" >/dev/null
SHA256_BEFORE="$(cat "$V/Notes/sha256-boundary.md")"
set +e
bash "$KEEPER" append --vault "$V" --target "Notes/sha256-boundary.md" \
  --section "## $FULL_SHA256 — portable capture" --body-file "$TMP/b.md" --skip-if-hash "$FULL_SHA256" \
  --format json > "$TMP/prefix-sha256.json"
PREFIX_SHA256_RC=$?
set -e
[ "$PREFIX_SHA256_RC" = 3 ] || fail "SHA-256 prefix relation did not conflict"
[ "$(cat "$V/Notes/sha256-boundary.md")" = "$SHA256_BEFORE" ] \
  || fail "SHA-256 prefix conflict changed the note"

# 17db. An exact heading wins over another prefix-related heading in the note.
EXACT_HASH=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
bash "$KEEPER" append --vault "$V" --target "Notes/exact-priority.md" \
  --section '## aaaaaaa — legacy heading' --body-file "$TMP/long.md" >/dev/null
bash "$KEEPER" append --vault "$V" --target "Notes/exact-priority.md" \
  --section "## $EXACT_HASH — exact heading" --body-file "$TMP/long.md" >/dev/null
EXACT_BEFORE="$(cat "$V/Notes/exact-priority.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/exact-priority.md" \
  --section "## $EXACT_HASH — replay" --body-file "$TMP/b.md" --skip-if-hash "$EXACT_HASH" \
  --format json > "$TMP/exact-priority.json" \
  || fail "exact replay conflicted with a different prefix-related heading"
grep -q '"status":"skipped"' "$TMP/exact-priority.json" \
  || fail "exact heading did not take priority over prefix conflict"
[ "$(cat "$V/Notes/exact-priority.md")" = "$EXACT_BEFORE" ] \
  || fail "exact-priority replay changed the note"

# 17e. fence tracking: a heading inside a code fence must not suppress capture.
printf '%s\n' '```markdown' '## deadbee — some diff heading' '```' > "$TMP/fenced.md"
bash "$KEEPER" append --vault "$V" --target "Notes/fenced.md" \
  --section '## 18:00 — init' --body-file "$TMP/fenced.md" >/dev/null
FENCE_BEFORE="$(cat "$V/Notes/fenced.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/fenced.md" \
  --section '## deadbee — real commit' --body-file "$TMP/b.md" --skip-if-hash deadbee >/dev/null
[ "$(cat "$V/Notes/fenced.md")" != "$FENCE_BEFORE" ] \
  || fail "a heading inside a code fence suppressed the commit's capture"

# 17f. fence tracking must distinguish the delimiter TYPE. A single boolean
#      toggled by both ``` and ~~~ mis-tracks a note that mixes them -- which is
#      exactly what a doc illustrating the capture format looks like -- leaving
#      an illustrative heading readable as a real capture. The consequence is a
#      false "already captured": insert exits 0, nothing is written, and there
#      is no retry, so the commit is lost. 17e above covers only the balanced
#      ``` case, which is why this survived.
printf '%s\n' '```markdown' 'an example, shown as text:' '~~~' \
  '## deadbee — illustrative only, not a real capture' '~~~' '```' \
  > "$TMP/mixed.md"
bash "$KEEPER" append --vault "$V" --target "Notes/mixed.md" \
  --section '## 18:00 — init' --body-file "$TMP/mixed.md" >/dev/null
MIXED_BEFORE="$(cat "$V/Notes/mixed.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/mixed.md" \
  --section '## deadbee — real commit' --body-file "$TMP/b.md" --skip-if-hash deadbee >/dev/null
[ "$(cat "$V/Notes/mixed.md")" != "$MIXED_BEFORE" ] \
  || fail 'a heading inside mixed backtick/tilde fences was read as a real capture; the commit was silently dropped'

# 17g. CommonMark indented code fences (1-3 spaces) must toggle fence state,
#      so headings inside indented fences are ignored by --skip-if-hash.
printf '%s\n' '   ```' '## 1111111 — indented illustrative heading' '   ```' \
  > "$TMP/indented.md"
bash "$KEEPER" append --vault "$V" --target "Notes/indented.md" \
  --section '## 18:00 — init' --body-file "$TMP/indented.md" >/dev/null
INDENTED_BEFORE="$(cat "$V/Notes/indented.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/indented.md" \
  --section '## 1111111 — real commit' --body-file "$TMP/b.md" --skip-if-hash 1111111 >/dev/null
[ "$(cat "$V/Notes/indented.md")" != "$INDENTED_BEFORE" ] \
  || fail 'a heading inside a 1-3 space indented fence was read as a real capture; commit was silently dropped'

# 17h. Under CommonMark, a mismatched fence pair (e.g. ``` closed with ~~~)
#      remains an unterminated fence extending to EOF. Headings after the
#      mismatched opening delimiter are treated as fenced content.
printf '%s\n' '```' 'some content' '~~~' '## 2222222 — heading after mismatched fence' \
  > "$TMP/mismatched.md"
bash "$KEEPER" append --vault "$V" --target "Notes/mismatched.md" \
  --section '## 18:00 — init' --body-file "$TMP/mismatched.md" >/dev/null
MISMATCHED_BEFORE="$(cat "$V/Notes/mismatched.md")"
bash "$KEEPER" append --vault "$V" --target "Notes/mismatched.md" \
  --section '## 2222222 — real commit' --body-file "$TMP/b.md" --skip-if-hash 2222222 >/dev/null
[ "$(cat "$V/Notes/mismatched.md")" != "$MISMATCHED_BEFORE" ] \
  || fail 'a heading after a mismatched fence pair was incorrectly treated as an un-fenced heading'


# 18. a malformed --skip-if-hash fails loudly. Silently treating an unusable
#     value as "no guard" turns a typo into a duplicate note, which is the
#     failure this flag exists to prevent.
bash "$KEEPER" append --vault "$V" --target "Notes/bad.md" --section x \
  --body-file "$TMP/b.md" --skip-if-hash "not-a-sha" 2>/dev/null \
  && fail "non-hex --skip-if-hash must fail rather than append unguarded"
[ -f "$V/Notes/bad.md" ] && fail "a rejected --skip-if-hash still wrote the note"
bash "$KEEPER" append --vault "$V" --target "Notes/bad.md" --section x \
  --body-file "$TMP/b.md" --skip-if-hash "" 2>/dev/null \
  && fail "empty --skip-if-hash must fail rather than append unguarded"

# --- validation guards (each must exit non-zero) ---

# 7. unknown subcommand
bash "$KEEPER" frobnicate 2>/dev/null && fail "unknown subcommand must fail"

# 8. missing both --target and --date
bash "$KEEPER" append --vault "$V" --section x --body-file "$TMP/b.md" 2>/dev/null && fail "missing target/date must fail"

# 9. both --target and --date
bash "$KEEPER" append --vault "$V" --target a.md --date 2026-06-29 --body-file "$TMP/b.md" 2>/dev/null && fail "both target and date must fail"

# 10. nonexistent vault
bash "$KEEPER" append --vault "$TMP/nope" --target a.md --section x --body-file "$TMP/b.md" 2>/dev/null && fail "nonexistent vault must fail"

# 11. path traversal — must fail AND must not write outside the vault
bash "$KEEPER" append --vault "$V" --target "../escape.md" --section x --body-file "$TMP/b.md" 2>/dev/null && fail "path traversal must fail"
[ -f "$TMP/escape.md" ] && fail "path traversal wrote outside the vault"

# 12. absolute --target rejected
bash "$KEEPER" append --vault "$V" --target "/etc/keeper-escape.md" --section x --body-file "$TMP/b.md" 2>/dev/null && fail "absolute target must fail"

# 13. unknown flag
bash "$KEEPER" append --vault "$V" --target a.md --bogus z 2>/dev/null && fail "unknown flag must fail"

# --- insert subcommand ---
printf '%s\n' '---' 'date: 2026-06-29' '---' '' '# My Session Note' 'content' > "$TMP/note.md"

# I1: insert writes the note verbatim; vault_index_apply owns the INDEX link.
# One note gets exactly ONE link, and it resolves — keeper must not hand-append
# a `- [[$title]]` of its own. When --title differed from the filename stem that
# produced two entries, the title one dangling, and the count-based coverage
# check read the result as healthy.
NF="$V/Decisions/2026-06-29-my-note.md"
bash "$KEEPER" insert --vault "$V" --target "Decisions/2026-06-29-my-note.md" \
  --body-file "$TMP/note.md" --title "My Session Note" >/dev/null
[ -f "$NF" ]                          || fail "insert did not write the note"
grep -q '^# My Session Note' "$NF"    || fail "insert body not written verbatim"
[ -f "$V/Decisions/INDEX.md" ]        || fail "insert did not create folder INDEX"
[ "$(grep -cF -- '- [[' "$V/Decisions/INDEX.md")" = "1" ] \
  || fail "expected exactly one INDEX link, got:"$'\n'"$(cat "$V/Decisions/INDEX.md")"
grep -qxF -- '- [[Decisions/2026-06-29-my-note]]' "$V/Decisions/INDEX.md" \
  || fail "INDEX link is not the resolvable path form:"$'\n'"$(cat "$V/Decisions/INDEX.md")"
grep -qF -- '[[My Session Note]]' "$V/Decisions/INDEX.md" \
  && fail "keeper hand-appended a title link; apply owns the link write"

# I2: refuse-on-exists (never overwrite)
bash "$KEEPER" insert --vault "$V" --target "Decisions/2026-06-29-my-note.md" --body-file "$TMP/note.md" 2>/dev/null && fail "insert must refuse to overwrite an existing note"

# I3: --session-link-date links into Daily/<date> under ## Session Links.
# The link target is the note's vault-relative path so it resolves from Daily/;
# the human title rides along as an alias. A bare `- [[Other Note]]` pointed at
# no file at all.
DLY="$V/Daily/2026-06-29.md"
bash "$KEEPER" insert --vault "$V" --target "Decisions/2026-06-29-other.md" \
  --body-file "$TMP/note.md" --title "Other Note" --session-link-date 2026-06-29 >/dev/null
[ -f "$DLY" ]                          || fail "session-link-date did not create the daily note"
grep -q '^## Session Links' "$DLY"     || fail "Session Links section missing"
grep -qxF -- '- [[Decisions/2026-06-29-other|Other Note]]' "$DLY" \
  || fail "Session Links entry is not the resolvable path|alias form:"$'\n'"$(cat "$DLY")"

# I4: two distinct notes sharing a title each get their own Session Links entry —
# they are different files. Deduping on title text dropped the second note's
# link entirely, silently losing it from the day's log.
bash "$KEEPER" insert --vault "$V" --target "Decisions/2026-06-29-dup.md" \
  --body-file "$TMP/note.md" --title "Other Note" --session-link-date 2026-06-29 >/dev/null
grep -qxF -- '- [[Decisions/2026-06-29-dup|Other Note]]' "$DLY" \
  || fail "second same-titled note lost its Session Links entry:"$'\n'"$(cat "$DLY")"

# I4b: the Session Links dedup is per path. A second insert of the same note
#      cannot test it — the overwrite guard rejects that before the link step
#      ever runs, so the assertion passed on the early abort rather than on the
#      dedup. Seed the link into the daily note instead, which is the state a
#      Syncthing round-trip or a hand-edit leaves, and let the insert reach the
#      branch.
awk '{print} /^## Session Links/ && !d {print "- [[Decisions/2026-06-29-seeded|Seeded]]"; d=1}' \
  "$DLY" > "$DLY.seed" && mv "$DLY.seed" "$DLY"
[ "$(grep -cF -- '[[Decisions/2026-06-29-seeded' "$DLY")" = "1" ] \
  || fail "fixture precondition: the seeded link should appear exactly once"
bash "$KEEPER" insert --vault "$V" --target "Decisions/2026-06-29-seeded.md" \
  --body-file "$TMP/note.md" --title "Seeded" --session-link-date 2026-06-29 >/dev/null
[ "$(grep -cF -- '[[Decisions/2026-06-29-seeded' "$DLY")" = "1" ] \
  || fail "Session Links entry duplicated for a note the daily note already linked:"$'\n'"$(grep -F 'seeded' "$DLY")"

# I5: malformed --session-link-date rejected
bash "$KEEPER" insert --vault "$V" --target "Decisions/z.md" --body-file "$TMP/note.md" --session-link-date "2026/06/29" 2>/dev/null && fail "malformed session-link-date must fail"

# I6: --title default is the filename stem (date prefix KEPT, so the wikilink resolves)
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-derived-title.md" --body-file "$TMP/note.md" >/dev/null
grep -qxF -- '- [[Notes/2026-06-29-derived-title]]' "$V/Notes/INDEX.md" || fail "default title (filename stem) failed"

# I7: --title default without a date prefix keeps the full basename
bash "$KEEPER" insert --vault "$V" --target "Notes/plain.md" --body-file "$TMP/note.md" >/dev/null
grep -qxF -- '- [[Notes/plain]]' "$V/Notes/INDEX.md" || fail "default title (no date prefix) failed"

# I7b: a bare body acquires required frontmatter — tags from the target folder.
#      Without this, every resolved insert (the fast path that skips the
#      librarian) landed a metadata-less note the tick immediately flagged as a
#      frontmatter gap. Date filling is config-driven: see I7f.
printf 'Bare body\n' > "$TMP/bare.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-bare-fm.md" --body-file "$TMP/bare.md" >/dev/null
BF="$V/Notes/2026-06-29-bare-fm.md"
[ "$(head -1 "$BF")" = "---" ]                     || fail "bare insert acquired no frontmatter"
grep -q '^tags: \[notes\]$' "$BF"                 || fail "bare insert did not infer tags from the folder"
grep -q '^Bare body$' "$BF"                       || fail "frontmatter injection disturbed the body"

# I7c: existing frontmatter is preserved; only required keys the note lacks are
#      added. Caller/librarian-authored keys must never be replaced or moved.
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-fm-keep.md" --body-file "$TMP/note.md" >/dev/null
KF="$V/Notes/2026-06-29-fm-keep.md"
grep -q '^date: 2026-06-29$' "$KF"                || fail "existing date key was not preserved"
[ "$(grep -c '^date: 2026-06-29$' "$KF")" = "1" ] || fail "existing date key duplicated"
grep -q '^tags: \[notes\]$' "$KF"                 || fail "missing required tags not added to existing frontmatter"
[ "$(head -1 "$KF")" = "---" ] && [ "$(sed -n '4p' "$KF")" = "---" ] \
  || fail "frontmatter block malformed after fill:"$'\n'"$(cat "$KF")"

# I7d: --tags/--date override inference; a malformed --date is rejected
printf 'Override body\n' > "$TMP/ovr.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-ovr.md" --body-file "$TMP/ovr.md" \
  --tags "custom-a, custom-b" >/dev/null
OV="$V/Notes/2026-06-29-ovr.md"
grep -q '^tags: \[custom-a, custom-b\]$' "$OV"    || fail "--tags override not written"
grep -q '^date:' "$OV" \
  && fail "date must not be filled when it is neither required nor passed"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-ovr-dated.md" --body-file "$TMP/ovr.md" \
  --tags "custom-a" --date 2025-01-02 >/dev/null
grep -q '^date: 2025-01-02$' "$V/Notes/2026-06-29-ovr-dated.md" \
  || fail "explicit --date not written when the note names no date"
bash "$KEEPER" insert --vault "$V" --target "Notes/bad-date.md" --body-file "$TMP/ovr.md" \
  --date "2025/01/02" 2>/dev/null && fail "malformed --date must fail"

# I7e: a same-key replay of the same payload is skipped, not a CONFLICT, even
#      though the stored note carries injected frontmatter the payload lacks.
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-idem-fm.md" \
  --body-file "$TMP/bare.md" --idempotency-key fm-replay-1 >/dev/null
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-idem-fm.md" \
  --body-file "$TMP/bare.md" --idempotency-key fm-replay-1 >/dev/null \
  || fail "same-payload replay after frontmatter injection must skip, not conflict"

# I7f: frontmatter_required from the config drives what gets filled — a config
#      requiring tags+date fills both on a bare body with no date in its name.
FMV="$TMP/fm-vault"; mkdir -p "$FMV/.obsidian"
printf -- '---\nfrontmatter_required: tags date\nvault_path: %s\n---\n' "$FMV" > "$TMP/fm-cfg.md"
OBSIDIAN_LOCAL_MD="$TMP/fm-cfg.md" bash "$KEEPER" insert \
  --vault "$FMV" --target "Projects/nh/2026-06-29-fm-req.md" --body-file "$TMP/bare.md" >/dev/null
RF="$FMV/Projects/nh/2026-06-29-fm-req.md"
grep -q '^tags: \[projects, nh\]$' "$RF"          || fail "config-required tags not filled"
grep -q '^date: 2026-06-29$' "$RF"                || fail "config-required date not filled from filename"

# I7e2: explicit --tags are part of the idempotency payload: the same key and
#       body with different --tags is a conflict, not a skipped retry.
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-idem-tags.md" \
  --body-file "$TMP/bare.md" --tags a --idempotency-key fm-tags-1 >/dev/null
set +e
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-idem-tags.md" \
  --body-file "$TMP/bare.md" --tags b --idempotency-key fm-tags-1 --format json \
  >"$TMP/idem-tags.json" 2>/dev/null
IT_RC=$?
set -e
[ "$IT_RC" = 3 ] || fail "same key with different --tags must conflict; rc=$IT_RC"
grep -q '"error_code":"IDEMPOTENCY_CONFLICT"' "$TMP/idem-tags.json" \
  || fail "different --tags replay was not reported as an idempotency conflict"

# I7g: a date filled from the write date survives a retry after midnight. With
#      date required and no date in the filename, a same-key retry and a
#      --recover on the next day must reuse the stored date, not restage today.
SHIM="$TMP/shim"; mkdir -p "$SHIM"
printf '#!/bin/sh\nif [ "$1" = "+%%Y-%%m-%%d" ]; then cat "$KEEPER_TEST_DAY"; exit 0; fi\nexec /bin/date "$@"\n' > "$SHIM/date"
chmod +x "$SHIM/date"
export KEEPER_TEST_DAY="$TMP/day"
MV="$TMP/mid-vault"; mkdir -p "$MV/.obsidian"
printf -- '---\nfrontmatter_required: tags date\nvault_path: %s\n---\n' "$MV" > "$TMP/mid-cfg.md"
printf '2026-06-29\n' > "$KEEPER_TEST_DAY"
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" bash "$KEEPER" insert --vault "$MV" \
  --target "Notes/midnight.md" --body-file "$TMP/bare.md" --idempotency-key mid-1 >/dev/null
grep -q '^date: 2026-06-29$' "$MV/Notes/midnight.md" || fail "write-date fallback not filled"
printf '2026-06-30\n' > "$KEEPER_TEST_DAY"
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" bash "$KEEPER" insert --vault "$MV" \
  --target "Notes/midnight.md" --body-file "$TMP/bare.md" --idempotency-key mid-1 >/dev/null \
  || fail "same-key retry after midnight must skip, not conflict"
printf '2026-06-29\n' > "$KEEPER_TEST_DAY"
set +e
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" KEEPER_FAULT_INJECT=after_note \
  bash "$KEEPER" insert --vault "$MV" --target "Notes/mid-partial.md" --body-file "$TMP/bare.md" \
  >/dev/null 2>&1
set -e
[ -f "$MV/Notes/mid-partial.md" ] || fail "fault fixture did not write the partial note"
printf '2026-06-30\n' > "$KEEPER_TEST_DAY"
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" bash "$KEEPER" insert --vault "$MV" \
  --target "Notes/mid-partial.md" --body-file "$TMP/bare.md" --recover >/dev/null 2>&1 \
  || fail "--recover after midnight must match the stored note"
grep -q '^date: 2026-06-29$' "$MV/Notes/mid-partial.md" || fail "recovery restaged the date"

# I7h: only the frontmatter block counts as existing keys — a "tags:" line in
#      the body must not stop the fill.
printf -- '---\ntitle: t\n---\n\nprose\ntags: discussed later\n' > "$TMP/bodykey.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-bodykey.md" --body-file "$TMP/bodykey.md" >/dev/null
[ "$(sed -n '3p' "$V/Notes/2026-06-29-bodykey.md")" = "tags: [notes]" ] \
  || fail "a body line hid the missing tags key:"$'\n'"$(cat "$V/Notes/2026-06-29-bodykey.md")"

# I7i: explicit --tags are sanitized like inferred tags — no injected keys,
#      no broken list.
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-tagsan.md" --body-file "$TMP/bare.md" \
  --tags $'Good One, a]\nstatus: pwned' >/dev/null
TS="$V/Notes/2026-06-29-tagsan.md"
grep -q '^status:' "$TS" && fail "--tags injected a frontmatter key"
grep -q '^tags: \[good-one, astatus-pwned\]$' "$TS" || fail "--tags not sanitized:"$'\n'"$(cat "$TS")"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-tagnone.md" --body-file "$TMP/bare.md" \
  --tags ' , ]' 2>/dev/null && fail "--tags with no usable tag must fail"

# I7j: when the body already sets a key, it wins over --tags/--date, and the
#      ignored value is reported rather than dropped silently.
printf -- '---\ntags: [old]\n---\n\nbody\n' > "$TMP/hastags.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-hastags.md" --body-file "$TMP/hastags.md" \
  --tags new --format json >"$TMP/hastags.json" 2>/dev/null
grep -q '^tags: \[old\]$' "$V/Notes/2026-06-29-hastags.md" || fail "body-authored tags were replaced"
grep -q '^tags: \[new\]$' "$V/Notes/2026-06-29-hastags.md" && fail "--tags duplicated an existing key"
grep -q '"warnings":\[[^]]*--tags ignored' "$TMP/hastags.json" || fail "ignored --tags was not reported"

# I7k: frontmatter the tick cannot read (CRLF, unclosed) passes through with a
#      warning instead of a silent commit.
printf -- '---\r\ntitle: x\r\n---\r\n\r\nbody\r\n' > "$TMP/crlf.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-crlf.md" --body-file "$TMP/crlf.md" \
  --format json >"$TMP/crlf.json" 2>/dev/null
cmp -s "$TMP/crlf.md" "$V/Notes/2026-06-29-crlf.md" || fail "CRLF body was rewritten"
grep -q '"warnings":\[[^]]*CRLF' "$TMP/crlf.json" || fail "CRLF frontmatter passed through silently"
printf -- '---\ntitle: x\nbody without close\n' > "$TMP/open.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-open.md" --body-file "$TMP/open.md" \
  --format json >"$TMP/open.json" 2>/dev/null
grep -q '"warnings":\[[^]]*unclosed' "$TMP/open.json" || fail "unclosed frontmatter passed through silently"
printf -- '----\nrule\n---\nmore\n' > "$TMP/rule.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-rule.md" --body-file "$TMP/rule.md" >/dev/null 2>&1
cmp -s "$TMP/rule.md" "$V/Notes/2026-06-29-rule.md" || fail "keys were injected into a ---- rule"

# I7l: --date must be a real calendar date; a glob character in the slug does
#      not leak into the inferred date.
bash "$KEEPER" insert --vault "$V" --target "Notes/bad-cal.md" --body-file "$TMP/bare.md" \
  --date 2026-13-45 2>/dev/null && fail "--date 2026-13-45 must fail"
bash "$KEEPER" insert --vault "$V" --target "Notes/bad-cal2.md" --body-file "$TMP/bare.md" \
  --date 2026-02-31 2>/dev/null && fail "--date 2026-02-31 must fail"
OBSIDIAN_LOCAL_MD="$TMP/fm-cfg.md" bash "$KEEPER" insert --vault "$FMV" \
  --target "Notes/2026-01-01-[x].md" --body-file "$TMP/bare.md" >/dev/null
grep -q '^date: 2026-01-01$' "$FMV/Notes/2026-01-01-[x].md" || fail "glob slug corrupted the inferred date"

# I7m: a pending key whose note never reached disk retries after midnight as
#      the same payload — the hash covers the caller's input, not the clock.
printf '2026-06-29\n' > "$KEEPER_TEST_DAY"
set +e
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" KEEPER_FAULT_INJECT=after_note \
  bash "$KEEPER" insert --vault "$MV" --target "Notes/mid-lost.md" --body-file "$TMP/bare.md" \
  --idempotency-key mid-lost-1 >/dev/null 2>&1
set -e
rm -f "$MV/Notes/mid-lost.md"
printf '2026-06-30\n' > "$KEEPER_TEST_DAY"
PATH="$SHIM:$PATH" OBSIDIAN_LOCAL_MD="$TMP/mid-cfg.md" bash "$KEEPER" insert --vault "$MV" \
  --target "Notes/mid-lost.md" --body-file "$TMP/bare.md" --idempotency-key mid-lost-1 \
  --format json >"$TMP/mid-lost.json" 2>/dev/null \
  || fail "pending key retried after midnight must not conflict: $(cat "$TMP/mid-lost.json")"
grep -q '^date: 2026-06-30$' "$MV/Notes/mid-lost.md" || fail "lost-note retry did not stage the retry date"

# I7n: --recover accepts a note an older keeper wrote without staging (raw
#      body), so an upgrade mid-insert does not wedge the record.
mkdir -p "$V/Legacy"
cp "$TMP/bare.md" "$V/Legacy/2026-06-29-legacy.md"
bash "$KEEPER" insert --vault "$V" --target "Legacy/2026-06-29-legacy.md" --body-file "$TMP/bare.md" \
  --recover >/dev/null 2>&1 || fail "--recover rejected a raw-body note from an older keeper"
grep -qxF -- '- [[Legacy/2026-06-29-legacy]]' "$V/Legacy/INDEX.md" || fail "legacy recovery did not link the note"

# I8: insert path-traversal guard
bash "$KEEPER" insert --vault "$V" --target "../evil.md" --body-file "$TMP/note.md" 2>/dev/null && fail "insert path traversal must fail"
[ -f "$TMP/evil.md" ] && fail "insert traversal wrote outside the vault"

# I9: a healthy insert raises no link warning — the warning below must mean
#     something when it appears.
bash "$KEEPER" insert --vault "$V" --target "Notes/quiet.md" \
  --body-file "$TMP/note.md" >/dev/null 2>"$TMP/quiet.err"
grep -q 'keeper: warning' "$TMP/quiet.err" \
  && fail "insert warned about a link it did write:"$'\n'"$(cat "$TMP/quiet.err")"

# I10: when the INDEX link cannot be written, insert reports a recoverable
#      partial rather than returning false success for an unlinked note (#104).
if [ "$(id -u)" = "0" ]; then
  printf 'skip: unlinkable-INDEX assertion (running as root ignores 0444)\n' >&2
else
  mkdir -p "$V/Locked"
  printf '# Locked Index\n' > "$V/Locked/INDEX.md"
  chmod 444 "$V/Locked/INDEX.md"
  set +e
  bash "$KEEPER" insert --vault "$V" --target "Locked/2026-06-29-orphan.md" \
    --body-file "$TMP/note.md" --format json >"$TMP/lock.out" 2>"$TMP/lock.err"
  LOCK_RC=$?
  set -e
  chmod 644 "$V/Locked/INDEX.md"
  [ "$LOCK_RC" = "2" ] || fail "unlinked note must report partial; rc=$LOCK_RC"
  [ -f "$V/Locked/2026-06-29-orphan.md" ] || fail "insert did not write the note"
  grep -q '"status":"partial"' "$TMP/lock.out" \
    || fail "insert reported false success on an unlinked note"
  grep -q '"recovery":' "$TMP/lock.out" || fail "partial INDEX write omitted recovery"
  bash "$KEEPER" insert --vault "$V" --target "Locked/2026-06-29-orphan.md" \
    --body-file "$TMP/note.md" --recover --format json >/dev/null \
    || fail "INDEX partial was not recoverable"
fi

# I11: a Daily/ note that cannot be replaced leaves no stray temp file behind,
#      and says so. `> "$daily.ktmp" && mv` left a .ktmp in the user's Daily/
#      folder on failure — and since the note itself commits first, the obvious
#      retry then died on "target already exists" rather than re-linking.
if [ "$(id -u)" = "0" ]; then
  printf 'skip: unwritable-daily assertion (running as root ignores 0444)\n' >&2
else
  # The directory, not the file: rename(2) needs write permission on the
  # directory, so a 0444 daily note is still replaceable and nothing fails.
  LOCKDAY="$V/Daily/2026-07-01.md"
  printf -- '---\ndate: 2026-07-01\n---\n\n## Session Links\n' > "$LOCKDAY"
  chmod 555 "$V/Daily"
  set +e
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-07-01-locked-daily.md" \
    --body-file "$TMP/note.md" --title "Locked Daily" --session-link-date 2026-07-01 --format json \
    >"$TMP/lockday.out" 2>"$TMP/lockday.err"
  LOCKDAY_RC=$?
  set -e
  chmod 755 "$V/Daily"
  [ "$LOCKDAY_RC" = "2" ] || fail "failed daily backlink must report partial; rc=$LOCKDAY_RC"
  [ -f "$V/Notes/2026-07-01-locked-daily.md" ] || fail "insert did not write the note"
  grep -q '"status":"partial"' "$TMP/lockday.out" \
    || fail "an unwritable Daily/ directory reported false success"
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-07-01-locked-daily.md" \
    --body-file "$TMP/note.md" --title "Locked Daily" --session-link-date 2026-07-01 \
    --recover --format json >/dev/null || fail "daily backlink partial was not recoverable"
  STRAY="$(find "$V/Daily" -maxdepth 1 -name '.Daily-*' | wc -l | tr -d ' ')"
  [ "$STRAY" = "0" ] \
    || fail "$STRAY stray temp file(s) left in Daily/ after a failed session link"

  # I11b: the same, for the day that has NO daily note yet — the shape the
  # fixture above skips, and the one where the unguarded writes lived. Creating
  # the note, appending the section and swapping are three separate writes;
  # guarding only the last still aborts the insert after the note committed,
  # which a caller reads as "not captured" for a capture that happened.
  chmod 555 "$V/Daily"
  set +e
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-07-02-no-daily-yet.md" \
    --body-file "$TMP/note.md" --title "No Daily Yet" --session-link-date 2026-07-02 --format json \
    >"$TMP/nodaily.out" 2>"$TMP/nodaily.err"
  NODAILY_RC=$?
  set -e
  chmod 755 "$V/Daily"
  [ "$NODAILY_RC" = "2" ] || fail "uncreatable daily note must report partial; rc=$NODAILY_RC"
  [ -f "$V/Notes/2026-07-02-no-daily-yet.md" ] || fail "insert did not write the note"
  grep -q '"recovery":' "$TMP/nodaily.out" || fail "daily creation partial omitted recovery"
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-07-02-no-daily-yet.md" \
    --body-file "$TMP/note.md" --title "No Daily Yet" --session-link-date 2026-07-02 \
    --recover --format json >/dev/null || fail "daily creation partial was not recoverable"

  # I11c: swap failure on an existing daily note warns specifically about linking.
  FSWAP="$TMP/fault-swap"; mkdir -p "$FSWAP/lib"
  cp "${ROOT_DIR}/scripts/keeper" "${ROOT_DIR}/scripts/keeper-core" "$FSWAP/"
  find "${ROOT_DIR}/scripts/lib" -maxdepth 1 -type f -exec cp {} "$FSWAP/lib/" \;
  cat >> "$FSWAP/lib/note-hash.sh" <<'EOF'
keeper_swap_or_clean() {
  case "$2" in
    */Daily/*) rm -f "$1" 2>/dev/null; return 1 ;;
    *) mv "$1" "$2" ;;
  esac
}
EOF
  set +e
  bash "$FSWAP/keeper" insert --vault "$V" --target "Notes/2026-07-01-swap-fail.md" \
    --body-file "$TMP/note.md" --title "Swap Fail" --session-link-date 2026-07-01 \
    --format json >"$TMP/swapfail.out" 2>"$TMP/swapfail.err"
  SWAPFAIL_RC=$?
  set -e
  [ "$SWAPFAIL_RC" = "2" ] || fail "daily swap failure must report partial; rc=$SWAPFAIL_RC"
  grep -q '"status":"partial"' "$TMP/swapfail.out" \
    || fail "a daily swap failure reported false success"
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-07-01-swap-fail.md" \
    --body-file "$TMP/note.md" --title "Swap Fail" --session-link-date 2026-07-01 \
    --recover --format json >/dev/null || fail "daily swap partial was not recoverable"
  STRAY="$(find "$V/Daily" -maxdepth 1 -name '.Daily-*' | wc -l | tr -d ' ')"
  [ "$STRAY" = "0" ] || fail "$STRAY stray temp file(s) left after failed swap"
fi

# I10b: an unusable INDEX target is also a recoverable partial, not success.
if [ "$(id -u)" = "0" ]; then
  printf 'skip: unwritable-INDEX assertion (running as root)\n' >&2
else
  mkdir -p "$V/Blocked"
  mkdir -p "$V/Blocked/INDEX.md"
  set +e
  bash "$KEEPER" insert --vault "$V" --target "Blocked/2026-07-03-blocked-index.md" \
    --body-file "$TMP/note.md" --title "Blocked Index" --format json \
    >"$TMP/blockidx.out" 2>"$TMP/blockidx.err"
  BLOCKIDX_RC=$?
  set -e
  [ "$BLOCKIDX_RC" = "2" ] || fail "unusable INDEX must report partial; rc=$BLOCKIDX_RC"
  [ -f "$V/Blocked/2026-07-03-blocked-index.md" ] || fail "insert did not write the note"
  grep -q '"status":"partial"' "$TMP/blockidx.out" || fail "unusable INDEX reported false success"
  rmdir "$V/Blocked/INDEX.md" 2>/dev/null || true
  bash "$KEEPER" insert --vault "$V" --target "Blocked/2026-07-03-blocked-index.md" \
    --body-file "$TMP/note.md" --title "Blocked Index" --recover --format json >/dev/null \
    || fail "unusable INDEX partial was not recoverable"

  # I10c: when the locked INDEX apply returns a non-zero rc, insert reports the rc suffix.
  FIDX="$TMP/fault-idx"; mkdir -p "$FIDX/lib"
  cp "${ROOT_DIR}/scripts/keeper" "${ROOT_DIR}/scripts/keeper-core" "$FIDX/"
  find "${ROOT_DIR}/scripts/lib" -maxdepth 1 -type f -exec cp {} "$FIDX/lib/" \;
  cat >> "$FIDX/lib/vault-index.sh" <<'EOF'
vault_index_apply_held() { return 42; }
EOF
  set +e
  bash "$FIDX/keeper" insert --vault "$V" --target "Notes/2026-06-29-rc-fail.md" \
    --body-file "$TMP/note.md" --title "RC Fail" --format json \
    >"$TMP/rcfail.out" 2>"$TMP/rcfail.err"
  RCFAIL_RC=$?
  set -e
  [ "$RCFAIL_RC" = "2" ] || fail "INDEX apply failure must report partial; rc=$RCFAIL_RC"
  grep -q '"recovery":' "$TMP/rcfail.out" || fail "INDEX apply partial omitted recovery"
  bash "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-rc-fail.md" \
    --body-file "$TMP/note.md" --title "RC Fail" --recover --format json >/dev/null \
    || fail "INDEX apply partial was not recoverable"
fi

# 14. zsh portability — both subcommands clean under zsh (insert sources the substrate libs)
if command -v zsh >/dev/null 2>&1; then
  zsh "$KEEPER" append --vault "$V" --target "Notes/z.md" --section '## z — t' --body-file "$TMP/b.md" >/dev/null 2>"$TMP/zerr" \
    || { cat "$TMP/zerr" >&2; fail "keeper append broke under zsh"; }
  grep -q '^## z — t' "$V/Notes/z.md" || fail "zsh keeper append did not write"
  zsh "$KEEPER" insert --vault "$V" --target "Notes/2026-06-29-zinsert.md" \
    --body-file "$TMP/note.md" --title "Z Insert" --session-link-date 2026-06-29 >/dev/null 2>>"$TMP/zerr" \
    || { cat "$TMP/zerr" >&2; fail "keeper insert broke under zsh"; }
  grep -qxF -- '- [[Notes/2026-06-29-zinsert]]' "$V/Notes/INDEX.md" || fail "zsh keeper insert did not link INDEX"
fi

# 15. structured idempotency is enforced inside the keeper lock.
printf 'idempotent body\n' > "$TMP/idempotent.md"
bash "$KEEPER" insert --vault "$V" --target "Notes/idempotent.md" \
  --body-file "$TMP/idempotent.md" --request-id request-1 --idempotency-key keeper-key-1 \
  --format json > "$TMP/idempotent-first.json"
grep -q '"status":"committed"' "$TMP/idempotent-first.json" || fail "first idempotent write did not commit"
grep -q '"request_id":"request-1"' "$TMP/idempotent-first.json" || fail "structured outcome omitted request_id"
grep -q '"affected_paths":' "$TMP/idempotent-first.json" || fail "structured outcome omitted affected_paths"
bash "$KEEPER" insert --vault "$V" --target "Notes/idempotent.md" \
  --body-file "$TMP/idempotent.md" --request-id request-2 --idempotency-key keeper-key-1 \
  --format json > "$TMP/idempotent-skip.json"
grep -q '"status":"skipped"' "$TMP/idempotent-skip.json" || fail "same key and payload did not skip"
printf 'different body\n' > "$TMP/idempotent-different.md"
set +e
bash "$KEEPER" insert --vault "$V" --target "Notes/idempotent.md" \
  --body-file "$TMP/idempotent-different.md" --request-id request-3 --idempotency-key keeper-key-1 \
  --format json > "$TMP/idempotent-conflict.json"
IDEMPOTENCY_RC=$?
set -e
[ "$IDEMPOTENCY_RC" = 3 ] || fail "different payload reused under one key did not conflict"
grep -q '"error_code":"IDEMPOTENCY_CONFLICT"' "$TMP/idempotent-conflict.json" \
  || fail "idempotency conflict omitted stable error code"

cat > "$V/Daily/idempotent-existing.md" <<'EOF'
## abc1234 — existing

already captured
EOF
printf 'same skipped body\n' > "$TMP/idempotent-skip-body.md"
for request_id in skip-request-1 skip-request-2; do
  bash "$KEEPER" append --vault "$V" --target "Daily/idempotent-existing.md" \
    --section '## abc1234 — existing' --body-file "$TMP/idempotent-skip-body.md" \
    --skip-if-hash abc1234 --request-id "$request_id" --idempotency-key keeper-skip-key \
    --format json > "$TMP/$request_id.json" \
    || fail "same-key existing-section replay returned partial"
  grep -q '"status":"skipped"' "$TMP/$request_id.json" \
    || fail "same-key existing-section replay was not skipped"
  grep -q '"recovery":{"required":false,"action":""}' "$TMP/$request_id.json" \
    || fail "same-key existing-section replay retained recovery state"
done

echo "PASS: keeper-cli"
