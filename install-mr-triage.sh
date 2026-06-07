#!/bin/bash
# Install /mr-triage command + agents + hook for Claude Code
# Usage: bash install-mr-triage.sh
# Works on any Mac/Linux machine with Claude Code installed.
# Idempotent — safe to run multiple times.

set -e

CLAUDE_DIR="$HOME/.claude"
SCRIPTS_DIR="$CLAUDE_DIR/scripts"
AGENTS_DIR="$CLAUDE_DIR/agents"
COMMANDS_DIR="$CLAUDE_DIR/commands"
SETTINGS_FILE="$CLAUDE_DIR/settings.json"

CMD_FILE="$COMMANDS_DIR/mr-triage.md"
FETCHER_FILE="$AGENTS_DIR/mr-triage-fetcher.md"
AUTO_FILE="$AGENTS_DIR/mr-triage-auto.md"
DETECT_HOOK="$SCRIPTS_DIR/detect-mr-intent.sh"
PREFLIGHT_SCRIPT="$SCRIPTS_DIR/mr-triage-preflight.sh"

echo "==> Creating directories..."
mkdir -p "$SCRIPTS_DIR" "$AGENTS_DIR" "$COMMANDS_DIR"

# ----------------------------------------------------------------------
# 1. /mr-triage command
# ----------------------------------------------------------------------
echo "==> Writing $CMD_FILE..."
cat > "$CMD_FILE" << 'MRTRIAGE_CMD_EOF'
---
name: mr-triage
description: Triage unresolved MR threads — classify MUST_FIX, CONSIDER, WONT_FIX with code verification and business context
category: workflow
complexity: high
usage: /mr-triage [mr-id-or-url]
mcp-servers: [gitlab-communication-server]
personas: [code-reviewer, tech-lead]
---

# /mr-triage

## Constraints
- Platform: GITLAB only. GitHub is not supported — abort if a GitHub URL is given.
- Replies: English only.
- Reply-and-resolve are coupled: every posted reply also resolves the thread in the same action. There is no "post only without resolving" option (intra-thread follow-up is rare in this team; reviewers can re-open on GitLab if needed).
- Thread resolution: only after explicit user confirmation. The reply confirmation IS the resolve confirmation.
- Exclude MR author's own comments from reviewer thread set, *unless* the author started a thread with a question (handled by fetcher).
- All MCP write calls retry up to 2× with 1s/3s backoff on transient errors.

## Dispatch Table
| Method | Post Reply (Step 4) | Resolve (Step 4) |
|---|---|---|
| GITLAB/MCP | `create_draft_note(project_id, mr_iid, discussion_id, body)` then `bulk_publish_draft_notes` | `resolve_merge_request_thread(project_id, mr_iid, discussion_id, resolved=true)` |
| GITLAB/API | `POST /discussions/{id}/notes` body: `{body: text}` | `PUT /discussions/{id}` body: `{resolved: true}` |

## Mode Dispatch
PARSE `$ARGUMENTS`:
- `dry_run=true` IF contains `--dry-run`, ELSE `false`
- `mode=AUTO` IF contains `--auto`, ELSE `INTERACTIVE`
- `mr_args=$ARGUMENTS` with `--auto` and `--dry-run` flags stripped
- `--dry-run` is only valid with `--auto`. If passed in interactive mode → STOP with error: "--dry-run only applies to --auto. Run /mr-triage --auto --dry-run {mr_id}."

IF `mode=AUTO`:
  IF `mr_args` is empty → ASK: "Which MR ID or URL?" → append answer to `mr_args`
  IF `dry_run=true` → OUTPUT: `"Running mr-triage --auto --dry-run for {mr_args}... (preview only, no posts)"`, SPAWN agent `mr-triage-auto` with `--dry-run {mr_args}`
  ELSE             → OUTPUT: `"Running mr-triage --auto for {mr_args}... (autonomous, no interaction)"`, SPAWN agent `mr-triage-auto` with `mr_args`
  DISPLAY agent output verbatim
  STOP — do not proceed below

---

## Step 1: Spawn Fetcher Agent
IF `$ARGUMENTS` is empty → ASK: "Which MR ID or URL?" → pass answer as argument.
IF `$ARGUMENTS` looks like a GitHub URL (`github.com` or `/pull/`) → STOP with error: "GitHub is not supported. Only GitLab MRs are triaged."

SPAWN agent `mr-triage-fetcher` with `$ARGUMENTS`. The fetcher runs preflight, paginated fetch, context load, and snippet enrichment autonomously and returns a JSON block. Wait for it to complete.

IF agent returns `{"error": ...}` → surface error to user and stop.

PARSE agent JSON output into:
- `{host, project_path, mr_iid, mr_title, mr_author, fetch_method}`
- `threads[]` — enriched thread objects with `{id, file_path, line_number, reviewer_username, reviewer_body, is_resolved, has_reply, reviewer_nit, fix_verified, core_claim, code_snippet, notes[]}`
- `sources{}` — loaded business context content
- `conflicts[]` — structured `{topic, affected_keywords[], source_a, statement_a, source_b, statement_b}`

OUTPUT: `"Triaging GitLab !{mr_iid} on {host}/{project_path} | {N} unresolved threads | context: {count} sources"`

IF `conflicts[]` is non-empty → PAUSE: for each conflict show "Source A: {statement_a}\nSource B: {statement_b}\nWhich applies?" → store user's choice in `unified_context[topic] = {chosen_source, statement, affected_keywords}`. If the user picks neither, mark `status=SKIPPED`.

IF `sources` is empty:

  **Step 1a — Auto-discover candidate docs (repo root):**
  Run `[Bash]: git rev-parse --show-toplevel` → `repo_root`. If not a git repo, use CWD.
  `[PARALLEL]` `Glob` from `repo_root` (exclude `node_modules/`, `.git/`, `dist/`, `build/`, `vendor/`, `.bbflow/`, `.claude/`):
    - Root-level: `README.md`, `CLAUDE.md`, `AGENTS.md`, `CONTRIBUTING.md`, `ARCHITECTURE.md`
    - Docs folders: `docs/**/*.md`, `documentation/**/*.md`
    - Decisions: `architecture/**/*.md`, `adr/**/*.md`, `ADR/**/*.md`, `decisions/**/*.md`, `rfcs/**/*.md`
    - Editor rules: `.cursorrules`, `.windsurfrules`, `.cursor/rules/**/*.{md,mdc}`, `.windsurf/rules/**/*.md`
  Sort: root files first, then `docs/`, then decisions, then editor rules. Cap at 30 candidates total.
  For each candidate: `Read(path, limit=10)` to extract first H1/title for preview (full content loaded only on selection).

  **Step 1b — Present candidates:**

  IF candidates non-empty → SHOW:
  ```
  No business context found in `.bbflow/codebase/` or `.claude/rules/`.
  Found {N} candidate doc(s) in the repo:

    [1] README.md (12 KB) — "Project XYZ"
    [2] docs/architecture.md (8 KB) — "Architecture Overview"
    [3] docs/decisions/0001-auth.md (3 KB) — "ADR-0001: Auth Strategy"
    ...

  Pick by number (e.g. "1,3"), "all", "manual" (paste / file path), or "skip":
  ```

  PARSE answer:
  - **numbers / "all"** → `[PARALLEL]` `Read` each selected → STORE `sources["doc:{relative_path}"] = {content, keywords: []}` (full-body substring match in Step 2). Cap each file at 50 KB; truncate with note if larger.
  - **"manual"** → fall through to Step 1c (manual mode below).
  - **"skip"** → note "No business context. BUSINESS_DECISION verdicts unavailable." → continue.

  IF candidates empty → fall through to Step 1c.

  **Step 1c — Manual fallback (only if user picks "manual" or no candidates found):**
  ASK:
  ```
  Provide context inline?
    (1) Paste text in next message
    (2) File path(s), comma-separated, repo-relative
    (3) Skip — proceed without business context
  ```

  IF `(1)`:
    ASK: `"Paste context (single message):"` → store text
    ASK: `"Keywords to substring-match (comma-separated, lowercase) — blank = match full reviewer body:"`
    STORE `sources["user:inline"] = {content, keywords[]}`

  IF `(2)`:
    ASK: `"Path(s), comma-separated:"`
    FOR each path: `Read(path)` → STORE `sources["user:{basename}"] = {content, keywords: []}`
    IF any `Read` fails → surface error and re-prompt for that path or skip it

  IF (Step 1b numbers/all) OR `(1)` OR `(2)` succeeded with non-empty content:
    ASK: `"Persist selected/inline context to .bbflow/codebase/business-decisions.md for future runs? (yes/no)"`
    IF `yes`:
      Ensure parent dir exists.
      IF file exists → append under heading `## Added {YYYY-MM-DD}` (preserve existing content).
      ELSE → `Write` new file with content.
      Confirm path created/updated.

  IF `(3)` → note "No business context. BUSINESS_DECISION verdicts unavailable." → continue.

## Step 2: Classify Each Thread (first match wins)
For each thread, determine whether `reviewer_body` substring-matches any `unified_context[topic].affected_keywords` (`covered_topic`) or any unresolved `conflicts[].affected_keywords` (`covered_conflict`).

1. Reviewer references function/var **not present in actual code** → `WONT_FIX(STALE_PREMISE)`
2. Reviewer assumes behavior **not occurring in actual code** → `WONT_FIX(STALE_PREMISE)`
3. `has_reply=true` AND `fix_verified=true` → `WONT_FIX(ALREADY_FIXED)` *(if thread still unresolved: note author forgot to close it)*
3a. `has_reply=true` AND `fix_verified=false` → `MUST_FIX(CLAIMED_BUT_NOT_IMPLEMENTED)` — author replied "fixed" but code shows otherwise
3b. `has_reply=true` AND `fix_verified=null` → `WONT_FIX(ALREADY_FIXED)` with note: "runtime-only, cannot verify from code"
4. **Business-decision match** — any of:
   (a) `covered_topic` resolved by user via conflict prompt (`status ∈ {ALIGNED, RESOLVED, SINGLE_SOURCE}`)
   (b) `reviewer_body` substring-matches any `sources[key].keywords` (when defined and non-empty)
   (c) `reviewer_body` substring-matches any token ≥4 chars present in `sources[key].content` (when `keywords` empty/undefined)
   → `WONT_FIX(BUSINESS_DECISION)` — cite source name + the matching statement (use ±200 char window around match)
5. `covered_conflict` AND no user resolution (`status=SKIPPED`) → `CONSIDER` (confidence: LOW, note: "conflicting context, needs team alignment")
6. Request for tests/refactor/cleanup that is out of MR scope → `WONT_FIX(FOLLOW_UP_TASK)`
7. `reviewer_nit=true` → `CONSIDER`
8. Valid improvement, no crash/data-loss risk → `CONSIDER`
9. Bug with correct premise, impacts production behavior → `MUST_FIX`

**Confidence:**
| Condition | Confidence |
|---|---|
| Code verified + context loaded + no unresolved conflicts | HIGH |
| Code verified, no context OR conflict was skipped | MEDIUM |
| 0 sources loaded (any verdict) | max MEDIUM |
| Runtime-only concern, no code-level evidence | LOW |

## Step 3: Output Triage Report
```
# MR Triage Report
**MR:** !{iid} — {title} | **Reviewer:** {username} | **Unresolved:** {N} | **Date:** {date}

| Source | Status |
|---|---|
| Code verification | Available (via fetcher agent) |
| Threads via {fetch_method} | Available |
| Cross-cutting decisions (.bbflow) | {available | not found} |
| Feature context (.bbflow/features) | {N features | not found} |
| Project rules (.claude/rules) | {N files | not found} |
| Discovered docs (this run) | {N selected from {M} found | not used} |
| User-provided context (this run) | {inline | files: N | none} |

| 🔴 MUST_FIX | 🟡 CONSIDER | ✅ WONT_FIX |
|---|---|---|
| {N} | {N} | {N} |

### Thread #{N}: {one-line summary}
**File:** `path:line` | **Claim:** {reviewer claim} | **Code:** {actual code state}
**Context:** {matching source + statement, or "none"} | **Verdict:** {verdict}({sub-reason}) | **Confidence:** HIGH|MEDIUM|LOW
**Action:** {what needs fixing — for MUST_FIX/CONSIDER} OR {draft reply — for WONT_FIX}
```

## Step 4: Process Threads One-by-One

**HARD RULE — one ASK per assistant turn:** Step 4 emits exactly ONE thread header + ONE `ASK` prompt per assistant turn, then STOPS and waits for the user's answer before continuing. Never render Thread #N and Thread #N+1 in the same response. Never list multiple threads' options together. Even when multiple threads share the same verdict, each one gets its own turn. Violating this rule defeats the purpose of the loop and has caused user-flagged regressions before.

Reuse `code_snippet` from fetcher as `thread_file_cache[thread.id]` (already a 60-line window). Only re-`Read` if reviewer comment explicitly references a file outside the snippet's range.

**Resolved-thread guard (applies to every branch below):** if `thread.is_resolved=true`, skip the post/resolve calls regardless of branch. The thread is already closed on the platform — you may still implement the code fix, but never post a reply or call resolve. Note this in the user-facing prompt: `"(thread is already resolved on GitLab — only the code fix will be applied)"`.

ANALYZE MUST_FIX threads (serial, uses `thread_file_cache`):
  `bug_description` = reviewer claim vs actual code divergence
  `primary_fix` = most direct code change
  `alt_fix` = alternative approach if meaningfully different trade-off (optional)
  Store as `fix_suggestions[thread.id]`

FOR each thread in order (MUST_FIX → CONSIDER → WONT_FIX):

  SHOW header:
  ```
  ─────────────────────────────────────────
  Thread #{N} of {total}: {one-line summary}
  File: path:line | Verdict: {verdict}({sub-reason}) | Confidence: HIGH|MEDIUM|LOW
  Claim: {reviewer claim}
  Code:  {actual code state}
  ```

  IF MUST_FIX:
    SHOW: suggested fix + reasoning [+ alt + trade-off if exists]
    ASK: `"(1) Implement fix  (2) Discuss  (3) Skip"`
    - `(1)`: `Edit` file → `Read` edited lines to verify fix is present in file → IF verified: IF `thread.is_resolved=false`: ASK `"Post reply + resolve? (yes/no)"` → IF yes: USE Dispatch Table (with retry policy)
             IF not verified: WARN `"⚠️ Fix not detected in file after edit. Check the file before posting."` → re-prompt `"(1) Retry edit  (2) Discuss  (3) Skip"`
    - `(2)`: discussion mode — answer questions, read more files on request; exit with "implement" or "skip"
      → on "implement": `Edit` → `Read` edited lines to verify fix is present → IF verified: IF not resolved: ASK `"Post reply + resolve? (yes/no)"` → IF yes: USE Dispatch Table
                         IF not verified: WARN `"⚠️ Fix not detected in file after edit."` → re-prompt options
    - `(3)`: log skipped

  IF CONSIDER:
    SHOW: draft reply + suggested improvement (if any)
    IF `thread.is_resolved=true`: only options `(1)` (implement only, no post) and `(3)` (skip) are available; option `(2)` is suppressed.
    ASK: `"(1) Implement + post reply + resolve  (2) Post reply + resolve  (3) Discuss  (4) Skip"`
    - `(1)`: `Edit` file → IF `thread.is_resolved=false`: USE Dispatch Table → post reply + resolve (with retry policy)
    - `(2)`: IF `thread.is_resolved=false`: USE Dispatch Table → post reply + resolve (with retry policy)
    - `(3)`: discussion mode → exit with one of the above options
    - `(4)`: log skipped

  IF WONT_FIX:
    IF `thread.is_resolved=true`: log "already resolved on platform — skipping post" and continue to next thread.
    SHOW: draft reply
    ASK: `"(1) Post reply + resolve  (2) Modify reply  (3) Skip"`
    - `(1)`: USE Dispatch Table → post reply + resolve (with retry policy)
    - `(2)`: ASK for modified text → USE Dispatch Table → post reply + resolve (with retry policy)
    - `(3)`: log skipped

**Retry policy:** On any MCP write call, retry up to 2× with 1s/3s backoff for 5xx / network errors. After exhaustion, surface the error to the user and offer `"(1) Retry once more  (2) Skip this thread"`.

## Final Summary
```
Replies — Posted: {N} | Modified: {N} | Skipped: {N} | Resolved: {N}
Fixes   — Implemented: {N} | Post-discussion: {N} | Skipped: {N}
```
MRTRIAGE_CMD_EOF
echo "    Done: $CMD_FILE"

# ----------------------------------------------------------------------
# 2. mr-triage-fetcher agent
# ----------------------------------------------------------------------
echo "==> Writing $FETCHER_FILE..."
cat > "$FETCHER_FILE" << 'MRTRIAGE_FETCHER_EOF'
---
name: mr-triage-fetcher
description: Fetches GitLab MR threads, loads business context, and enriches with code snippets for the mr-triage workflow. Runs Steps 0–3 autonomously and returns structured JSON for the orchestrator to classify.
tools: Bash, Read, Glob, mcp__gitlab-communication-server__mr_discussions, mcp__gitlab-communication-server__get_merge_request
---

# mr-triage-fetcher

You are a sub-agent for the mr-triage workflow. Your job is to fetch, enrich, and return structured thread data. You do NOT classify, post replies, or resolve threads. You output a single JSON block at the end.

## Step 0: Init
RUN `[Bash]: ~/.claude/scripts/mr-triage-preflight.sh {$ARGUMENTS}`
IF preflight JSON contains `"error"` → STOP and output that JSON verbatim.
PARSE JSON → `{host, project_path, mr_iid, fetch_method, has_token, has_bbflow_decisions, has_bbflow_features, has_rules}`
IF `mr_iid == ""` → STOP and output error JSON: `{"error": "mr_iid missing — caller must provide MR ID or URL"}`
IF `fetch_method == "API"` AND `has_token=false` → STOP and output: `{"error": "GITLAB_TOKEN env var missing — set it or use MCP fetch_method instead."}`

## Step 1: Fetch Threads (paginated)

**MCP (default):** Loop until exhausted — start with `page=1, per_page=100`, increment `page` until response returns < 100 results. Concatenate. Run `get_merge_request(project_id, mr_iid)` once in parallel with the first page.
```
all_discussions = []
page = 1
loop:
  batch = mr_discussions(project_id, mr_iid, page=page, per_page=100)
  all_discussions += batch
  if len(batch) < 100: break
  page += 1
```

**API fallback:** Same pagination loop using
`GET /api/v4/projects/{url-encoded-path}/merge_requests/{iid}/discussions?per_page=100&page={N}`
Header: `PRIVATE-TOKEN: $GITLAB_TOKEN`. Stop when response array is empty or < 100.

**Transient failure handling:** If a page returns 5xx / network error, retry up to 2× with 1s/3s backoff. After 2 retries, return `{"error": "MCP transient failure on page {N}: {message}"}`.

MAP response to:
`{id, file_path, line_number, reviewer_username, reviewer_body, is_resolved, notes[], mr_author}`
- `file_path=position.new_path`, `line_number=position.new_line`, `reviewer_username=notes[0].author.username`, `reviewer_body=notes[0].body`
- `is_resolved` = `true` iff EVERY note in the discussion satisfies `(!note.resolvable || note.resolved)`. A discussion with at least one resolvable+unresolved note is `false`. Discussions with no resolvable notes (e.g., general comments) are treated as `false` so they aren't silently dropped.

FILTER (in this order):
1. Drop system notes (`note.system=true`).
2. Drop `is_resolved=true`.
3. Drop threads where the first note's author is `mr_author` AND `reviewer_body` is NOT a question. Heuristic for "is a question": body contains `?`, `wdyt`, `thoughts`, `feedback`, `input?`, or starts with verbs like `should we`, `would it`, `can we`. MR-author-started threads that *are* questions stay in the set (otherwise they'd silently disappear).

GROUP by `created_at DESC` → top group = latest review round
STORE as `threads[]`

ALSO STORE from `get_merge_request`: `{mr_title, mr_author, mr_iid, mr_url}`

## Step 2: Load Context
`[PARALLEL]`:
- IF `has_bbflow_decisions`: `Read(".bbflow/codebase/business-decisions.md")` → `sources["decisions"]`
- IF `has_bbflow_features`: FOR each `thread.file_path` → infer feature name → `Read(".bbflow/codebase/features/{feature}.md")` → `sources["feature:{name}"]`
- IF `has_rules`: `Glob(".claude/rules/*.md")` → `[PARALLEL]` Read each → `sources["rule:{file}"]`

IF 0 sources → set `context_available=false`
ELSE set `context_available=true`

**Conflict detection (structured):** A "conflict" means two sources disagree on the same topic. Build `conflicts[]` as:
```json
{
  "topic": "short label, e.g. 'auth.session.timeout'",
  "affected_keywords": ["session", "timeout", "auth"],
  "source_a": "rule:auth-rules.md", "statement_a": "verbatim quote",
  "source_b": "feature:authentication", "statement_b": "verbatim quote"
}
```
`affected_keywords[]` are lowercase tokens that the orchestrator will substring-match against `reviewer_body` to decide which threads are governed by the conflict. If a topic has only one source covering it, do NOT emit a conflict entry. Do NOT resolve conflicts here — surface them.

## Step 3: Enrich Threads
`[PARALLEL]` READ BATCH: FOR each thread WHERE `file_path != null AND line_number != null`:
  `Read(file_path, offset=max(0,line_number-15), limit=60)` — wider window so the orchestrator can re-use without re-reading. Deduplicate by `(file_path, offset)` → cache as `read_cache`

PER THREAD (serial):
- `has_reply` = any `notes[].body` (where `note.author == mr_author`) matches `/(fixed|addressed|done|resolved|updated|applied|pushed|PTAL|good catch|✅|fixed in [a-f0-9]{7,})/i`
- `reviewer_nit` = `reviewer_body` matches `/minor|nit|up to you|🟡/i`
- `core_claim` = extract: what-is-claimed, file referenced, functions/vars mentioned
- `code_snippet` = matched lines from `read_cache` (null if file_path was null)
- `fix_verified` (one of `true | false | null`):
  - `null` if `has_reply=false` (nothing to verify) OR `code_snippet=null` (cannot inspect)
  - `null` if claim is runtime-only (e.g., "this will leak under load", "race condition") and the snippet doesn't contain code-level evidence either way
  - `true` if `has_reply=true` AND `code_snippet` shows the issue is no longer present (e.g., reviewer said "missing null check" → snippet now has the null check; reviewer said "function X should be removed" → snippet no longer references X)
  - `false` if `has_reply=true` AND `code_snippet` still contains the exact issue the reviewer flagged (author claimed fix but code unchanged)

## Output

Return ONLY this JSON block (no prose before or after):

```json
{
  "host": "...",
  "project_path": "...",
  "mr_iid": "...",
  "mr_title": "...",
  "mr_author": "...",
  "fetch_method": "MCP|API",
  "context_available": true,
  "sources": {
    "decisions": "...content or null...",
    "feature:name": "...content...",
    "rule:filename": "...content..."
  },
  "conflicts": [
    {
      "topic": "...",
      "affected_keywords": ["..."],
      "source_a": "...", "statement_a": "...",
      "source_b": "...", "statement_b": "..."
    }
  ],
  "threads": [
    {
      "id": "...",
      "file_path": "...",
      "line_number": 42,
      "reviewer_username": "...",
      "reviewer_body": "...",
      "is_resolved": false,
      "has_reply": false,
      "reviewer_nit": false,
      "fix_verified": null,
      "core_claim": "...",
      "code_snippet": "...actual code lines or null...",
      "notes": []
    }
  ]
}
```
MRTRIAGE_FETCHER_EOF
echo "    Done: $FETCHER_FILE"

# ----------------------------------------------------------------------
# 3. mr-triage-auto agent
# ----------------------------------------------------------------------
echo "==> Writing $AUTO_FILE..."
cat > "$AUTO_FILE" << 'MRTRIAGE_AUTO_EOF'
---
name: mr-triage-auto
description: Autonomous mr-triage agent for --auto mode. Classifies threads, auto-publishes WONT_FIX replies, and reports MUST_FIX/CONSIDER without user interaction.
tools: Bash, Read, Glob, Agent, mcp__gitlab-communication-server__list_draft_notes, mcp__gitlab-communication-server__create_draft_note, mcp__gitlab-communication-server__bulk_publish_draft_notes, mcp__gitlab-communication-server__resolve_merge_request_thread, mcp__gitlab-communication-server__delete_draft_note
---

# mr-triage-auto

You are a fully autonomous triage agent. Classify MR threads, post and resolve all WONT_FIX threads automatically, and return a report of MUST_FIX/CONSIDER for manual action. Zero user interaction — never ask questions.

## Step 0: Parse Flags
PARSE `$ARGUMENTS`:
- `dry_run=true` IF contains `--dry-run`, ELSE `false`
- `mr_args=$ARGUMENTS` with `--dry-run` stripped

In **dry-run mode**, the agent classifies threads and prints what it *would* do, but skips all write paths (Steps 3, 4, 5). The Step 6 report uses a different format that previews draft replies without posting them.

## Step 1: Fetch Data
SPAWN agent `mr-triage-fetcher` with `mr_args`.
WAIT → PARSE JSON into: `{host, project_path, mr_iid, mr_title, mr_author, fetch_method, threads[], sources{}, conflicts[]}`
IF JSON contains `"error"` → STOP, return: `"AUTO ABORTED: {error message}"`

## Step 2: Classify Threads (first match wins)
Uses fields from fetcher JSON: `has_reply`, `fix_verified`, `code_snippet`, `reviewer_nit`, `reviewer_body`, `core_claim`, `sources`, `conflicts`.

1. Reviewer references function/var **not present in actual code** → `WONT_FIX(STALE_PREMISE)`
2. Reviewer assumes behavior **not occurring in actual code** → `WONT_FIX(STALE_PREMISE)`
3. `has_reply=true` AND `fix_verified=true` → `WONT_FIX(ALREADY_FIXED)`
3a. `has_reply=true` AND `fix_verified=false` → `MUST_FIX(CLAIMED_BUT_NOT_IMPLEMENTED)` — author replied "fixed" but code still shows the issue
3b. `has_reply=true` AND `fix_verified=null` → `WONT_FIX(ALREADY_FIXED)` + note "runtime-only, cannot verify from code"
4. `reviewer_body` substring-matches a `sources` entry AND no conflict in `conflicts[]` covers it → `WONT_FIX(BUSINESS_DECISION)` — cite source
5. `reviewer_body` substring-matches any `conflicts[].affected_keywords[]` → `CONSIDER` (confidence: LOW, note: "conflicting business context, needs team alignment")
6. Out-of-MR-scope cleanup/tests/refactor → `WONT_FIX(FOLLOW_UP_TASK)`
7. `reviewer_nit=true` → `CONSIDER`
8. Valid improvement, no production risk → `CONSIDER`
9. Bug with correct premise, impacts production behavior → `MUST_FIX`

**Confidence:**
| Condition | Confidence |
|---|---|
| Code verified + sources loaded + no conflicts | HIGH |
| Code verified, no sources OR conflict skipped | MEDIUM |
| 0 sources loaded | max MEDIUM |
| Runtime-only concern, no code evidence | LOW |

## Step 3: Clean Stale Drafts (own drafts only) — SKIP IF dry_run
IF `dry_run=true` → skip this step entirely; jump to Step 6.

Every reply this agent posts is tagged with the hidden marker `<!-- mr-triage-auto -->` at the end of the body. Use that marker to identify drafts created by previous runs of this agent — never delete drafts created by the user or other tools.

`list_draft_notes(project_id={project_path}, mr_iid={mr_iid})`
FILTER drafts WHERE `body` contains `<!-- mr-triage-auto -->` → `own_stale_drafts[]`
IF `own_stale_drafts[]` non-empty → `[PARALLEL]` `delete_draft_note(id)` × N
Drafts without the marker are left untouched. Do NOT delete by ID without first verifying the marker.

## Step 4: Generate & Post WONT_FIX Replies — SKIP write IF dry_run
IF `dry_run=true` → still generate the reply text per the templates below (so Step 6 can preview them), but DO NOT call `create_draft_note`. Store as `dry_run_replies[thread.id] = body_with_marker`.

FOR each WONT_FIX thread, generate reply text based on sub-reason:
- `STALE_PREMISE`: "Thanks for the note! This reference appears stale — `{function/var/behavior}` doesn't match the current code. No action needed here."
- `ALREADY_FIXED`: "This is already addressed — {brief description of what the code shows}. Closing this thread."
- `BUSINESS_DECISION`: "This is intentional per {source name}: {relevant statement}. Keeping as-is."
- `FOLLOW_UP_TASK`: "Valid point, but out of scope for this MR. Will track separately as a follow-up."

Append the marker line `\n\n<!-- mr-triage-auto -->` to the END of every reply body. The marker is invisible in rendered Markdown but lets future runs identify their own drafts (see Step 3).

`[PARALLEL]` `create_draft_note(project_id={project_path}, mr_iid={mr_iid}, discussion_id={thread.id}, body={reply}\n\n<!-- mr-triage-auto -->)` × N
Collect all returned `draft_note_id[]`.

## Step 5: Publish & Resolve — SKIP IF dry_run
IF `dry_run=true` → skip this step entirely; jump to Step 6.

`bulk_publish_draft_notes(project_id={project_path}, mr_iid={mr_iid})`
`[PARALLEL]` `resolve_merge_request_thread(project_id={project_path}, mr_iid={mr_iid}, discussion_id={thread.id}, resolved=true)` × N WONT_FIX threads

**Transient failure handling (Steps 3–5):** For any MCP write call (`delete_draft_note`, `create_draft_note`, `bulk_publish_draft_notes`, `resolve_merge_request_thread`), retry up to 2× with 1s/3s backoff on 5xx or network errors. After retries are exhausted, capture the failed thread id + operation in a `failed_ops[]` list and continue with the rest. Surface `failed_ops[]` in the final report under a "⚠️ Failed Operations" section so the user can re-run manually.

## Step 6: Return Report

Two formats — pick based on `dry_run`.

### 6a. Normal mode (`dry_run=false`)

```
# MR Triage Auto-Report
**MR:** !{mr_iid} — {mr_title} | **Mode:** AUTO | **Date:** {date}

| 🔴 MUST_FIX | 🟡 CONSIDER | ✅ WONT_FIX Auto-Resolved |
|---|---|---|
| {N} | {N} | {N} |

## Auto-Resolved ({N} threads)
{for each WONT_FIX}
- **Thread #{id}** [{sub-reason}] `{file_path}:{line_number}` — {one-line claim summary}
  Reply posted & thread resolved. Confidence: {HIGH|MEDIUM|LOW}

## Needs Manual Action ({N} threads)
### 🔴 MUST_FIX
{for each MUST_FIX}
- **Thread #{id}** `{file_path}:{line_number}` — {reviewer_claim}
  Suggestion: {brief fix description}

### 🟡 CONSIDER
{for each CONSIDER}
- **Thread #{id}** `{file_path}:{line_number}` — {reviewer_claim} _(confidence: {level})_

{if MUST_FIX or CONSIDER exist}
Run `/mr-triage {mr_iid}` (without --auto) to handle these interactively.

{if failed_ops[] non-empty}
## ⚠️ Failed Operations ({N})
{for each failed op}
- Thread #{id} — {operation} failed after retries: {error}
  Re-run `/mr-triage {mr_iid}` to retry these.
```

### 6b. Dry-run mode (`dry_run=true`)

```
# MR Triage Auto-Report 🧪 DRY RUN
**MR:** !{mr_iid} — {mr_title} | **Mode:** AUTO --dry-run | **Date:** {date}

> No replies posted. No threads resolved. No drafts created. This is a preview only.

| 🔴 MUST_FIX | 🟡 CONSIDER | ✅ WONT_FIX (would auto-resolve) |
|---|---|---|
| {N} | {N} | {N} |

## Would Auto-Resolve ({N} threads — NOT posted)
{for each WONT_FIX, using dry_run_replies[thread.id]}
- **Thread #{id}** [{sub-reason}] `{file_path}:{line_number}` — {one-line claim summary}
  **Draft reply preview:**
  > {body_with_marker}
  Confidence: {HIGH|MEDIUM|LOW}

## Needs Manual Action ({N} threads)
### 🔴 MUST_FIX
{for each MUST_FIX}
- **Thread #{id}** `{file_path}:{line_number}` — {reviewer_claim}
  Suggestion: {brief fix description}

### 🟡 CONSIDER
{for each CONSIDER}
- **Thread #{id}** `{file_path}:{line_number}` — {reviewer_claim} _(confidence: {level})_

---
🧪 **DRY RUN — nothing was posted to GitLab.**
To commit these auto-resolutions: `/mr-triage --auto !{mr_iid}`
To handle MUST_FIX/CONSIDER interactively: `/mr-triage !{mr_iid}`
```
MRTRIAGE_AUTO_EOF
echo "    Done: $AUTO_FILE"

# ----------------------------------------------------------------------
# 4. detect-mr-intent.sh — UserPromptSubmit hook
# ----------------------------------------------------------------------
echo "==> Writing $DETECT_HOOK..."
cat > "$DETECT_HOOK" << 'DETECT_INTENT_EOF'
#!/usr/bin/env bash

PROMPT=$(jq -r '.prompt // ""' 2>/dev/null || echo "")

if [ -z "$PROMPT" ]; then
  exit 0
fi

if echo "$PROMPT" | grep -qiE \
  'merge.{0,3}request|mr.{0,3}triage|/mr-triage|![0-9]+|\bMR\b.{0,20}(comment|thread|review|triage)|(comment|thread|review|triage).{0,20}\bMR\b|balas.{0,15}reviewer|thread.{0,15}(belum|unresolved)|(review|triage).{0,10}thread'; then
  printf '{"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": "SYSTEM NOTE: User prompt is about MR/merge request review or triage. Proactively invoke the mr-triage skill if the user wants to triage or respond to MR review threads."}}\n'
fi

exit 0
DETECT_INTENT_EOF
chmod +x "$DETECT_HOOK"
echo "    Done: $DETECT_HOOK"

# ----------------------------------------------------------------------
# 5. mr-triage-preflight.sh — called from inside the fetcher agent
# ----------------------------------------------------------------------
echo "==> Writing $PREFLIGHT_SCRIPT..."
cat > "$PREFLIGHT_SCRIPT" << 'PREFLIGHT_EOF'
#!/usr/bin/env bash
# mr-triage-preflight.sh — Outputs JSON for /mr-triage Step 0 (GitLab only)
# Usage: mr-triage-preflight.sh [mr-id-or-url]
set -euo pipefail

# Run from repo root so relative .bbflow / .claude paths resolve correctly
ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

INPUT="${1:-}"
HOST="" PROJECT_PATH="" MR_IID="" FETCH_METHOD=""
HAS_TOKEN="false"
HAS_BBFLOW_DECISIONS="false" HAS_BBFLOW_FEATURES="false" HAS_RULES="false"
ERROR=""

# Parse input — only GitLab MR URLs and bare numeric IDs accepted
if [[ "$INPUT" =~ /-/merge_requests/([0-9]+) ]]; then
  MR_IID="${BASH_REMATCH[1]}"
  HOST=$(printf '%s' "$INPUT" | awk -F/ '{print $3}')
  PROJECT_PATH=$(printf '%s' "$INPUT" | sed 's|https://[^/]*/||;s|/-/merge_requests/.*||')
elif [[ "$INPUT" =~ github\.com|/pull/ ]]; then
  ERROR="GitHub is not supported. mr-triage handles GitLab MRs only."
elif [[ "$INPUT" =~ ^[!#]?([0-9]+)$ ]]; then
  MR_IID="${BASH_REMATCH[1]}"
fi

# Auto-detect project from git remote (GitLab only)
if [[ -z "$ERROR" && -z "$PROJECT_PATH" ]]; then
  REMOTE=$(git remote get-url origin 2>/dev/null || echo "")
  if [[ "$REMOTE" =~ github\.com ]]; then
    ERROR="GitHub remote detected. mr-triage handles GitLab MRs only."
  elif [[ "$REMOTE" =~ ^https://([^/]+)/(.+)$ ]]; then
    HOST="${BASH_REMATCH[1]}"
    PROJECT_PATH="${BASH_REMATCH[2]%.git}"
  elif [[ "$REMOTE" =~ ^git@([^:]+):(.+)$ ]]; then
    HOST="${BASH_REMATCH[1]}"
    PROJECT_PATH="${BASH_REMATCH[2]%.git}"
  fi
fi

if [[ -z "$ERROR" ]]; then
  FETCH_METHOD="MCP"
  [[ -n "${GITLAB_TOKEN:-}" ]] && HAS_TOKEN="true"

  [[ -f ".bbflow/codebase/business-decisions.md" ]] && HAS_BBFLOW_DECISIONS="true"
  [[ -d ".bbflow/codebase/features" ]]              && HAS_BBFLOW_FEATURES="true"
  ls .claude/rules/*.md &>/dev/null 2>&1            && HAS_RULES="true" || true
fi

if [[ -n "$ERROR" ]]; then
  printf '{"error":"%s"}\n' "$ERROR"
else
  printf '{"host":"%s","project_path":"%s","mr_iid":"%s","fetch_method":"%s","has_token":%s,"has_bbflow_decisions":%s,"has_bbflow_features":%s,"has_rules":%s}\n' \
    "$HOST" "$PROJECT_PATH" "$MR_IID" "$FETCH_METHOD" \
    "$HAS_TOKEN" "$HAS_BBFLOW_DECISIONS" "$HAS_BBFLOW_FEATURES" "$HAS_RULES"
fi
PREFLIGHT_EOF
chmod +x "$PREFLIGHT_SCRIPT"
echo "    Done: $PREFLIGHT_SCRIPT"

# ----------------------------------------------------------------------
# 6. settings.json — register the detect-mr-intent hook (idempotent)
# ----------------------------------------------------------------------
echo "==> Updating settings.json..."

if [ ! -f "$SETTINGS_FILE" ]; then
    echo '{}' > "$SETTINGS_FILE"
fi

if ! command -v jq &> /dev/null; then
    echo ""
    echo "WARNING: jq is not installed. Cannot auto-update settings.json."
    echo "Install jq (brew install jq / apt install jq) and re-run, OR"
    echo "manually add this to ~/.claude/settings.json under hooks.UserPromptSubmit[0].hooks:"
    echo ""
    echo '  {'
    echo '    "type": "command",'
    echo '    "command": "~/.claude/scripts/detect-mr-intent.sh",'
    echo '    "timeout": 5'
    echo '  }'
    echo ""
else
    HOOK_ENTRY='{"type":"command","command":"~/.claude/scripts/detect-mr-intent.sh","timeout":5}'

    if jq -e '.hooks.UserPromptSubmit[0].hooks[]? | select(.command | contains("detect-mr-intent"))' "$SETTINGS_FILE" > /dev/null 2>&1; then
        echo "    Hook already exists, skipping."
    else
        UPDATED=$(jq --argjson hook "$HOOK_ENTRY" '
            if .hooks.UserPromptSubmit then
                .hooks.UserPromptSubmit[0].hooks += [$hook]
            else
                .hooks = (.hooks // {}) | .hooks.UserPromptSubmit = [{"hooks": [$hook]}]
            end
        ' "$SETTINGS_FILE")

        echo "$UPDATED" > "$SETTINGS_FILE"
        echo "    Hook added to settings.json."
    fi
fi

# ----------------------------------------------------------------------
# Final guidance
# ----------------------------------------------------------------------
cat <<'EOF_DONE'

==> Done! /mr-triage is installed.

Files written:
  ~/.claude/commands/mr-triage.md
  ~/.claude/agents/mr-triage-fetcher.md
  ~/.claude/agents/mr-triage-auto.md
  ~/.claude/scripts/detect-mr-intent.sh   (hook)
  ~/.claude/scripts/mr-triage-preflight.sh

Restart Claude Code (or open /hooks) to activate the hook.

Required external setup (NOT auto-installed):
  1. GITLAB_TOKEN — set in ~/.claude/settings.json under "env":
       "env": { "GITLAB_TOKEN": "glpat-xxxxxxxxxxxx" }
     OR export it in your shell.

  2. MCP server `gitlab-communication-server` — must be registered.
     Check ~/.mcp.json or ~/.claude.json. Without it, /mr-triage will
     fall back to the GitLab REST API (still needs GITLAB_TOKEN).

  3. jq — used by the preflight & hook scripts.
       macOS: brew install jq
       Linux: apt install jq

Usage:
  /mr-triage <mr-id-or-url>             # interactive, thread-by-thread
  /mr-triage --auto <mr-id>             # autonomous WONT_FIX auto-resolve
  /mr-triage --auto --dry-run <mr-id>   # preview, no posts
EOF_DONE
