---
name: keeper-save
description: Agent-facing entry point for filing or appending a structured note through the vault keeper. Triggers when another agent or skill needs to persist a note — findings, decisions, observations, research results, daily-log entries — into the vault without back-and-forth. Humans use /obsidian:ask instead. Validates the structured payload then writes it directly through the local keeper CLI (APPEND, and INSERT with `resolved: true`) with no subagent; only an unresolved INSERT dispatches the vault-librarian for routing/dedup judgment.
version: 1.2.1
---

# keeper-save (Agent-Facing Vault Write)

## Writer ownership first

Run `python3 "${CLAUDE_PLUGIN_ROOT}/scripts/lib/capture-owner.py" status` before
any local config, vault read, or write. An error or `phase: draining` means stop
and report unresolved ownership, not a fallback. `owner: disabled` means no
writes, including explicit saves. `owner: legacy` follows the local steps below.

For `owner: mcp`, use only the connected public MCP tools and STOP before the
local procedure below. No vault mount, local keeper, watcher, or librarian writer:

- Resolve routing and duplicates using bounded MCP reads and the server's
  `obsidian://taxonomy` resource and advertised conventions. Do not invent
  unavailable folders or interpret prompt results as write authority.
- INSERT uses `obsidian_keeper_save` with `title`, exact `body`, resolved
  `folder_hint`, `resolved: true`, and a stable `idempotency_key`. The API derives
  the filename from title; do not send `target`. Verify the advertised schema
  before translating a caller's exact target. The keeper fills required
  frontmatter the payload lacks (tags from the folder, date from a filename
  date) per the vault's `frontmatter_required`; pass `type`, `links`, `date`,
  or `tags` only when the caller asked for them. Existing frontmatter keys are
  never replaced or duplicated, even by `date`/`tags`; an ignored value is
  reported in the outcome's `warnings`.
  Pass `session_link_date` only when requested.
- APPEND uses `obsidian_daily_append`: body becomes `content`, target becomes
  `target_path`, or pass `date` without `target_path`; preserve `section`,
  `skip_if_hash` and optional `init_content`. Use a stable idempotency key.
- A committed/skipped receipt with no warnings or recovery requirement is not
  interchangeable with timeout, partial success, conflict, or a missing receipt.
  Verify the authoritative target and requested INDEX/daily links. For an
  uncertain result inspect status and read back before retrying the identical
  payload/key. Never change keys to evade a conflict or retry through local files.

Routine authorized saves need no extra human approval. If managed host policy
denies a tool, report that policy; do not weaken it or switch writers.

File or append a structured note through the vault keeper. This is the
agent-facing door: humans use `/obsidian:ask`; agents and sub-skills use this.

**Fully specified writes never spawn a model.** An APPEND, or an INSERT with
`resolved: true`, is one local `keeper` CLI call — do not dispatch the
`vault-librarian` (or any Task/Agent) for it. Only an INSERT whose routing or
dedup is unresolved needs the librarian's judgment. This skill does NOT
re-implement routing, dedup, or templates; a keeper-saved note is identical to
a librarian-filed one.

If the caller already has the body and the exact target, set `resolved: true`
(insert) or pass `target`/`date` (append) and call this skill — do not hand the
filing to a subagent. Use the `keeper` CLI as the single writer; do not also
write the same note through an MCP tool. Use one MCP write only on a route where
the keeper CLI is unavailable and the MCP write tools are actually present —
never assume they are. Bounded MCP reads are a separate read workflow.

Two operations, selected by the `op` field (default `insert`):
- **INSERT** — file a new note (findings, decisions, observations).
- **APPEND** — add a timestamped section to an existing dated note (daily-log
  entries), creating it from the template if absent.

## Payload format

Write a temp file with this exact layout:

```
op: <optional — insert (default) | append>
title: <required for insert — note title (also the INDEX/Session-Links link text)>
folder_hint: <optional — target folder path, e.g. CEO/agents/hari-seldon>
resolved: <optional — true: caller already routed + deduped; keeper writes to
           the resolved target as-is, skipping its own routing and dedup. Any
           other value / absent = keeper routes + dedups (folder_hint a hint).>
type: <optional — note type, e.g. finding, decision, observation>
links: <optional — comma-separated wikilink targets, e.g. Note A, Note B>
date: <append: YYYY-MM-DD; resolves to the daily note for that date>
target: <append: explicit note path, e.g. Daily/2026-06-29.md.
         insert+resolved: the full vault-relative path the caller resolved,
         e.g. Decisions/2026-06-29-my-note.md>
section: <append, optional — section heading, e.g. ## 14:30 — Topic>
hash: <append, optional — commit sha (7+ hex); a replay of the same sha is skipped
       instead of appended twice>
session_link_date: <insert+resolved, optional — YYYY-MM-DD; adds a
                    `- [[title]]` entry under that daily note's ## Session Links>
---
<body — required; everything after the --- line>
```

Header lines before `---`: `key: value` pairs. Order is not significant.
For `op: insert`, `title` and body are required. For `op: append`, body and at
least one of `date`/`target` are required (no `title` needed). An unknown `op`
is rejected, never coerced.
`links` values are normalized to `[[Name]]` wikilinks before dispatch.

## Steps

1. **Write the payload** to a temp file using the format above.

2. **Validate the payload.**
   Source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/keeper-save-payload.sh` and run
   `kspayload_validate <payload-file>`. On failure it prints
   `keeper-save: missing required field: <title|body>` to stderr.
   Return the error to the caller and stop — do not write.

3. **Check vault staleness.**
   Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ask-staleness.sh"`; if it prints a
   line, surface it as a `⚠` banner before proceeding.

4. **Route by op + resolution.** Read `op` (`kspayload_field <payload> op`;
   empty = insert). **Mechanical writes go straight to the keeper CLI — no
   subagent.** Only an *unresolved* insert needs the librarian's routing/dedup
   judgment. Resolve the vault once (read `vault_path` from the config that
   `${CLAUDE_PLUGIN_ROOT}/scripts/lib/resolve-config.sh` prints) and write the
   body to a temp file: `kspayload_body <payload> > <body-temp>`.

   **`append`** → run the CLI directly:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/keeper" append --vault "$VAULT" \
     {--target "<target>" | --date "<date>"} --section "<section>" \
     --body-file "<body-temp>" [--init-file "<init-temp>"] \
     [--skip-if-hash "<hash>"]
   ```
   Pass `--skip-if-hash` whenever the payload has a `hash`; a skip exits 0 with
   a "skipped" notice, which is not a failure.
   For a `--date` append whose daily note may not exist, first render an
   `--init-file`: read `$VAULT/Daily/_Daily Template.md` (substitute `{{date}}`)
   if present, else a minimal `---\ndate: <date>\ntags: [daily]\n---\n\n# <date>\n`.

   **`insert` with `resolved: true`** → the caller already routed + deduped; run
   the CLI directly (no subagent):
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/keeper" insert --vault "$VAULT" \
     --target "<target>" --body-file "<body-temp>" --title "<title>" \
     [--session-link-date "<session_link_date>"]
   ```
   Use the payload's `target` (the caller's resolved full path). A `resolved:
   true` payload with no `target` is not resolved: treat it as an unresolved
   insert below rather than guessing a path. Pass `--session-link-date` from
   the `session_link_date` field when set. The CLI writes the note, links the
   folder INDEX, and (if dated) adds the Session-Links entry.

   **`insert` without `resolved`** → dispatch the `obsidian:vault-librarian`
   subagent with hint `INSERT` (it routes, dedups, templates, links INDEX),
   passing `title`, body, `folder_hint`, `type`, and normalized
   `kspayload_links`. This is the only path that still spawns a subagent — the
   one that needs judgment.

5. **Relay the committed path** back to the caller: what was written and where.
   Report keeper failures verbatim (a non-zero exit means not written); keep the
   `--skip-if-hash` guard when the caller supplied a `hash`.
   For an unresolved insert, if the librarian reports low-confidence routing or a
   near-duplicate, surface its question — do not auto-resolve it.
