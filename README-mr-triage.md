# /mr-triage — GitLab MR Thread Triage for Claude Code

A bundled installer that adds a `/mr-triage` slash command to Claude Code. It triages unresolved GitLab merge request review threads — classifying each as `MUST_FIX`, `CONSIDER`, or `WONT_FIX` with code verification and business-context awareness — and (optionally) auto-posts and resolves the no-action threads on your behalf.

## What It Does

`/mr-triage <mr-id-or-url>` walks every unresolved review thread on a GitLab MR and:

1. **Fetches** all discussions via the `gitlab-communication-server` MCP (paginated, with API fallback).
2. **Loads business context** from `.bbflow/codebase/`, `.claude/rules/`, or auto-discovered repo docs (`README.md`, `docs/**`, ADRs, editor rules) so reviewer comments can be checked against existing decisions.
3. **Verifies each claim against the actual code** — opens the file at the reviewer's line, checks whether the issue still exists or was already fixed.
4. **Classifies** every thread (first match wins):
   - `WONT_FIX(STALE_PREMISE)` — reviewer references code that no longer exists.
   - `WONT_FIX(ALREADY_FIXED)` — author replied "fixed" and the code confirms it.
   - `WONT_FIX(BUSINESS_DECISION)` — covered by a documented decision/rule.
   - `WONT_FIX(FOLLOW_UP_TASK)` — valid but out of scope.
   - `MUST_FIX(CLAIMED_BUT_NOT_IMPLEMENTED)` — author said "fixed" but code shows otherwise.
   - `MUST_FIX` — real bug, production impact.
   - `CONSIDER` — nit / improvement / conflicting context.
5. **Processes threads one at a time** — for each, offers `Implement / Discuss / Skip`, edits the file, posts a reply, and resolves the thread (with explicit user confirmation).

### Modes

| Command | Behavior |
|---|---|
| `/mr-triage <mr>` | **Interactive.** Walks threads one-by-one; you confirm every reply and resolve. |
| `/mr-triage --auto <mr>` | **Autonomous.** Auto-posts and resolves all `WONT_FIX` threads; reports `MUST_FIX`/`CONSIDER` for manual handling. |
| `/mr-triage --auto --dry-run <mr>` | **Preview.** Classifies and previews draft replies without posting anything. |

GitHub PRs are **not** supported — the installer is GitLab-only.

## Files Installed

| Path | Purpose |
|---|---|
| `~/.claude/commands/mr-triage.md` | The slash command (orchestrator). |
| `~/.claude/agents/mr-triage-fetcher.md` | Sub-agent: fetches threads, loads context, enriches with code snippets, returns JSON. |
| `~/.claude/agents/mr-triage-auto.md` | Sub-agent: autonomous classify-and-post for `--auto` mode. |
| `~/.claude/scripts/detect-mr-intent.sh` | `UserPromptSubmit` hook — proactively suggests `/mr-triage` when the prompt mentions MRs, threads, reviewers, etc. |
| `~/.claude/scripts/mr-triage-preflight.sh` | Step-0 helper: parses MR URL/ID, detects GitLab vs GitHub, checks token and context files. |
| `~/.claude/settings.json` | Hook registered under `hooks.UserPromptSubmit`. |

## Requirements

- **Claude Code** (recent version with subagent / `Agent` tool support).
- **bash** (pre-installed on macOS and Linux).
- **jq** — used by the hook, the preflight script, and the installer.
  - macOS: `brew install jq`
  - Linux (Debian/Ubuntu): `sudo apt install jq`
  - Linux (Fedora/RHEL): `sudo dnf install jq`
- **git** — preflight reads the repo remote to auto-detect `host` and `project_path`.
- **GitLab access**:
  - A `GITLAB_TOKEN` (Personal Access Token, `api` scope), AND
  - The `gitlab-communication-server` MCP server registered in your Claude Code config (recommended), or
  - The GitLab REST API as a fallback (still needs the token).

If `jq` is missing, the installer prints manual setup instructions instead of aborting.

## Installation

### Option 1 — Run directly

From the repository root:

```bash
bash mr-triage/install-mr-triage.sh
```

Add `--target claude|cursor|opencode|antigravity|all` to limit installation (default `all`). On Cursor the fetcher/auto sub-agents don't exist, so their logic is inlined into a single command; the detect hook uses Cursor's `beforeSubmitPrompt` (context injection only). On Antigravity it installs a plugin at `~/.gemini/config/plugins/mr-triage/` with the `mr-triage` skill/command, `mr-triage-fetcher` and `mr-triage-auto` subagents, and a `PreInvocation` hook.

### Option 2 — Copy to a fresh machine

1. Copy `install-mr-triage.sh` to the new machine (`scp`, USB, cloud sync, etc.).
2. Run it:

   ```bash
   bash /path/to/install-mr-triage.sh
   ```

3. Provide the external setup the installer **does not** auto-configure (see next section).
4. Restart Claude Code (or open the `/hooks` menu inside Claude Code) so the hook is loaded.

The installer is **idempotent** — running it multiple times rewrites the files but will not duplicate the hook entry in `settings.json`.

## Post-Install Setup

The installer intentionally does **not** write any tokens or MCP credentials. After running it, configure these manually on each machine:

### 1. `GITLAB_TOKEN`

Either add it to `~/.claude/settings.json` under `env`:

```json
{
  "env": {
    "GITLAB_TOKEN": "glpat-xxxxxxxxxxxxxxxxxxx"
  }
}
```

Or export it in your shell profile (`~/.zshrc` / `~/.bashrc`):

```bash
export GITLAB_TOKEN="glpat-xxxxxxxxxxxxxxxxxxx"
```

The token needs `api` scope so it can read MR discussions and post replies.

### 2. MCP server `gitlab-communication-server`

Register the server in your Claude Code MCP config (`~/.claude.json` or `~/.mcp.json`, depending on your setup). Without it, `/mr-triage` falls back to the REST API path.

### 3. Restart Claude Code

Hooks and new commands load on startup. Either restart fully, or run `/hooks` inside Claude Code to refresh.

## How It Works

1. **You ask Claude something about an MR.** The `detect-mr-intent.sh` hook scans your prompt for keywords (`merge request`, `mr-triage`, `!1234`, `balas reviewer`, `unresolved thread`, etc.) and quietly injects a system note suggesting Claude proactively use `/mr-triage`.
2. **You run `/mr-triage <mr-url>`.** The orchestrator command spawns the `mr-triage-fetcher` sub-agent.
3. **`mr-triage-fetcher`** runs `mr-triage-preflight.sh` to parse the input and check for `.bbflow/`, `.claude/rules/`, and `GITLAB_TOKEN`. It then paginates through all MR discussions via MCP, drops resolved/system threads, loads business-context docs in parallel, and returns a single JSON block describing every unresolved thread plus their surrounding code snippets.
4. **The orchestrator classifies** each thread using a 9-rule first-match-wins table that combines code evidence with business context.
5. **Interactive mode**: you handle threads one-by-one — Claude shows the verdict + a draft reply, you pick `Implement / Post / Discuss / Skip`, and only then is the reply posted and the thread resolved on GitLab.
6. **Auto mode**: the `mr-triage-auto` sub-agent posts all `WONT_FIX` replies (each tagged with a hidden marker so future runs can identify their own drafts), publishes the draft batch, resolves the threads, and reports remaining `MUST_FIX`/`CONSIDER` items for you to handle interactively.

## Usage Examples

```bash
# Interactive triage (recommended for unfamiliar MRs)
/mr-triage https://gitlab.example.com/team/project/-/merge_requests/1234
/mr-triage !1234
/mr-triage 1234

# Fully autonomous — posts and resolves all WONT_FIX threads
/mr-triage --auto !1234

# Preview only — see what --auto would do without posting
/mr-triage --auto --dry-run !1234
```

You can also just describe the task in natural language — the hook will nudge Claude to invoke `/mr-triage` for you:

> "Triage the unresolved threads on MR !1234, please."
>
> "Help me reply to the review comments on the merge request."

## Customizing the Intent Hook

The hook regex lives in `~/.claude/scripts/detect-mr-intent.sh`:

```bash
grep -qiE 'merge.{0,3}request|mr.{0,3}triage|/mr-triage|![0-9]+|...|(review|triage).{0,10}thread'
```

Edit the alternation list to add team-specific phrasing (e.g., your reviewer names, ticket prefixes). The hook is designed to fail open: if the regex doesn't match, no system note is injected and the prompt flows through unchanged.

## Troubleshooting

| Symptom | Likely Cause / Fix |
|---|---|
| `/mr-triage` not recognized | Claude Code was running during install. Restart it or open `/hooks`. |
| `GitHub is not supported` error | The MR URL or git remote points to GitHub. This installer is GitLab-only. |
| `mr_iid missing` error | Pass an MR ID or full URL: `/mr-triage 1234` or `/mr-triage https://gitlab.../merge_requests/1234`. |
| `GITLAB_TOKEN env var missing` | Set the token in `settings.json` env or export it in your shell. Re-launch Claude Code. |
| MCP transient failure | The fetcher retries 2× with backoff. If it still fails, check token validity and GitLab connectivity. |
| Hook injects suggestion when not relevant | Tighten the regex in `detect-mr-intent.sh` or remove keywords that match your normal vocabulary. |
| Auto mode posted to threads I didn't want | Use `--dry-run` next time. Replies posted by `--auto` are tagged `<!-- mr-triage-auto -->` so you can find and edit/delete them on GitLab. |
| Stale drafts piling up | Re-run `/mr-triage --auto`; Step 3 deletes its own marked drafts before creating new ones. |
| `WARNING: jq is not installed` in installer output | Install `jq` and re-run. The installer prints the exact JSON snippet to add manually if you can't. |

## Disabling

### Temporarily (current shell only)

There is no env-var kill switch — but you can simply not invoke `/mr-triage`. The hook only injects a *suggestion*; it never forces the command to run.

To stop the suggestion injections in this shell:

```bash
# Remove the hook from settings.json for this session by overriding CLAUDE_HOME, or
# just disable the regex match by editing the script temporarily.
```

### Permanently

1. Remove the hook entry from `~/.claude/settings.json` under `hooks.UserPromptSubmit[0].hooks` (the one whose `command` ends with `detect-mr-intent.sh`).
2. (Optional) Delete the installed files — see Uninstall.

## Uninstall

```bash
bash install-mr-triage.sh --uninstall --dry-run   # preview
bash install-mr-triage.sh --uninstall             # add --target to limit it to one tool
```

This removes the installed files and the `detect-mr-intent.sh` hook entry from `~/.claude/settings.json` and `~/.cursor/hooks.json` (each is backed up first; needs `jq`). Files you edited are kept and listed. Restart your AI tools afterwards.

Your `GITLAB_TOKEN` and MCP server config are untouched.

## Security Notes

- The installer **never embeds tokens**. Each machine gets its own `GITLAB_TOKEN`.
- `--auto` mode only writes to threads it can identify as MR-author-actionable; it tags every reply with the hidden marker `<!-- mr-triage-auto -->` and only deletes drafts that carry that marker, so it cannot clobber drafts from teammates or other tooling.
- `--auto` requires explicit `--auto` flag — there is no implicit autonomous mode. The default `/mr-triage` is fully interactive and asks before every post.
- The installer is idempotent and only modifies the config folders of the tools you target (`~/.claude/`, `~/.cursor/`, `~/.config/opencode/`, `~/.gemini/config/plugins/mr-triage/`). It does not touch `~/.zshrc`, `~/.bashrc`, or any project files.

## License

Personal-use utility. Modify freely.
