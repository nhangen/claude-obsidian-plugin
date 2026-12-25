# obsidian

**Obsidian vault integration for Claude Code and Codex: capture sessions and commit context, and create or recall notes from the CLI.**

## Why

Long agent sessions and the commits they produce hold context that's gone the moment the session ends: why a decision was made, what was investigated and rejected, loose ends flagged for later. Pasting that into Obsidian by hand is the kind of chore that doesn't get done. This plugin captures Claude Code sessions and commit context, supports separately activated native Codex capture or its guarded legacy post-commit skill, and routes notes to the right folder.

## How it works

### Server and plugin client

The Obsidian plugin is the user-facing client for supported AI hosts, including
Claude Code and Codex. The independent [Obsidian MCP server](https://github.com/nhangen/obsidian-mcp)
runs where the vault is accessible; remote users do not need a local vault or
the private llm-tools harness. Compatibility depends on the host's integration,
not the model it runs.

The intended setup is **install the plugin, connect to the server, and configure
capture once**. Public transport and capture helpers are implementation
dependencies, not a third product users should have to install manually. Plugin
setup should verify and manage a compatible runtime while preserving credentials,
unrelated settings, pending captures and explicit writer ownership. Completing
that unified onboarding is tracked in [#254](https://github.com/nhangen/claude-obsidian-plugin/issues/254);
this documentation does not claim it is already available on every host.

Today, Claude's remote setup can install/reuse the verified runtime, but automatic
capture still requires its separate, explicit ownership handoff. The packaged
Codex integration preserves the legacy commit-capture skill and includes dormant
native hooks for an explicitly activated, verified user-wide Codex profile.
Installing the Codex plugin alone does not activate capture or trust its hooks. OpenCode
supports direct MCP tools, not automatic capture parity. See the host guides
below for the shipped boundaries. Standard MCP connections and advanced direct
runtime setup remain supported without the plugin.

Client capture entry points require Bash and Python 3.11+ with POSIX `fcntl`
locking on macOS, Linux or WSL, including the guarded legacy keeper. Native
Windows Python is not supported by this writer guard. Install these prerequisites
before upgrading existing clients; missing guards fail closed, not through an
unguarded local fallback. The authoritative server's keeper primitive remains
separate and does not adopt a client's ownership setting.

Legacy local capture remains the default. The opt-in MCP writer uses the public
[obsidian-mcp client](https://github.com/nhangen/obsidian-mcp), not a private
harness or another local server. Its plugin attachment is a separate capture
profile, not a replacement for existing host settings. It requires a public
client release that explicitly supports `claude-plugin` attachment; client
`0.1.0` does not. Source support alone does not activate or publish a rollout.

### MCP writer handoff

The plugin dispatches hooks through `scripts/capture-hook.sh`. Generic capture
planning, commit execution, receipts, retry and recovery remain in the verified
public client. The plugin owns only host-local writer admission and delegation.
Manual skills honor the same owner. MCP failure never falls back to a vault
mount or local keeper. Codex activation has its own record for each canonical
`CODEX_HOME`; it does not replace Claude's default profile or project mappings.
The legacy Codex skill remains available only when its writer admission permits it.

Inspect ownership without changing clients:

```bash
python3 scripts/lib/capture-owner.py status
python3 scripts/lib/capture-owner.py inspect-legacy
```

`inspect-legacy` reports evidence paths, SHA-256 digests, classifications, and blocking counts
without creating or changing state directories, locks, permissions, or ownership.
Exit `0` means the inspected legacy evidence is clear, `1` means blockers remain,
and `2` means inspection could not complete safely. This is a snapshot of legacy
evidence only; it does not check public profiles or establish handoff readiness.
Use this command before attempting a handoff, which closes admission.
Inspection refuses directory symlinks and stops above 256 sessions, 4096 directory
entries, 2048 evidence files, 16 MiB of evidence, or a 1 MiB report. Each evidence
file is limited to 1 MiB. Exceeding a limit is an inspection error, not clearance.

Exact v1 checkpoints from 1.24.1 without a `pending` field are classified as
`legacy_checkpoint_history`, with indeterminate delivery. Same-session terminal
boundary corroboration is reported separately and does not prove a saved note.
This history remains blocking until explicitly reconciled through the
content-bound operator resolution below. Unknown or malformed activity schemas,
new pending activity, failed receipts, missing/invalid acknowledgements, and
unobserved launches remain blocking. An empty `pending` list does not authorize
an unknown schema.

Explicit directory attachments support session-only capture outside Git when the
pinned public runtime advertises `projectModes["claude-plugin"]` containing
`directory`. Attach with `--project-mode directory` and an exact canonical project
directory. Session routing selects the most-specific registered root by path
components before any Git operation; sibling-prefix paths, symlink escapes and
noncanonical registrations are refused. Nested repositories remain session-only
under a directory profile unless separately attached as a more-specific Git
profile. Directory mode never manufactures commit metadata or enables commit
capture. Existing profiles without `projectMode` retain Git behavior; malformed
or unsupported modes fail closed. Capability negotiation and hook execution
share the existing bounded hook budget.

Automatic MCP capture can be configured once for the user, not once per workspace.
With a public client advertising `captureScopes["claude-plugin"]` containing
`user`, attach a private default without a project:

```bash
python3 /absolute/public-client/current/bin/obsidian-mcp-native attach \
  --host claude-plugin --scope user --home /absolute/new-user-capture-profile \
  --folder <authorized-inbox-folder> --daily-folder <server-daily-folder> \
  --release-sha256 <verified-release-json-sha256>
```

This is explicit user-wide capture opt-in. It does not scan or upload workspace
files. The public runtime automatically isolates capture state for new Git and
non-Git workspaces outside the workspace; Git work supports commit capture and
plain directories support sessions only. The configured fallback folder is used
without inventing a taxonomy. Existing project profiles remain optional
most-specific overrides, not enrollment requirements.

An intentional handoff requires stopping older plugin clients and all competing
writers, inspecting their history, then invoking `handoff --owner mcp --scope user
--profile /absolute/new-user-capture-profile --verification
legacy-writers-stopped-and-history-inspected`. To exclude private directories,
add repeatable `--exclude-project /absolute/private-directory` during handoff;
exclusions cover descendants and win over both overrides and the default.
`--clear-exclusions` explicitly resets the retained exclusions. To add a project
override instead, retain `--project /absolute/project --profile /absolute/profile`
with the default `--scope project`. Invalid overrides never silently send content
through the default. Existing profiles and their pending evidence are retained
and drained before any transition, including all automatic default workspaces.
Older public runtimes cannot activate user-scope capture. Use `--owner legacy` for rollback
or `--owner disabled` to stop all captures. This is host-local ownership, not a
cross-machine fence. It does not stop another machine, uninstall maintenance,
remove credentials, or change a running client's loaded plugin version.

The plugin adapter makes capture refusals advisory for ordinary Bash commands,
including when an existing profile is pinned to an older public runtime. Pending
capture evidence and runtime pins stay unchanged; protected MCP writes retain
their validation. New commit calls can continue without a profile migration or
clearing unresolved captures. Healthy capture rewrites still use the pinned
runtime and its execution safeguards.

The shared admission lock covers capture-worker launch and descendants retaining
its lease, including when their supervisor is killed. Codex execution cleans up
its managed initial process group, not independently detached user Git-hook
daemons. Unleased capture re-entry must reacquire admission; this is not an OS
sandbox. A durable launch intent exists before spawning;
missing workers and busy requests for a newer boundary stay unresolved until
that exact boundary is observed or its evidence is deliberately reconciled.
An observed launch is not a successful-write receipt. Handoff refuses active workers, unresolved legacy
snapshots/receipts/emitted commits, and pending public capture. A transition
that stops after closing admission stays `draining`; repair the evidence and
rerun it. To cancel an incomplete transition and recover through the unchanged
previous owner, run `capture-owner.py resume`; it reopens that owner only and
retains all pending state. Never delete pending state to make the check pass. When history and
the authoritative vault have been inspected, `resolve-legacy --evidence
<specific state-relative file> --verification
authoritative-vault-and-history-inspected --evidence-sha256 <inspected digest>
--reason <explanation>` retains a
content-bound resolution alongside the original evidence. It is explicitly an
operator resolution, not a fabricated MCP success receipt.
The optional `--evidence-sha256` rejects changed evidence under the exclusive
admission lock before recording a disposition. Supply the digest from inspection;
older invocations without it remain supported and rely on the operator attestation.

New legacy commit records remain pending until keeper returns success and its
exact commit heading is read back using the keeper's fence-aware parser.
Full-hash keeper appends register before execution, including installed Git
hooks; configured vaults and date targets are resolved once and forwarded to
the writer. Failed attempts block handoff, and re-admitted captures cannot reuse
an earlier operator resolution. The internal `has-commit-heading` core command
is read-only; the existing append/insert write primitives are unchanged.
Historical successful legacy process exits with acknowledged input
are terminal process evidence only, never saved-note proof or MCP acceptance.
Without a user default, unmapped projects refuse capture but do not block ordinary
prompts or shell work. Missing configuration and runtime failures emit a warning;
they never authorize an unsafe capture write, invoke legacy fallback or claim a
successful save. Existing pending captures remain recoverable. Routine note, session,
daily and commit paths use MCP; local scaffolding, chapter splitting, moves and
reorganization are explicitly unsupported remote-maintenance operations.

Release publication, installed-host execution, interrupted-write recovery,
writer activation and client migration remain separate acceptance gates in
[#254](https://github.com/nhangen/claude-obsidian-plugin/issues/254).

#### Capture a commit from another repository

A Claude session captures commits in its own project automatically. For a commit
in another repository, hook guidance at session start and on each prompt prints
this command with the setup and session filled in:

```bash
python3 scripts/lib/capture-owner.py add-commit --home <capture-setup> \
  --session <session-key> --repo <repository-root> --commit <full-hash> \
  [--path <vault-note.md>]
```

The agent that made the commit runs it, or a subagent reports the repository root
and full hash to the main agent. The command returns the `daily_append`
arguments; the agent adds context and saves from the session's project folder.

Before it calls the client, the command holds the shared admission lock and
refuses unless ownership is `mcp` and `stable` and the setup is registered. It
checks the requested repository root, its shared Git directory, and all
registered worktree roots against paths configured with `--exclude-project`.
If one of those locations is inside an excluded folder, or contains one, the
whole commit record is withheld. Update or remove the configured exclusion to
resume capture. If you move the folder, update the exclusion to its new location.
The command also checks Git directory pointers above excluded paths when
Git lists a separate metadata directory for the primary checkout. A linked
checkout is also refused when Git reports only the shared Git directory for
its non-bare primary checkout.
The client checks that a lock descriptor is open, which stops accidental direct
calls; it isn't a security boundary against the agent. The command needs a client
release that has `add-commit`, and hook guidance offers it only with such a
client. Codex and directory-only setups don't offer it. Nothing detects these
commits automatically.

Before you move setups back to an older client, save or skip open entries. An
older client doesn't read them.

#### Move capture setups to a newer client

A capture setup is tied to one installed client release. After installing a newer
client, `rebind` moves every setup that capture ownership uses, including its
workspace setups and Codex activation records. It does not require a drain, and
it does not edit or delete capture records.

```bash
python3 scripts/lib/capture-owner.py rebind --bundle <installed-release-directory> \
  --release-sha256 <sha256-of-its-release.json>          # preview
python3 scripts/lib/capture-owner.py rebind --bundle <installed-release-directory> \
  --release-sha256 <sha256-of-its-release.json> --apply
```

`rebind` authenticates the release first. With `--apply`, it holds the exclusive
admission lock, saves the original files under
`capture-ownership/rebind-backups/`, changes only the release fields, and checks
each changed setup with the new client. If a check fails or the command is
interrupted, it restores every file. If any file can't be restored, the error
names it and the backup directory. Preview works while captures are running.
`rebind` is refused while a handoff or a Codex activation is `draining`. Codex
command tickets issued before a rebind are refused afterward.

If the process is killed outright, run the same command again to finish. That
run backs up only the files it still changes, so the original files are in the
oldest `rebind-backups/` directory from the attempt
([#299](https://github.com/nhangen/claude-obsidian-plugin/issues/299)).

`rebind` checks that setups load, not that the new client accepts every saved
record, and it does not check that an older client can read records the newer
one writes.

### Legacy local workflow

- A **Stop hook** runs at session end; if the session is significant, a background `claude --print` summarizer writes a structured note to your vault.
- Session capture infers `session_intent`, `capture_action`, and `research_state_change` with confidence scores and evidence bullets, so routing can distinguish execution, research, planning, operations, reflection, scratch work, and claim/evidence changes that should land in the Research Substrate.
- In Claude Code, a **PreToolUse/PostToolUse hook pair** on `Bash` notices when a `git commit` actually moved `HEAD` and appends goal / investigation / decision / loose-ends bullets to a per-repo daily file.
- In Codex, the installed **`commit-capture` skill** runs after a successful commit, obtains the same sanitized record through `commit-meta.sh`, and appends through the same keeper primitive. Current Codex CLI sessions do not deliver this plugin's bundled hooks, so the skill is instruction-driven rather than hook-driven.
- **Slash commands** (skills) cover the manual paths: save, find, recall, daily, new, bookmark, setup.
- **Routing** is driven by `obsidian.local.md` — a vault path and a keyword-based domain taxonomy you edit directly.

## Skills

| Command | Purpose |
|---|---|
| `/obsidian:setup` | First-run wizard. Writes `obsidian.local.md` with vault path, domains, routing. |
| `/obsidian:save [topic]` | Save the current session. Optional topic hint overrides auto-routing. |
| `/obsidian:find <query>` | Search the vault by keyword, tag, or topic. |
| `/obsidian:new <title>` | Create a new note or project folder. |
| `/obsidian:daily [content]` | Open or append to today's daily note. |
| `/obsidian:bookmark [label]` | Mark a chapter boundary; saved as a separate note at session end. |
| `/obsidian:recall <query>` | Cross-search vault, git history, GitHub PRs, and claude-mem. |
| `/obsidian:ask` | Ask the vault librarian — index-grounded answers with citations, or file new info without back-and-forth. |
| _(trigger-only, no slash command)_ | `reorganize` — analyzes and reorganizes the vault or a project folder via the `vault-organizer` subagent; proposes a plan and waits for approval before moving anything. Triggers on phrases like "reorganize my vault", "clean up obsidian". |

### Vault Librarian

`/obsidian:ask` reads the ownership-aware skill from its physical file. MCP
ownership uses remote reads and guarded MCP writes without a client-side vault;
disabled or draining ownership stops local work. Only stable legacy ownership
dispatches the `vault-librarian` subagent. It answers legacy queries by
routing to the relevant domain folder, refreshing that slice's `INDEX.md`
on-demand (two-stage: file mtime narrows candidates, a stored `size:sha256`
content hash confirms real changes — so a Syncthing mtime-bump doesn't trigger
re-indexing), then reading only the indexed notes and citing them with a
confidence level. It reports indexing gaps rather than answering from a partial
slice, and falls back to the `find` skill for raw-text search when the index
misses.

Legacy librarian INDEX reconciliation uses `scripts/vault-index-apply`, which
holds the same admission lease as other client writes. The raw INDEX library is
an internal authoritative-server/maintenance primitive, not a client write entry
point. Existing maintenance writers still require coordinated retirement during
migration; this host-local guard is not a distributed fence.

For inserts it routes new notes through the taxonomy, dedups against existing
notes, writes via the matching `Templates/` file, and appends a link to the
right INDEX — deferring genuine unknowns to `[ask]` markers in `Pending.md`
instead of interrupting you.

Per-INDEX machine state (content hashes + last-reconciled timestamp) lives in a
hidden `.<index>.state` sidecar file beside each `INDEX.md`, so the human-
readable index is only ever appended to, never rewritten.

### keeper-save (agent-facing write)

`keeper-save` is the structured write entry point for **agents and sub-skills**.
Humans use `/obsidian:ask`; agents that need to persist a note programmatically
use this skill instead.

Payload format — a temp file with header lines then a `---` separator:

```
title: <required>
folder_hint: <optional — target folder path>
type: <optional — finding, decision, observation, …>
links: <optional — comma-separated wikilink targets>
---
<body — required>
```

The skill validates the payload (title + body required), then writes through
the local `keeper` CLI with no subagent: an APPEND, or an INSERT with
`resolved: true` (the caller already supplied the exact `target`). Only an
unresolved INSERT dispatches the `vault-librarian`, which owns routing, dedup,
and template selection. A keeper-saved note is identical to a librarian-filed
one. Callers that already have the body and target should not dispatch the
librarian directly.

**Opt-in by design.** Calling `keeper-save` with a resolved target writes
directly; only unresolved routing reaches the librarian. `create-note`, `daily-note`,
and `save-conversation` have been migrated to route their writes through
`keeper-save` (v1.11.0–1.13.0); any other writer not yet migrated is unchanged
until it opts in.

## vaultkeeper watcher

The plugin includes a two-layer background maintenance system that keeps the vault accurate without LLM overhead on every tick.

### Two-layer model

**Layer 1 — deterministic substrate tick** (`scripts/vaultkeeper-tick.sh`): a pure-bash script that runs on cron (Linux) or launchd (macOS), namespaced `com.nhangen.obsidian-vaultkeeper`. It validates frontmatter against the required keys, scans for unfiled notes, open `[ask]` markers, and promotable clusters, then surfaces candidates into `Librarian.md` and appends only genuinely-new items to `Pending.md`. No LLM involved. It touches the CEO vault only through the transition monitor described under Transition monitoring below.

**Layer 2 — on-demand agent** (`/obsidian:ask`): the `vault-librarian` subagent answers queries and acts on the pre-computed candidate lists from Layer 1, only spinning up an LLM when a human query needs it.

### Machine-owned Librarian.md

`Librarian.md` is written exclusively by the keeper tick. Manual edits do not persist — the next tick overwrites it atomically. Read it as a live dashboard; don't edit it.

### Activation choices

New setup asks once for independent `auto_save` and `keeper_autostart` choices
and persists both; each defaults to `false`. With both enabled, the session-end
hook can seed the schema and bootstrap the selected maintenance scheduler. With
autosave enabled and the scheduler disabled, only session capture runs. With
both disabled, session capture is manual and setup installs no scheduler.

When the scheduler is selected but autosave is disabled, the hook exits before
bootstrap: install explicitly after persisting the config. Run the following
only on a host with the local vault or server-side vault mount. MCP-only clients
skip local vault/watcher setup and use the thin-client connection instructions
in [the MCP server guide](packages/mcp-server/README.md).

For a selected scheduler, from the installed plugin environment:

```bash
set -euo pipefail
: "${CLAUDE_PLUGIN_ROOT:?plugin root required}"
. "${CLAUDE_PLUGIN_ROOT}/scripts/lib/resolve-config.sh"
CONFIG="$(resolve_obsidian_config "$CLAUDE_PLUGIN_ROOT")" || exit 1
VAULT="$(OBSIDIAN_LOCAL_MD="$CONFIG" obsidian_config_value vault_path)" || exit 1
[ -n "$VAULT" ] && [ -d "$VAULT" ] || exit 1
SELECTED="$(OBSIDIAN_LOCAL_MD="$CONFIG" obsidian_config_value keeper_autostart)" || exit 1
[ "$SELECTED" = true ] || exit 1
case "$(uname -s)" in
  Darwin)
    : "${HOME:?HOME required for launchd installation}"
    mkdir -p "$HOME/Library/LaunchAgents"
    ;;
esac
bash "${CLAUDE_PLUGIN_ROOT}/scripts/install-watcher.sh" install \
  "${CLAUDE_PLUGIN_ROOT}/scripts/vaultkeeper-tick.sh" 900
```

Either way the keeper registers under the `com.nhangen.obsidian-vaultkeeper` namespace — visible in `crontab -l` (Linux) or `launchctl list | grep obsidian-vaultkeeper` (macOS) for audits.

For multiple vault hosts, configure `keeper_host_priority` with the same ordered
list of their actual host identifiers in every host's config before activation.
Existing missing-key runtime behavior remains unchanged; these new setup choices
do not migrate live configs or disable an installed scheduler.

### Quarantine resolution and frontmatter backfill

- **Quarantine resolution** (`scripts/vaultkeeper-resolve-quarantine.sh`): inspect, diff, merge, or discard sync conflict copies isolated in `.vaultkeeper-quarantine/`:
  - `scripts/vaultkeeper-resolve-quarantine.sh list`
  - `scripts/vaultkeeper-resolve-quarantine.sh diff <conflict-file>`
  - `scripts/vaultkeeper-resolve-quarantine.sh merge <conflict-file>` (reconciles checkboxes into `Pending.md`)
  - `scripts/vaultkeeper-resolve-quarantine.sh discard <conflict-file>`
- **Frontmatter backfill** (`scripts/vaultkeeper-backfill-frontmatter.sh`): safely backfills missing `tags` in bounded batches (default 50) without touching note bodies or modification timestamps:
  - `scripts/vaultkeeper-backfill-frontmatter.sh --dry-run` (default preview)
  - `scripts/vaultkeeper-backfill-frontmatter.sh --apply --limit 50`
- **Transition monitoring**: the keeper tracks metric transitions across ticks. If `$VAULT/CEO/alerts/` exists, it updates `CEO/alerts/vaultkeeper-quarantine.md` and `CEO/alerts/vaultkeeper-gaps.md`, escalating new actionable transitions to `CEO/inbox.md`. Ticks with no changes post nothing.

### Scoped writes

The keeper writes only within the configured Obsidian vault (`vault_path` from `obsidian.local.md`). It never touches external paths or unsanctioned stores.

## Hooks

| Event | Script | Behavior |
|---|---|---|
| `SessionStart` | `scripts/config-doctor.sh` | If the plugin is installed but unconfigured on this host (no `obsidian.local.md`) while a synced vault is detectable, surfaces an advisory so the agent can offer `/obsidian:setup`. Silent once configured, and silent on hosts with no vault. Advisory only — a hook can't prompt. |
| `Stop` | `scripts/session-save.sh` | Auto-saves significant sessions via background `claude --print` summarizer. Skips trivial sessions. |
| `PreToolUse` (Bash) | `scripts/commit-capture-pre.sh` | For a Bash call that is about to run `git commit`, records the target repo's current `HEAD` (and the repo the command named, which may not exist yet). Writes nothing else, and always exits 0 — a PreToolUse hook that fails would block the command. |
| `PostToolUse` (Bash) | `scripts/commit-capture.sh` | If `HEAD` moved during the call and git says the move was a commit of ours, emits the sanitized commit record that the matching skill appends to the routed vault note. `gh pr merge` gets its own path (#308): the merge commit is born on GitHub's side, so the hook reads `gh pr view` instead — state, merge sha, title, files, base branch — and captures only when the PR is MERGED and merged by the gh account on this machine (a queued or foreign merge is reported, never guessed). It never consults the reflog or local HEAD, so the provenance rule that wire-arrived commits are not captured (#72) stays intact. |

Both hooks are gated — they inspect the Bash command first and exit silently for non-commit calls, so they don't interrupt normal tool flow.

The optional `scripts/install-git-hook.sh` installer adds a non-blocking native
`post-commit` hook for clients that do not expose the Claude hook pair. Its scope
is the resolved hooks directory, so every repository or worktree using that same
directory runs the installed hook:

- A local install with no custom `core.hooksPath` writes to the repository's
  common Git hooks directory and therefore affects the main worktree and every
  linked worktree.
- A repository-local custom `core.hooksPath` is shared by its linked worktrees.
  A worktree-scoped override affects only worktrees resolving to that path.
- A global install writes to the existing global `core.hooksPath`, or sets it to
  `~/.config/git/hooks` when unset. It affects every repository and worktree
  without a local or worktree override. A shared custom global directory may
  therefore have a system-wide blast radius for that user.

Existing hooks in the resolved directory are preserved and chained.
The installer copies the metadata and keeper helpers to a stable user data
directory, so the hook is not tied to a versioned plugin-cache checkout. Use
`uninstall` to remove only the managed hook and restore installer-owned global
configuration; pre-existing hook configuration is left unchanged. Capture
failures are reported on stderr while the commit remains successful.

**The two halves are one mechanism: register both or neither.** Whether a commit landed is decided by comparing `HEAD` before the call against `HEAD` after — the only signal that distinguishes a commit from a `git commit` that was rejected, aborted, short-circuited by `false &&`, or had nothing to commit. A tip that moved is necessary but not sufficient, so the post-hook also asks git *what* the move was: the old tip (or its parent, for an amend) has to be reachable from the new one, and the new commit's committer has to be you — a `git pull` that fast-forwards in front of a failed commit leaves someone else's commit at the tip.

With only the PostToolUse half wired up there is no "before". The hook says so, alongside every other reason a commit went uncaptured. Everything it says — the record and every diagnostic — is delivered as `hookSpecificOutput.additionalContext`, which is the only channel a PostToolUse hook has on exit 0: bare stdout goes to the debug log rather than the transcript. Only a line beginning `obsidian-commit-capture: hash=` is a record.

## Examples

```
/obsidian:setup
/obsidian:save hubspot v3 migration
/obsidian:find "tax reverse charge"
/obsidian:recall "what did we decide about the refresh token race?"
/obsidian:daily Pushed PR #6955, waiting on review
```

After a `git commit`:

```
Captured a1b2c3d → Projects/Development/sessions/2026-05-12-example-project.md
```

## Install

```bash
claude plugin install nhangen/obsidian
/obsidian:setup
```

The local setup wizard prompts for vault path, domains, keywords, daily/inbox
paths, and independent autosave/scheduler choices, then writes
`obsidian.local.md` to the stable config location (see below). MCP-only clients
use [the MCP server guide](packages/mcp-server/README.md) instead.

For Codex:

```bash
codex plugin marketplace add nhangen/claude-obsidian-plugin
codex plugin add obsidian@nhangen-codex-plugins
```

The two marketplaces share one plugin version. CI generates and tests the package
projection on PRs. On a successful push to `master`, it automatically syncs the
shared helper copies and advances the marketplace version when tracked plugin
sources change, including Claude hooks and package files. The Claude and Codex
hook definitions remain host-specific.

To pre-generate the same changes locally, stage new source files, then run
`python3 scripts/sync-plugin-packages.py`. This updates repository files only.
To pick up the result on a machine, refresh the marketplace and install the
updated plugin with the Codex CLI, then verify it from a fresh chat.

```bash
codex plugin marketplace upgrade nhangen-codex-plugins
codex plugin add obsidian@nhangen-codex-plugins
```


Start a new session and use the packaged `setup` skill for verified runtime and
connection setup. Bundled stdio servers use canonical `obsidian` and
`obsidian-write` names and an explicit user-wide nonsecret connection record;
existing global registrations and disabled/tool-approval policy take precedence.
Connection setup previews by default and never activates capture or trusts hooks.
Native capture activation is a separate explicit operation;
the hooks are dormant before it, and ordinary work does not require workspace
enrollment. See [the Codex package](packages/codex/README.md) for capability,
trust and ownership requirements. Legacy local commit capture still requires
the stable `vault_path` configuration described below.

## Configuration

`obsidian.local.md` is machine-specific and gitignored. It is resolved in a **version-independent** way so plugin updates never strand it — readers check, in order:

1. `$OBSIDIAN_LOCAL_MD` (explicit override)
2. `${XDG_CONFIG_HOME:-$HOME/.config}/claude-obsidian/obsidian.local.md` — **the canonical home; setup writes here**
3. `${CLAUDE_PLUGIN_ROOT}/obsidian.local.md` (legacy fallback for older installs)

`scripts/lib/resolve-config.sh` implements this; run it directly to print the resolved path (`--stable` prints the canonical location). Generate the config with `/obsidian:setup`, or copy the example to the stable path:

```bash
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/claude-obsidian"
cp obsidian.local.md.example "${XDG_CONFIG_HOME:-$HOME/.config}/claude-obsidian/obsidian.local.md"
```

Key frontmatter fields:

```yaml
vault_path: /absolute/path/to/your/vault
vault_name: Obsidian          # must match the vault name in the Obsidian app
daily_path: Daily/            # relative to vault root
auto_save: false              # opt in to automatic session capture
capture_transport: legacy     # automatic-capture writer gate: legacy | disabled
summary_model: claude-haiku-5-5
summary_effort: low
keeper_autostart: false       # independent opt-in to scheduler bootstrap
auto_open: false              # open note in GUI after writing (opt-in)
strict_domains: true          # refuse to create folders outside the taxonomy
moc_promotion: true           # promote recurring topics to Maps of Content
intent_high_score: 0.70       # high-confidence intent/action threshold
intent_margin: 0.15           # required margin over the next plausible intent/action
capture_high_score: 0.70      # high-confidence durable-capture threshold
```

The body of `obsidian.local.md` defines two things the skills read directly:

- **`## Project Taxonomy`** — table mapping each domain to a vault path. This is the canonical allow-list; with `strict_domains: true`, saves to any other top-level folder are refused.
- **`## Routing Rules`** — plain-English keyword lists that decide which domain a session or note belongs to. Ambiguous content falls back to `Inbox/` with a `#needs-filing` tag.
- **Session intent inference** — capture now records `session_intent`, `capture_action`, confidence scores, and evidence bullets. Folder routing still uses the taxonomy; intent decides whether the session is execution, research, planning, reflection, operations, or scratch, and whether it warrants no capture, daily-only capture, a project note, a research-substrate update, or a decision record.
- **Research substrate contract** — capture records `research_state_change` and `substrate_object`. Resolve research objects only from the configured taxonomy/routing rules and validate the destination. Without a research destination, retain the findings and actual state change in the ordinary project or configured daily note, leave `substrate_object` empty, and use `project_note` or `daily_only` instead of `substrate_update`. Missing research routing never invents a folder or blocks ordinary capture.

Per-repo commit-capture overrides go in the same file under a `## Commit Capture Overrides` section.

### Autosave: authentication and secret redaction

Version 1.24.1 preserves pending summary evidence and reports incomplete coverage,
and routes fully specified filing directly through the keeper. Version 1.24.0 added
a local activity gate before automatic summaries. Bounded input, duplicate protection, session persistence
and explicit model/usage accounting remain in place.

- **Autosave input.** The background worker extracts user requests, assistant text and final tool-result text, excluding API-request records, progress events, tool schemas, thinking and tool-call arguments. Repeated message/tool identities are deduplicated. A native `isCompactSummary` checkpoint supplies the previous summary plus the following conversation delta; otherwise extraction uses a bounded conversation scan. Automatic Stop capture additionally selects pending activity since the last successful checkpoint; failed attempts do not acknowledge pending content.
- **Bounds and coverage.** Model stdin is at most 65,536 UTF-8 bytes including metadata, with up to 128 recent events and 8,192 bytes of text per event (head and tail, including an omission marker). Records over 1 MiB are omitted. Full selected credential values are redacted before clipping. The model receives omission counts, and every saved note includes deterministic input coverage metadata even if the model omits the warning. Filtered instrumentation and duplicates are counted separately from lost or clipped conversation. These limits can omit an earlier decision; `context_incomplete` exposes that limitation.
- **Usage measurement.** `source_bytes` and `payload_bytes` measure transcript bytes and model-stdin bytes, excluding the system prompt. They are not estimated tokens, actual model token counters or billed consumption. Offline fixtures use a fake model executable and incur no provider usage. Review models, manual capture and commit capture use their existing paths.
- **Authentication.** The autosave summarizer runs a nested `claude --print`. With `ANTHROPIC_API_KEY` set it uses `--bare`; without one (login or subscription auth) it uses `--disable-slash-commands --tools "" --strict-mcp-config --setting-sources ""` instead, because `--bare` accepts only an API key and would fail with "Not logged in". The login path disables built-in tools and MCP server discovery separately and uses normal CLI session persistence so its conversations remain available for usage investigation.
- **Recursion guard.** The nested session runs with `OBSIDIAN_SUMMARIZING=1`, and `session-save.sh` exits immediately when it is set, so the summarizer never autosaves itself.
- **Duplicate launches.** The shared capture worker claims a source session and meaningful transcript boundary before starting the summarizer. Paired hooks and repeated Stops at the same boundary share that claim; appended hook/progress records do not create a new boundary. Prefer the plugin's single Stop registration. Remove a redundant user-level registration only after confirming it delegates to this plugin; old copied hooks that bypass the shared worker cannot be deduplicated by it.
- **Local activity gate.** Before any automatic summary call, a script examines bounded, redacted conversation text and, when the hook supplies `cwd`, read-only Git HEAD, status and staged/unstaged numstat. It never runs a model to decide whether a model is needed. Defaults are `summary_min_messages: 3` new user/assistant text events of at least 80 characters and `summary_interval_secs: 900` between attempts. Changed Git metadata plus at least one such event can qualify earlier than the message threshold, but does not bypass the interval. Research qualifies without Git. These length thresholds are heuristics, not semantic judgment; short important decisions need explicit capture. Missing or unavailable Git does not block research. An unchanged dirty tree does not repeatedly qualify on its own.
- **Carry-forward evidence.** Eligible automatic captures send the existing bounded, redacted conversation extraction (no second reduction), limited to events not yet summarized, plus bounded read-only Git metadata. Events over 8,192 bytes are split into consecutive parts instead of clipped; only an event over 32,768 bytes is head/tail clipped. When input exceeds the byte budget, the oldest pending events are sent and the rest stay pending for the next capture. State stores only the hashes of events the model actually received (a SKIP counts as received; a failed call acknowledges nothing), so omitted evidence is never marked summarized. The note's coverage footer reports original transcript `source_bytes`, `payload_bytes`, `pending_events`, `sent_events` and `retained_events`, and sets `context_incomplete` whenever anything was omitted, clipped or retained. After upgrading, only events that the old digest clipped (over 8,192 bytes) hash differently and are sent once more. Forced and retry captures send the whole bounded conversation without the pending filter and, when over budget, drop the oldest events; they still acknowledge only what was sent. Git metadata does not prove authorship, successful tests or a merge, and the Git row says so. State stores hashes, counts and timestamps, not conversation text; a transient redacted Git context file exists only while the summarizer runs. A per-session lock serializes different boundaries too; the child inherits it across a supervisor crash.
- **Checkpoint fidelity.** Injected skill instructions are excluded from summary evidence while their `ARGUMENTS` are retained. The summarizer is instructed to distinguish observed completion from planned workflow stages. Coverage describes the current checkpoint, not full-session completeness; `excluded_records` includes filtered non-content records and does not itself prove lost decisions. Prompt/fixture checks do not guarantee model factual accuracy.
- **One automatic record per session/day.** When a source transcript is supplied, the first successful save pins a canonical note and later checkpoints append chronologically to that note, even if the model changes its slug or folder. Boundary hashes prevent retry duplicates. Private pointers under `${XDG_STATE_HOME:-$HOME/.local/state}/claude-obsidian/summary-notes/` are scoped to the vault, canonical transcript path and local day; retain them across upgrades. Pointers untouched for 30 days are pruned on the next checkpoint. Keeper remains the writer, and failed/partial saves leave activity pending. Existing notes and explicit manual saves are not automatically moved, consolidated or linked into this record. Direct summarizer calls without source identity retain the previous insert-only behavior.
- **Capture frequency.** `summary_capture: stop` remains the default, now subject to the local activity gate. To capture once at a pipeline completion or an explicit chapter boundary, set `summary_capture: explicit` and have the coordinator invoke the command below at that point. Stop events alone do not establish pipeline completion. Unknown or empty mode values skip capture with a diagnostic. Manual save skills and commit capture are unchanged.

  ```bash
  printf '%s\n' '{"session_id":"SOURCE_SESSION_ID","transcript_path":"/absolute/path/to/source.jsonl"}' |
    bash "${CLAUDE_PLUGIN_ROOT}/scripts/session-save.sh" --capture
  ```

  `--capture` bypasses the activity threshold/cooldown and retains the normal bounded conversation input; it deliberately requests a capture even with `auto_save: false`; it does not bootstrap the maintenance scheduler when autosave is disabled. With `summary_capture: explicit`, ordinary Stops do not launch a summarizer or bootstrap the scheduler through this hook. Install a selected scheduler explicitly using the activation instructions above.
- **Writer transport gate.** `capture_transport` decides who owns automatic session capture, so the legacy direct-vault writer can be retired without uninstalling anything: `legacy` (the default only when the key is absent) keeps the hook's own summarizer, `disabled` turns automatic capture OFF — a Stop then reports the shutdown on stderr and exits before any state is touched, so nothing is queued or lost and the keeper scheduler bootstrap stays un-armed. Unknown or configured-empty (including quoted `""`) values skip capture — explicitly so, even with `--capture`/`--retry` — with a diagnostic naming the value and never fall back to writing. Explicit `--capture`/`--retry` still honor the legacy summarizer while the MCP client migration ([#254](https://github.com/nhangen/claude-obsidian-plugin/issues/254)) is in progress, which keeps the handoff reversible; manual save skills, commit capture and the keeper CLI are unchanged.
- **Launch records and retry.** Private records live under `${XDG_STATE_HOME:-$HOME/.local/state}/claude-obsidian/session-capture/<source-hash>/`. Source identity uses the supplied session ID, or the canonical transcript path when absent, scoped to the vault. `boundaries/*.json` records the boundary hash, invocation ID, attempt, worker PID, raw snapshot bytes and summarizer-process exit status; `last-event.json` also records duplicate suppression and `deferred_activity`, `deferred_interval` or `activity_error`. `activity.json` stores successful-content fingerprints and the last-attempt timestamp. Invalid thresholds/state fail closed before inference; deferred content stays eligible for a later Stop. A successful `SKIP` acknowledges the inspected boundary. No timer or final-session flush is scheduled: a short session or activity after the last checkpoint may require `--capture`. Restart existing sessions after upgrading hook code. Directories are private and records use mode `0600`. These records contain no transcript, prompt, raw session ID or provider error text. `provider_success` and `usage` remain `null`: process success is neither a provider receipt nor proof a note was saved. Bytes are not tokens.

  The hook initializes and checks its state directories before background dispatch. If initialization fails before a receipt can exist, it skips capture and emits a fixed diagnostic naming the state environment settings to check, without transcript content, provider errors or exception details. Background capture still detaches from the hook's output pipes.

  A failed or interrupted boundary is held for inspection rather than automatically spending again on each Stop. Retry that same source payload with `--retry` in place of `--capture` after inspecting its receipt. A live child retains the lock if its supervisor dies; once no process owns the claim, an unfinished receipt becomes `interrupted`. Retry is explicit because an interrupted process may already have reached the provider or keeper. Successful boundaries remain deduplicated even with `--retry`. Keep this host-local state across plugin updates; deleting it removes the deduplication history. Structured provider usage and model selection are tracked separately in [#214](https://github.com/nhangen/claude-obsidian-plugin/issues/214); bounded summary input is tracked in [#213](https://github.com/nhangen/claude-obsidian-plugin/issues/213).
- **Redaction.** Before the transcript reaches the summarizer, `scripts/lib/redact-secrets.sh` replaces PEM private keys, JSON credential fields (`key`, `token`, `password`, `clientId`, ...), provider tokens (GitLab, GitHub, Slack, AWS, `sk-`), JWTs, bearer headers, and `*_TOKEN` / `*_SECRET` / `PASSWORD` assignments with `[REDACTED]`. JSON string values are decoded before matching quoted assignments (including spaces, escaped quotes and multiline values) or bearer whitespace. It is pattern-based, so it does not catch every possible secret, and it fails closed: if it errors, that save is skipped.

## Architecture

```
.claude-plugin/plugin.json    Plugin manifest
commands/*.md                 Slash command entry points
skills/*/SKILL.md             Skill logic (save, find, recall, setup, …)
hooks/hooks.json              Stop + Pre/PostToolUse hook registration
packages/codex/               Codex bundled MCP, setup, guarded legacy capture and dormant native hooks
scripts/                      Hook executables (commit-capture, session-save, …)
scripts/lib/commit-capture-parse.sh Payload decoding + repo resolution shared by the commit-capture hook pair
scripts/lib/resolve-config.sh Version-independent config-path resolver
scripts/lib/allowlist-validate.sh Frontmatter/path allowlist validation shared by writers
scripts/lib/dedup-scan.sh     Shared dedup-against-existing-notes scan
scripts/lib/keeper-save-payload.sh Payload parsing/validation for keeper-save
scripts/lib/vault-index.sh    Shared INDEX.md read/refresh helpers
scripts/lib/moc-promote.sh    Retargets inbound wikilinks when an MOC promotion moves notes
scripts/keeper                CLI entry point for keeper insert/append operations
scripts/commit-meta.sh        Emits one capture record for an existing commit, for harnesses with no hook
agents/                       Subagents (vault-organizer for /obsidian reorganize paths)
integrations/                 Cursor fallback and Codex manual commit-capture documentation
obsidian.local.md.example     Config template (real config lives at the stable path, gitignored)
```

Claude Code supplies `${CLAUDE_PLUGIN_ROOT}`. The Codex skill resolves its bundled helpers relative to its installed `SKILL.md`; neither integration searches versioned cache paths. User config is resolved separately by `scripts/lib/resolve-config.sh` (stable path first, plugin root as legacy fallback), so updating the plugin never strands the config.

## MCP connection and advanced runtime setup

The bundled Codex setup skill pins the public runtime to `client-v0.3.10`.

For a shared remote server, run `/obsidian:setup` and select remote MCP. The
wizard reuses the verified public client and registers separate read/write tools
and scoped routine-write permissions. It needs no local vault or llm-tools.
For local vaults, `scripts/setup-mcp.py` supports zero-install local setup using
`--vault <path>` (with optional `--daily-path` and `--repo-root`), registering
the bundled standalone stdio server launcher (`bin/obsidian-mcp-server`) with
read and write (`MCP_STDIO_PROFILE=write`) profiles. It needs a public client
that ships that launcher, and no credentials; on a host that already has remote registrations it
refuses until you remove or migrate them.
`scripts/setup-mcp.py` previews by default; `--apply` preserves unrelated settings
and refuses existing differing registrations. In remote mode, credentials stay in
the host environment or private token files, not in the generated config. Reconnect and
verify a real read after setup. This does not migrate automatic capture or make
the plugin's local-vault commands remotely compatible; that remains tracked in
[#254](https://github.com/nhangen/claude-obsidian-plugin/issues/254).

Obsidian MCP can be used completely independently of the Claude plugin, local vault mounts, or private harnesses. Any compatible Model Context Protocol (MCP) host can connect directly.

### Packages & Distribution

- **`packages/mcp-server`**: Stdio and Streamable HTTP MCP server exposing notes discovery (`obsidian_find_notes`), published resources (`obsidian://*`), repository commit metadata (`obsidian_commit_meta`), and guarded writes (`obsidian_keeper_save`, `obsidian_daily_append`).
- **`packages/client`**: Standalone client bundle containing:
  - Separate read (`bin/obsidian-mcp-read`) and write (`bin/obsidian-mcp-write`) Streamable HTTP launchers with preauthenticated sessions and credential provider isolation (`env`, `file`, or `keychain`).
  - Safe, local git commit metadata producer (`bin/obsidian-mcp-commit-event`) that sanitizes repository identity and strips remote credentials before emission.
  - Native capture orchestration (`bin/obsidian-mcp-native`) for host profiles.
  - Managed client installer (`bin/obsidian-mcp-client-install`) with cryptographic release verification, atomic transitions, disable/enable, and rollback.

### Advanced runtime packaging and installation

These are low-level dependency/operator instructions, not an additional normal
plugin installation step. The public runtime is maintained in
[`nhangen/obsidian-mcp`](https://github.com/nhangen/obsidian-mcp/tree/master/packages/client);
use its verified releases for plugin setup. The retained packaging recipe below
is for development and compatibility work, not the public release pipeline.

To pack and install the standalone client from public source:

```bash
# 1. Pack the client bundle
python3 scripts/pack-obsidian-mcp-client.py --output /path/to/client-bundle

# 2. Install the bundle with verified release digest
python3 /path/to/client-bundle/bin/obsidian-mcp-client-install \
  --bundle /path/to/client-bundle \
  --release-sha256 <digest-printed-by-packer> \
  --prefix ~/.local/share/obsidian-mcp-client
```

Managed releases are immutable and tracked under `<prefix>/releases/<release-id>`. Use `--disable`, `--enable`, or `--rollback` to manage lifecycle safely.

### Supported Host Projections

Detailed integration guides and copyable skill projections are provided under `integrations/`:

- **Claude Code** (`integrations/claude/`): Connect via stdio or remote Streamable HTTP launchers. Scoped host authorization is configured via `permissions.allow = ["mcp__obsidian-write__*"]`. See [`integrations/claude/README.md`](integrations/claude/README.md).
- **OpenAI Codex** (`integrations/codex/`): Supports native automated session and commit capture via `obsidian-mcp-native create` in an isolated profile, rewriting git commits through an isolated executor that verifies actual reflog transitions and delivers pending commit events to MCP. Alternatively, supports manual skill capture via the packaged `commit-capture` skill. Scoped host authorization uses `default_tools_approval_mode = "auto" for obsidian-write`. See [`integrations/codex/README.md`](integrations/codex/README.md).
- **OpenCode** (`integrations/opencode/`): Configured in `opencode.json` / `opencode.jsonc` with `permission: { "obsidian-write_*": "allow" }`. OpenCode supports discovery, read, and guarded write tools. Automatic hook-based commit capture is explicitly not supported due to lack of lifecycle observers. See [`integrations/opencode/README.md`](integrations/opencode/README.md).
- **Cursor** (`integrations/cursor/`): Rules-based instruction flow for manual post-commit capture. See [`integrations/cursor/rules/obsidian-commit-capture.mdc`](integrations/cursor/rules/obsidian-commit-capture.mdc).

## Known Limitations

- The Stop hook requires `claude` on `PATH` for background summarization. If absent, the session save no-ops with a logged warning.
- Commit capture asks `git` about a HEAD snapshot taken before the call, so a failed or dry-run commit is not captured. A call that makes more than `OBSIDIAN_COMMIT_MAX_RECORDS` commits (20 by default) captures the oldest of them and names the full shas it skipped rather than truncating silently. Exact heading hashes make a re-run or second host idempotent. A legacy abbreviation/full-hash relation fails closed with `CONFLICT`; it is not treated as proof that the commits are equal.
- Keeper containment and atomic publication cover cooperating same-host writers using the canonical vault lock, including commit/session capture, watcher quarantine, Base, Librarian, Pending, INDEX, INDEX state, and daily backlink writes. Ownerless locks are reclaimed only after a bounded stale interval; an interrupted reclaim removes the canonical lock path before cleanup, so it cannot permanently wedge later writers. The portable shell implementation rejects symlink components and revalidates immediately before rename, but it does not claim protection from an unrelated process replacing filesystem components outside that lock.
  - The MCP stdio and Streamable HTTP transports expose `obsidian_keeper_save` and `obsidian_daily_append` behind `vault:write`; HTTP writes require authentication and an idempotency key. Keeper-save callers must provide `resolved: true` and a nonempty caller-resolved vault-relative folder, and keyless ambiguous or partial outcomes require manual verification before retry.
- Routing is keyword-based, not semantic. Intent inference records confidence and evidence, but folder placement still depends on taxonomy/routing rules; ambiguous sessions can still land in `Inbox/`.

## License

MIT

### Autosave summary model and usage

Automatic summaries use `summary_model: claude-haiku-5-5` and
`summary_effort: low`, independent of the parent session and review models.
Supported exact model overrides are `claude-haiku-5-5`, `claude-sonnet-5-5`, and
`claude-opus-5-5`; supported efforts are `low`, `medium`, and `high`. Unknown or
empty values fail before inference. Missing keys use the defaults. Quoted values
and trailing YAML comments are accepted. Requires a CLI supporting `--effort`,
JSON output, and the selected model. Unavailable models fail without a plugin retry.

Haiku 5.5 is the low-cost candidate described in the
[official model documentation](https://platform.claude.com/docs/en/models/haiku-5-5/overview).
Note usefulness and subscription allowance savings have **not** been validated;
API pricing does not establish subscription weighting. No live model evaluation
is part of the offline tests.

The subprocess overrides inherited effort, disables ordinary settings discovery,
and sets an empty fallback chain with a model allowlist plus exact returned-model
validation. Organization managed policy can supersede that allowlist; when the CLI
returns a different model, the summary is rejected and recorded as `model_mismatch`.
This check happens after the call and cannot undo provider usage. It never
retries with a pricier model.

Each invocation retains one private JSON record under
`${XDG_STATE_HOME:-$HOME/.local/state}/obsidian/summary-usage/` (directory mode 700,
files 600), outside the synced vault. Records include a local invocation UUID,
hashed source transcript path and pre-redaction content boundary, requested and
available actual model IDs, effort, selected authentication route (not verified
billing type), attempts, successful calls, completion/error code, process exit,
and dedup outcome (`skipped`, `committed_or_identical`, `conflict`, `partial`,
`state_invalid`, or `write_failed`). Keeper does not distinguish a new insert from identical recovery
in its locked success response; `committed_or_identical` preserves that uncertainty
even for concurrent writes. Direct script calls without source context have a null source
session hash. No transcript, prompt, raw source path, credentials, or provider
error text is copied into these records. CLI stderr is discarded.

Provider `modelUsage` counters take precedence over aggregate `usage`; they are
never added together. Input/output/cache-read/cache-write counters retain explicit
zeros, while absent/invalid fields remain null. `usage_status` distinguishes
`complete`, `missing`, and `malformed`, and `usage_source` identifies the source.
A successful call can have missing usage, and an errored call can have usage.
If private accounting cannot be saved, autosave fails instead of running untracked.
Inspect the local records for background failures; the Stop hook remains detached.
Local transcript persistence is a separate concern.
