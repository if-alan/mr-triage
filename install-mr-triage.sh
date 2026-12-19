#!/bin/bash
# Install /mr-triage command + agents + hook for Claude Code, Cursor, opencode, and Antigravity.
# Codex, Gemini CLI, and Gemini.app get the single inlined command (no sub-agents, no hook).
# Claude Desktop: not applicable (no hooks, no sub-agents).
# Usage: bash install-mr-triage.sh [--target claude|claude-desktop|cursor|opencode|antigravity|codex|gemini|gemini-app|all] [--uninstall [--dry-run]]
# Works on any Mac/Linux machine. Idempotent — safe to run multiple times.
#
# Target capabilities:
#   claude      — command + 2 sub-agents + detect hook (full parity, original)
#   opencode    — command + 2 subagents + chat.message plugin (full parity)
#   antigravity — plugin (skill + 2 subagents + PreInvocation hook, full parity)
#   cursor      — single inlined command + beforeSubmitPrompt hook
#                 (Cursor has no custom sub-agents; fetcher/auto logic is merged)
#   claude-desktop — not supported (hooks and slash commands). Accepted so --target all
#                    and the root installer do not fail. Nothing is uploaded.

set -e

TARGET="all"
UNINSTALL=false
DRY_RUN=false
while [ $# -gt 0 ]; do
    case "$1" in
        --target=*) TARGET="${1#*=}" ;;
        --target)
            shift
            [ -n "${1:-}" ] || { echo "--target requires a value" >&2; exit 1; }
            TARGET="$1"
            ;;
        --uninstall) UNINSTALL=true ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help)
            echo "Usage: bash install-mr-triage.sh [--target claude|claude-desktop|cursor|opencode|antigravity|codex|gemini|gemini-app|all] [--uninstall [--dry-run]]"
            exit 0
            ;;
        *) echo "Unknown option: $1 (use --target claude|claude-desktop|cursor|opencode|antigravity|codex|gemini|gemini-app|all)" >&2; exit 1 ;;
    esac
    shift
done

if $DRY_RUN && ! $UNINSTALL; then
    echo "--dry-run only works together with --uninstall" >&2
    exit 1
fi

validate_target() {
    local item
    IFS=',' read -ra _targets <<< "$TARGET"
    for item in "${_targets[@]}"; do
        case "$item" in
            claude|claude-desktop|cursor|opencode|antigravity|codex|gemini|gemini-app|all) ;;
            *) echo "Invalid --target '$TARGET' (use claude|claude-desktop|cursor|opencode|antigravity|codex|gemini|gemini-app|all)" >&2; exit 1 ;;
        esac
    done
}
validate_target

has_target() {
    local needle="$1"
    local item
    IFS=',' read -ra _tlist <<< "$TARGET"
    for item in "${_tlist[@]}"; do
        if [ "$item" = "all" ] || [ "$item" = "$needle" ]; then
            return 0
        fi
    done
    return 1
}

UNINSTALL_NAME="mr-triage"
# Tool folders that keep a shared ~/.agents/skills link alive.
UNINSTALL_AGENTS_USERS=""
# "shared config|script its hook runs"
UNINSTALL_HOOKS=(
    ".claude/settings.json|.claude/scripts/detect-mr-intent.sh"
    ".cursor/hooks.json|.cursor/hooks/detect-mr-intent.sh"
)

# T3 Code runs Antigravity with its own profile, which reads plugins only from <profile>/config/plugins.
# Identical in every installer that writes Antigravity plugins.
T3_AGY_PROFILES="$HOME/.t3/userdata/providers/antigravity"
T3_AGY_PLUGINS_SRC="$HOME/.gemini/config/plugins"

# Link each existing T3 Code profile's config/plugins to the shared plugin folder.
# Only profiles that already have a config folder are touched. A real folder is never replaced.
link_t3_antigravity_plugins() {
    local profile config plugins
    [ -d "$T3_AGY_PROFILES" ] || return 0
    for profile in "$T3_AGY_PROFILES"/*/; do
        config="${profile%/}/config"
        [ -d "$config" ] || continue
        plugins="$config/plugins"
        if [ -L "$plugins" ] && [ "$(readlink "$plugins")" = "$T3_AGY_PLUGINS_SRC" ]; then
            echo "    T3 Code profile already linked: $plugins"
        elif [ -e "$plugins" ] || [ -L "$plugins" ]; then
            echo "    WARNING: $plugins exists and does not link to $T3_AGY_PLUGINS_SRC. Left unchanged."
        else
            ln -s "$T3_AGY_PLUGINS_SRC" "$plugins"
            echo "    Linked T3 Code profile plugins: $plugins → $T3_AGY_PLUGINS_SRC"
        fi
    done
}

# True while any plugin file is left in the shared folder. plugin.json manifests do not count:
# the uninstall removes a manifest once its own plugin folder is empty.
t3_plugins_in_use() {
    local entry
    while IFS= read -r entry; do
        if ! uninstall_gone "$entry"; then return 0; fi
    done < <(find "$T3_AGY_PLUGINS_SRC" ! -type d ! -name .DS_Store ! -name plugin.json 2>/dev/null)
    return 1
}

# Uninstall pass only. Removes a T3 link that points at the shared folder, unless another
# installed component still has plugin files there.
unlink_t3_antigravity_plugins() {
    local profile plugins
    [ -d "$T3_AGY_PROFILES" ] || return 0
    for profile in "$T3_AGY_PROFILES"/*/; do
        plugins="${profile%/}/config/plugins"
        if [ ! -L "$plugins" ] || [ "$(readlink "$plugins")" != "$T3_AGY_PLUGINS_SRC" ]; then continue; fi
        if uninstall_gone "$plugins"; then continue; fi
        if t3_plugins_in_use; then
            uninstall_keep "$plugins" "other ai-kit plugins still use the shared plugin folder"
        else
            uninstall_remove "$plugins"
        fi
    done
}

uninstall_extra() {
    if has_target antigravity; then unlink_t3_antigravity_plugins; fi
}

# >>> uninstall helpers >>>
# Identical in every installer on purpose: each folder stays self-contained.
#
# --uninstall runs this same installer into an empty temporary HOME to learn what it
# creates, then removes only what matches from the real HOME. No second file list to
# keep in sync. Anything that differs (edited, or from another version) is kept.
# Folders are never deleted, only reported when they end up empty.
UNINSTALL_SELF="$0"
UNINSTALL_ROOT="$(cd "$(dirname "$0")" && pwd)"
UNINSTALL_STAMP="${AI_KIT_UNINSTALL_STAMP:-$(date +%Y%m%d-%H%M%S)}"
UNINSTALL_REMOVED=0
UNINSTALL_KEPT=0
UNINSTALL_BACKUPS=()

# True when a path is absent, or a dry run already listed it for removal.
uninstall_gone() {
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then return 0; fi
    grep -qxF -- "$1" "$UNINSTALL_PLAN"
}

uninstall_keep() {
    echo "    Kept: $1 ($2)"
    UNINSTALL_KEPT=$((UNINSTALL_KEPT + 1))
}

uninstall_remove() {
    local backup
    if $DRY_RUN; then
        echo "    Would remove: $1"
    else
        rm -f "$1"
        echo "    Removed: $1"
    fi
    printf '%s\n' "$1" >> "$UNINSTALL_PLAN"
    UNINSTALL_REMOVED=$((UNINSTALL_REMOVED + 1))
    for backup in "$1".bak-*; do
        if [ -e "$backup" ]; then UNINSTALL_BACKUPS+=("$backup"); fi
    done
}

# Apply a jq filter ($v = value) to a shared config file, with a backup.
# Returns 1 when the file could not be handled, so callers can keep what it points to.
uninstall_edit_json() {
    local file="$1" what="$2" value="$3" filter="$4" before after backup
    if ! command -v jq >/dev/null 2>&1; then
        echo "    WARNING: jq is not installed. Remove $what from $file by hand, then re-run."
        return 1
    fi
    if ! before="$(jq . "$file" 2>/dev/null)" || ! after="$(jq --arg v "$value" "$filter" "$file" 2>/dev/null)"; then
        echo "    WARNING: could not parse $file. Remove $what from it by hand, then re-run."
        return 1
    fi
    if [ "$before" = "$after" ]; then return 0; fi
    UNINSTALL_REMOVED=$((UNINSTALL_REMOVED + 1))
    if $DRY_RUN; then
        echo "    Would remove $what from $file"
        return 0
    fi
    backup="$file.bak-$UNINSTALL_STAMP"
    if [ ! -e "$backup" ]; then cp -p "$file" "$backup"; fi
    # Redirect instead of mv, so a symlinked config and its permissions survive.
    printf '%s\n' "$after" > "$file"
    echo "    Removed $what from $file (backup: $backup)"
}

# Drop hook entries whose command runs $v, in Claude (nested) and Cursor (flat) layouts.
UNINSTALL_HOOK_FILTER='
    def mine: ((.command? // "") | tostring | contains($v));
    def clean:
        if type == "array" then
            map(select(mine | not)
                | if ((.hooks? // null) | type) == "array" and (.hooks | any(.[]; mine))
                  then (.hooks |= map(select(mine | not))) | select(.hooks | length > 0)
                  else . end)
        else . end;
    if (.hooks? | type) == "object" then
        .hooks |= with_entries(.value as $old | .value |= clean
            | select(.value != [] or $old == []))
    else . end'

uninstall_same_zip() {
    local pair
    pair="$(mktemp -d "$UNINSTALL_WORK/zip.XXXXXX")"
    unzip -q "$1" -d "$pair/a" 2>/dev/null && unzip -q "$2" -d "$pair/b" 2>/dev/null \
        && diff -rq "$pair/a" "$pair/b" >/dev/null 2>&1
}

# Generated files can embed the HOME they were written for; compare with it swapped back.
uninstall_same_file() {
    local home_escaped
    if cmp -s "$1" "$2"; then return 0; fi
    case "$1" in *.zip) uninstall_same_zip "$1" "$2"; return ;; esac
    grep -qF -- "$UNINSTALL_REF" "$1" || return 1
    home_escaped="$(printf '%s' "$HOME" | sed 's/[&|\\]/\\&/g')"
    LC_ALL=C sed "s|$UNINSTALL_REF|$home_escaped|g" "$1" | cmp -s - "$2"
}

# Remove one path (relative to HOME) if it is still what this installer creates.
uninstall_path() {
    local ref="$UNINSTALL_REF/$1" real="$HOME/$1" link
    if uninstall_gone "$real"; then return 0; fi
    # Optional hook: true when another installer still needs this path (it reports why).
    if declare -F uninstall_held >/dev/null && uninstall_held "$1"; then return 0; fi
    if printf '%s' "$UNINSTALL_PROTECTED" | grep -qxF -- "$1"; then
        uninstall_keep "$real" "its hook entry is still registered"
    elif [ -L "$real" ]; then
        link="$(readlink "$real")"
        if [ -L "$ref" ] && { [ "$link" = "$(readlink "$ref")" ] || [ "$real" -ef "$ref" ]; }; then
            uninstall_remove "$real"
        elif [[ "$link" == "$UNINSTALL_ROOT/"* ]]; then
            uninstall_remove "$real"
        else
            uninstall_keep "$real" "links elsewhere: $link"
        fi
    elif [ -L "$ref" ]; then
        uninstall_keep "$real" "not a link created by this installer"
    elif [ -f "$real" ] && uninstall_same_file "$ref" "$real"; then
        uninstall_remove "$real"
    else
        uninstall_keep "$real" "differs from what this installer writes"
    fi
}

# ~/.agents/skills is shared by several tools: keep the link while another one uses it.
uninstall_agents_skill() {
    local name source dir user
    name="$(basename "$1")"
    source="$(readlink "$UNINSTALL_REF/$1")"
    for dir in $UNINSTALL_AGENTS_USERS; do
        case "$dir" in
            */prompts) user="$HOME/$dir/$name.md" ;;
            *) user="$HOME/$dir/$name" ;;
        esac
        if uninstall_gone "$user" || [ ! -L "$user" ]; then continue; fi
        if [ "$user" -ef "$source" ] || [ "$user" -ef "$source/SKILL.md" ]; then
            if ! uninstall_gone "$HOME/$1"; then
                uninstall_keep "$HOME/$1" "still used by ~/$dir"
            fi
            return 0
        fi
    done
    uninstall_path "$1"
}

# True when a folder holds no files or links, other than $2 (optional) and .DS_Store.
uninstall_dir_clear() {
    local entry
    while IFS= read -r entry; do
        if [ "$entry" != "${2:-}" ] && ! uninstall_gone "$entry"; then return 1; fi
    done < <(find "$1" ! -type d ! -name .DS_Store)
}

run_uninstall() {
    local spec config script rel dir link item files empty=()
    UNINSTALL_WORK="$(mktemp -d "${TMPDIR:-/tmp}/ai-kit-uninstall.XXXXXX")"
    trap 'rm -rf "$UNINSTALL_WORK"' EXIT
    UNINSTALL_REF="$UNINSTALL_WORK/home"
    UNINSTALL_PLAN="${AI_KIT_UNINSTALL_PLAN:-$UNINSTALL_WORK/plan}"
    UNINSTALL_PROTECTED=""
    files="$UNINSTALL_WORK/files"
    mkdir "$UNINSTALL_REF"
    touch "$UNINSTALL_PLAN"

    echo "==> Uninstalling $UNINSTALL_NAME (target: $TARGET$(if $DRY_RUN; then echo ', dry run'; fi))"
    if ! env -u XDG_CONFIG_HOME HOME="$UNINSTALL_REF" bash "$UNINSTALL_SELF" --target "$TARGET" \
        </dev/null >"$UNINSTALL_WORK/log" 2>&1; then
        echo "ERROR: could not work out what $UNINSTALL_NAME installs. Nothing was removed." >&2
        tail -n 20 "$UNINSTALL_WORK/log" >&2
        exit 1
    fi
    (cd "$UNINSTALL_REF" && find . \( -type f -o -type l \) | sed 's|^\./||' | LC_ALL=C sort) > "$files"

    # Hook entries go first, so a config never points at a script that is already gone.
    for spec in ${UNINSTALL_HOOKS[@]+"${UNINSTALL_HOOKS[@]}"}; do
        config="${spec%%|*}"
        script="${spec#*|}"
        if [ ! -f "$UNINSTALL_REF/$config" ] || ! grep -qF -- "$script" "$HOME/$config" 2>/dev/null; then
            continue
        fi
        if ! uninstall_edit_json "$HOME/$config" "the $(basename "$script") hook" "$script" "$UNINSTALL_HOOK_FILTER"; then
            UNINSTALL_PROTECTED="$UNINSTALL_PROTECTED$script"$'\n'
        fi
    done

    while IFS= read -r rel; do
        case "$rel" in
            .claude/settings.json|.cursor/hooks.json|.cursor/sandbox.json) ;; # shared configs
            .agents/skills/*|.gemini/config/plugins/*/plugin.json) ;;         # handled below
            *) uninstall_path "$rel" ;;
        esac
    done < "$files"

    while IFS= read -r rel; do
        uninstall_agents_skill "$rel"
    done < <(grep '^\.agents/skills/' "$files" || true)

    # Dangling links into this folder: skills or commands renamed or deleted since the install.
    while IFS= read -r dir; do
        for link in "$HOME/$dir"/*; do
            if [ -L "$link" ] && [ ! -e "$link" ] && [[ "$(readlink "$link")" == "$UNINSTALL_ROOT/"* ]] \
                && ! uninstall_gone "$link"; then
                uninstall_remove "$link"
            fi
        done
    done < <(cd "$UNINSTALL_REF" && find . -type l -exec dirname {} \; | sed 's|^\./||' | sort -u)

    if declare -F uninstall_extra >/dev/null; then uninstall_extra; fi

    # A plugin manifest can be shared (rules + skills): remove it with the last plugin file.
    while IFS= read -r rel; do
        if uninstall_gone "$HOME/$rel"; then continue; fi
        if uninstall_dir_clear "$(dirname "$HOME/$rel")" "$HOME/$rel"; then
            uninstall_path "$rel"
        else
            uninstall_keep "$HOME/$rel" "other files in this plugin still need it"
        fi
    done < <(grep '^\.gemini/config/plugins/.*/plugin\.json$' "$files" || true)

    while IFS= read -r dir; do
        if [ -d "$HOME/$dir" ] && uninstall_dir_clear "$HOME/$dir"; then empty+=("$HOME/$dir"); fi
    done < <(sed -n -E 's#^(\.gemini/config/plugins/[^/]+|\.gemini/plugins/[^/]+|\.gemini/gemini-app-uploads|\.claude-desktop-uploads)/.*#\1#p' "$files" | sort -u)

    if [ ${#empty[@]} -gt 0 ]; then
        echo "    Empty kit folders left in place (safe to delete by hand):"
        for item in "${empty[@]}"; do echo "      $item"; done
    fi
    if [ ${#UNINSTALL_BACKUPS[@]} -gt 0 ]; then
        echo "    Backups from earlier installs (not restored; move one back if you want it):"
        for item in "${UNINSTALL_BACKUPS[@]}"; do echo "      $item"; done
    fi
    if $DRY_RUN; then
        echo "==> Dry run: $UNINSTALL_REMOVED to remove, $UNINSTALL_KEPT to keep. Nothing was changed."
    else
        echo "==> $UNINSTALL_NAME: $UNINSTALL_REMOVED removed, $UNINSTALL_KEPT kept."
    fi
    if [ "$UNINSTALL_KEPT" -gt 0 ]; then
        echo "    For files kept as \"differs\": delete them by hand, or re-run the installer (it replaces them) and uninstall again."
    fi
}

if $UNINSTALL; then
    run_uninstall
    exit 0
fi
# <<< uninstall helpers <<<

require_jq_warn() {
    if ! command -v jq &> /dev/null; then
        echo ""
        echo "WARNING: jq is not installed. Cannot auto-update $1."
        echo "Install jq (brew install jq / apt install jq) and re-run, or add the entry manually."
        return 1
    fi
    return 0
}

# Print a file's content minus its leading YAML frontmatter block.
body_of() {
    awk 'NR==1 && $0=="---" {infm=1; next}
         infm==1            { if ($0=="---") infm=2; next }
         {print}' "$1"
}

STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT

# ======================================================================
# Canonical sources written to staging (Claude Code format)
# ======================================================================

echo "==> Preparing files..."

# ----------------------------------------------------------------------
# 1. /mr-triage command
# ----------------------------------------------------------------------
cat > "$STAGING/mr-triage.md" << 'MRTRIAGE_CMD_EOF'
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
3a. `has_reply=true` AND `fix_verified=false` → `MUST_FIX(CLAIMED_BUT_NOT_IMPLEMENTED)` — author said "fixed" but code shows otherwise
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

# ----------------------------------------------------------------------
# 2. mr-triage-fetcher agent
# ----------------------------------------------------------------------
cat > "$STAGING/mr-triage-fetcher.md" << 'MRTRIAGE_FETCHER_EOF'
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

# ----------------------------------------------------------------------
# 3. mr-triage-auto agent
# ----------------------------------------------------------------------
cat > "$STAGING/mr-triage-auto.md" << 'MRTRIAGE_AUTO_EOF'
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

# ----------------------------------------------------------------------
# 4. detect-mr-intent.sh — prompt-submit hook (Claude default dialect,
#    Cursor dialect via --json, Antigravity PreInvocation via --antigravity)
# ----------------------------------------------------------------------
cat > "$STAGING/detect-mr-intent.sh" << 'DETECT_INTENT_EOF'
#!/usr/bin/env bash
# detect-mr-intent.sh — suggests /mr-triage when the prompt mentions MRs.
# Modes:
#   (default)     Claude Code UserPromptSubmit dialect (hookSpecificOutput JSON)
#   --json        Cursor beforeSubmitPrompt dialect (top-level additional_context)
#   --antigravity Antigravity PreInvocationHookResult JSON

MODE="${1:-}"

noop_exit() {
  if [ "$MODE" = "--antigravity" ]; then
    echo '{}'
  fi
  exit 0
}

if [ "$MODE" = "--antigravity" ]; then
  command -v jq >/dev/null 2>&1 || noop_exit
  INPUT=$(cat)
  INV_NUM=$(printf '%s' "$INPUT" | jq -r '.invocationNum // 0' 2>/dev/null || echo "0")
  [ "$INV_NUM" != "0" ] && noop_exit
  PROMPT=$(printf '%s' "$INPUT" | jq -r '.lastUserInput // .prompt // .user_input // .message // empty' 2>/dev/null)
else
  PROMPT=$(jq -r '.prompt // .user_input // .message // empty' 2>/dev/null || echo "")
fi

if [ -z "$PROMPT" ]; then
  noop_exit
fi

NOTE="SYSTEM NOTE: User prompt is about MR/merge request review or triage. Proactively invoke the mr-triage skill if the user wants to triage or respond to MR review threads."

if printf '%s' "$PROMPT" | grep -qiE \
  'merge.{0,3}request|mr.{0,3}triage|/mr-triage|![0-9]+|\bMR\b.{0,20}(comment|thread|review|triage)|(comment|thread|review|triage).{0,20}\bMR\b|balas.{0,15}reviewer|thread.{0,15}(belum|unresolved)|(review|triage).{0,10}thread'; then
  if [ "$MODE" = "--antigravity" ]; then
    jq -n --arg msg "$NOTE" '{
      injectSteps: [{systemMessage: {systemMessage: $msg}}],
      terminationBehavior: ""
    }'
  elif [ "$MODE" = "--json" ]; then
    printf '%s' "$NOTE" | jq -Rs '{additional_context: .}'
  else
    printf '{"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": "%s"}}\n' "$NOTE"
  fi
else
  noop_exit
fi

exit 0
DETECT_INTENT_EOF
chmod +x "$STAGING/detect-mr-intent.sh"

# ----------------------------------------------------------------------
# 5. mr-triage-preflight.sh — shared by all targets (called from the
#    fetcher logic; tool-agnostic)
# ----------------------------------------------------------------------
cat > "$STAGING/mr-triage-preflight.sh" << 'PREFLIGHT_EOF'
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
chmod +x "$STAGING/mr-triage-preflight.sh"

# ======================================================================
# Target installs
# ======================================================================

# ----------------------------------------------------------------------
# Claude Code — original full-parity layout
# ----------------------------------------------------------------------
install_claude() {
    local CLAUDE_DIR="$HOME/.claude"

    echo "==> [claude] Installing files..."
    mkdir -p "$CLAUDE_DIR/scripts" "$CLAUDE_DIR/agents" "$CLAUDE_DIR/commands"
    cp "$STAGING/mr-triage.md"          "$CLAUDE_DIR/commands/mr-triage.md"
    cp "$STAGING/mr-triage-fetcher.md"  "$CLAUDE_DIR/agents/mr-triage-fetcher.md"
    cp "$STAGING/mr-triage-auto.md"     "$CLAUDE_DIR/agents/mr-triage-auto.md"
    cp "$STAGING/detect-mr-intent.sh"   "$CLAUDE_DIR/scripts/detect-mr-intent.sh"
    cp "$STAGING/mr-triage-preflight.sh" "$CLAUDE_DIR/scripts/mr-triage-preflight.sh"
    echo "    Done."

    echo "==> [claude] Updating settings.json..."
    local SETTINGS_FILE="$CLAUDE_DIR/settings.json"
    if [ ! -f "$SETTINGS_FILE" ]; then
        echo '{}' > "$SETTINGS_FILE"
    fi

    if ! require_jq_warn "$SETTINGS_FILE"; then
        echo "Manually add this to ~/.claude/settings.json under hooks.UserPromptSubmit[0].hooks:"
        echo '  {"type":"command","command":"~/.claude/scripts/detect-mr-intent.sh","timeout":5}'
        return 0
    fi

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
}

# ----------------------------------------------------------------------
# opencode — command + subagents + chat.message plugin (full parity)
# ----------------------------------------------------------------------
install_opencode() {
    local OC_DIR="$HOME/.config/opencode"

    echo "==> [opencode] Installing command + subagents..."
    mkdir -p "$OC_DIR/commands" "$OC_DIR/agents" "$OC_DIR/scripts" "$OC_DIR/plugins"

    # Command: swap frontmatter, keep body ($ARGUMENTS works in opencode commands)
    {
        printf -- '---\ndescription: Triage unresolved GitLab MR threads — classify MUST_FIX, CONSIDER, WONT_FIX with code verification and business context\n---\n\n'
        body_of "$STAGING/mr-triage.md"
    } > "$OC_DIR/commands/mr-triage.md"

    # Subagents: swap frontmatter (mode: subagent), retarget preflight path
    {
        printf -- '---\ndescription: Fetches GitLab MR threads, loads business context, and enriches with code snippets for the mr-triage workflow. Returns structured JSON.\nmode: subagent\n---\n\n'
        body_of "$STAGING/mr-triage-fetcher.md" \
          | sed 's|~/.claude/scripts/mr-triage-preflight.sh|~/.config/opencode/scripts/mr-triage-preflight.sh|g'
    } > "$OC_DIR/agents/mr-triage-fetcher.md"

    {
        printf -- '---\ndescription: Autonomous mr-triage agent for --auto mode. Classifies threads, auto-publishes WONT_FIX replies, and reports MUST_FIX/CONSIDER without user interaction.\nmode: subagent\n---\n\n'
        body_of "$STAGING/mr-triage-auto.md"
    } > "$OC_DIR/agents/mr-triage-auto.md"

    cp "$STAGING/mr-triage-preflight.sh" "$OC_DIR/scripts/mr-triage-preflight.sh"
    echo "    Done: $OC_DIR/commands/mr-triage.md, $OC_DIR/agents/mr-triage-{fetcher,auto}.md"

    echo "==> [opencode] Writing plugins/mr-triage-intent.js..."
    cat > "$OC_DIR/plugins/mr-triage-intent.js" << PLUGIN_EOF
// Suggests /mr-triage when the user's message is about MR review/triage.
const INTENT_RE = /merge.{0,3}request|mr.{0,3}triage|\/mr-triage|!\d+|\bMR\b.{0,20}(comment|thread|review|triage)|(comment|thread|review|triage).{0,20}\bMR\b|balas.{0,15}reviewer|thread.{0,15}(belum|unresolved)|(review|triage).{0,10}thread/i

export const MrTriageIntentPlugin = async () => {
  return {
    "chat.message": async (input, output) => {
      try {
        const text = output.parts
          .filter((p) => p.type === "text")
          .map((p) => p.text ?? "")
          .join("\n")
        if (!text || !INTENT_RE.test(text)) return
        output.parts.push({
          type: "text",
          text: "SYSTEM NOTE: User prompt is about MR/merge request review or triage. Proactively invoke the mr-triage workflow if the user wants to triage or respond to MR review threads.",
        })
      } catch {
        // never break the chat flow on hook failure
      }
    },
  }
}
PLUGIN_EOF
    echo "    Done: $OC_DIR/plugins/mr-triage-intent.js"

    cat <<'OC_DONE'

[opencode] Required external setup (NOT auto-installed):
  1. GITLAB_TOKEN — export it in your shell or set "env" via shell profile.
  2. MCP server — register gitlab-communication-server in opencode.json:
       { "mcp": { "gitlab-communication-server": { "type": "local", "command": [...], "enabled": true } } }
     Without it, /mr-triage falls back to the GitLab REST API (still needs GITLAB_TOKEN).
  3. jq — used by the preflight script.
OC_DONE
}

# ----------------------------------------------------------------------
# Cursor — single inlined command + beforeSubmitPrompt hook.
# Cursor has no custom sub-agents, so the fetcher/auto logic is merged
# into one command document.
# ----------------------------------------------------------------------
write_single_agent_command() {
    cat > "$1" << 'CURSOR_CMD_EOF'
# /mr-triage (single-agent)

Triage unresolved GitLab MR review threads — classify `MUST_FIX`, `CONSIDER`, or `WONT_FIX` with code verification and business-context awareness.

**Input:** the MR ID or URL from the user's message (flags: `--auto`, `--dry-run`). If none was provided, ASK: "Which MR ID or URL?"

## Constraints
- Platform: GITLAB only. GitHub is not supported — abort if a GitHub URL is given.
- Replies: English only.
- Reply-and-resolve are coupled: every posted reply also resolves the thread in the same action.
- Thread resolution: only after explicit user confirmation (interactive mode). In `--auto` mode you are authorized to auto-resolve WONT_FIX threads.
- Exclude the MR author's own comments from the reviewer thread set, unless the author started a thread with a question (heuristic below).
- All MCP write calls retry up to 2× with 1s/3s backoff on transient errors.

## Dispatch Table
| Method | Post Reply | Resolve |
|---|---|---|
| GITLAB/MCP | `create_draft_note(project_id, mr_iid, discussion_id, body)` then `bulk_publish_draft_notes` | `resolve_merge_request_thread(project_id, mr_iid, discussion_id, resolved=true)` |
| GITLAB/API | `POST /api/v4/projects/{url-encoded-path}/merge_requests/{iid}/discussions/{discussion_id}/notes` body: `{body: text}` | `PUT .../discussions/{discussion_id}` body: `{resolved: true}` |

## Mode Dispatch
- `dry_run=true` IF input contains `--dry-run`, ELSE `false`
- `mode=AUTO` IF input contains `--auto`, ELSE `INTERACTIVE`
- `mr_args` = input with flags stripped
- `--dry-run` is only valid with `--auto`. Otherwise STOP with an error.

Run PHASE 1 → PHASE 2 → PHASE 3. Then:
- `mode=INTERACTIVE` → follow PHASE 4 (one question per assistant turn).
- `mode=AUTO` → follow PHASE A autonomously (zero user interaction).

---

## PHASE 1: Preflight, Fetch & Enrich (do all of this yourself)

**1. Preflight.** Run `[Bash]: ~/.cursor/hooks/mr-triage-preflight.sh {mr_args}`.
IF output JSON contains `"error"` → show it and stop.
PARSE → `{host, project_path, mr_iid, fetch_method, has_token, has_bbflow_decisions, has_bbflow_features, has_rules}`.
IF `fetch_method == "API"` AND `has_token=false` → STOP: "GITLAB_TOKEN env var missing — set it or register the gitlab-communication-server MCP."

**2. Fetch threads (paginated).**
MCP (default): loop `page=1, per_page=100` until a batch returns < 100 results; concatenate. Also call `get_merge_request(project_id, mr_iid)` once for `{mr_title, mr_author, mr_iid, mr_url}`.
API fallback: `GET /api/v4/projects/{url-encoded-path}/merge_requests/{iid}/discussions?per_page=100&page={N}` header `PRIVATE-TOKEN: $GITLAB_TOKEN`.
Retry transient failures up to 2× (1s/3s backoff), then abort with the error.

MAP each discussion → `{id, file_path=position.new_path, line_number=position.new_line, reviewer_username=notes[0].author.username, reviewer_body=notes[0].body, notes[], mr_author}`
`is_resolved` = `true` iff EVERY note satisfies `(!note.resolvable || note.resolved)`; discussions with no resolvable notes are treated as `false`.

FILTER (in order): drop system notes; drop resolved; drop threads started by `mr_author` whose body is NOT a question (question heuristic: contains `?`, `wdyt`, `thoughts`, `feedback`, `input?`, or starts with `should we` / `would it` / `can we`). GROUP by `created_at DESC`; keep the top group (latest review round) as `threads[]`.

**3. Load business context.** `[PARALLEL]`:
- IF `has_bbflow_decisions`: read `.bbflow/codebase/business-decisions.md` → `sources["decisions"]`
- IF `has_bbflow_features`: per `thread.file_path` → infer feature name → read `.bbflow/codebase/features/{feature}.md` → `sources["feature:{name}"]`
- IF `has_rules`: glob `.claude/rules/*.md` and read each → `sources["rule:{file}"]`

IF 0 sources found, auto-discover candidates in the repo root: `README.md`, `AGENTS.md`, `.cursorrules`, `.cursor/rules/**/*.{md,mdc}`, `docs/**/*.md`, `adr/**/*.md`, `decisions/**/*.md`, `rfcs/**/*.md` (cap 30). Show numbered previews (first H1) and ask which to load ("1,3" / "all" / "manual" / "skip"). Load selections fully (cap 50 KB/file) into `sources["doc:{relative_path}"]`.

Build structured `conflicts[]` when two sources disagree on the same topic: `{topic, affected_keywords[], source_a, statement_a, source_b, statement_b}`. Do NOT resolve conflicts here — surface them (interactive mode asks the user later; auto mode treats unresolved conflicts as CONSIDER).

**4. Enrich each thread.** `[PARALLEL]` batch-read: for threads with `file_path` + `line_number`: read `offset=max(0,line_number-15), limit=60` → `code_snippet` (dedupe by `(file_path, offset)`).
Per thread (serial):
- `has_reply` = any author-note matches `/(fixed|addressed|done|resolved|updated|applied|pushed|PTAL|good catch|✅|fixed in [a-f0-9]{7,})/i`
- `reviewer_nit` = body matches `/minor|nit|up to you|🟡/i`
- `core_claim` = what-is-claimed, file referenced, functions/vars mentioned
- `fix_verified`: `null` if `has_reply=false` or no snippet or runtime-only claim; `true` if snippet shows issue gone; `false` if snippet still contains the exact flagged issue.

---

## PHASE 2: Classify Each Thread (first match wins)

1. Reviewer references function/var **not present in actual code** → `WONT_FIX(STALE_PREMISE)`
2. Reviewer assumes behavior **not occurring in actual code** → `WONT_FIX(STALE_PREMISE)`
3. `has_reply=true` AND `fix_verified=true` → `WONT_FIX(ALREADY_FIXED)`
3a. `has_reply=true` AND `fix_verified=false` → `MUST_FIX(CLAIMED_BUT_NOT_IMPLEMENTED)`
3b. `has_reply=true` AND `fix_verified=null` → `WONT_FIX(ALREADY_FIXED)` + "runtime-only, cannot verify from code"
4. Body substring-matches a `sources` keyword/content AND no conflict covers it → `WONT_FIX(BUSINESS_DECISION)` — cite source + ±200 char matching window
5. Body matches unresolved-conflict `affected_keywords` → `CONSIDER` (LOW confidence, "needs team alignment")
6. Out-of-MR-scope tests/refactor/cleanup → `WONT_FIX(FOLLOW_UP_TASK)`
7. `reviewer_nit=true` → `CONSIDER`
8. Valid improvement, no production risk → `CONSIDER`
9. Bug with correct premise, impacts production behavior → `MUST_FIX`

Confidence: HIGH (code verified + context loaded + no conflicts); MEDIUM (no context, or skipped conflict); max MEDIUM with 0 sources; LOW for runtime-only claims.

---

## PHASE 3: Triage Report
```
# MR Triage Report
**MR:** !{iid} — {title} | **Unresolved:** {N} | **Date:** {date} | **Mode:** INTERACTIVE|AUTO[ --dry-run]

| 🔴 MUST_FIX | 🟡 CONSIDER | ✅ WONT_FIX |
|---|---|---|
| {N} | {N} | {N} |

### Thread #{N}: {summary}
File `path:line` | Verdict {verdict}({sub-reason}) | Confidence {level}
Claim: {...} | Code: {...} | Context: {...} | Action: {... or draft reply}
```

---

## PHASE 4: Interactive Processing (INTERACTIVE mode)

**HARD RULE — one question per assistant turn:** emit exactly ONE thread header + ONE question per assistant turn, then STOP and wait. Never combine threads in one response.

Resolved-thread guard: if `thread.is_resolved=true`, never post or resolve — you may still implement the code fix; say "(thread already resolved on GitLab — only the code fix will be applied)".

For each thread in order MUST_FIX → CONSIDER → WONT_FIX, show header (summary, file:line, verdict, confidence, claim, code state), then:

- **MUST_FIX:** suggest primary fix (+ alternative if meaningfully different). ASK `(1) Implement fix (2) Discuss (3) Skip`. On implement: edit the file → re-read edited lines to verify → if verified and unresolved, ASK "Post reply + resolve? (yes/no)" → if yes use Dispatch Table. If not verified, warn and re-offer options.
- **CONSIDER:** show draft reply + suggested improvement. ASK `(1) Implement + post reply + resolve (2) Post reply + resolve (3) Discuss (4) Skip`.
- **WONT_FIX:** show draft reply. ASK `(1) Post reply + resolve (2) Modify reply (3) Skip`.

Reply templates: `STALE_PREMISE` → "This reference appears stale — {x} doesn't match current code."; `ALREADY_FIXED` → "Already addressed — {what the code shows}. Closing."; `BUSINESS_DECISION` → "Intentional per {source}: {statement}."; `FOLLOW_UP_TASK` → "Valid point, out of scope for this MR — will track separately.".

Retry policy: on MCP write failure, retry 2× (1s/3s); then offer "(1) Retry once more (2) Skip this thread".

Final summary:
```
Replies — Posted: {N} | Modified: {N} | Skipped: {N} | Resolved: {N}
Fixes   — Implemented: {N} | Post-discussion: {N} | Skipped: {N}
```

---

## PHASE A: Autonomous Processing (AUTO mode, zero questions)

1. Classify per PHASE 2.
2. Unless dry-run: list drafts (`list_draft_notes`), delete ONLY drafts tagged with the hidden marker `<!-- mr-triage-auto -->` (never touch others).
3. Generate WONT_FIX reply text per templates above; append `\n\n<!-- mr-triage-auto -->` marker to every body.
   - Dry-run: store replies as previews, skip ALL writes.
   - Otherwise: `[PARALLEL]` create draft notes × N, then `bulk_publish_draft_notes`, then `[PARALLEL]` resolve × N WONT_FIX threads.
   - Collect failures into `failed_ops[]` after retries exhausted.
4. Return the auto-report:
   - Normal: counts table + "Auto-Resolved" list (reply posted & resolved, confidence) + "Needs Manual Action" (MUST_FIX with fix suggestion, CONSIDER with confidence) + failed ops. Point to `/mr-triage {mr_iid}` (without --auto) for manual handling.
   - Dry-run: same but titled "DRY RUN", showing reply previews under "Would Auto-Resolve", ending with "🧪 DRY RUN — nothing was posted to GitLab."
CURSOR_CMD_EOF
}

install_cursor() {
    local CURSOR_DIR="$HOME/.cursor"

    echo "==> [cursor] Installing inlined /mr-triage command..."
    mkdir -p "$CURSOR_DIR/commands" "$CURSOR_DIR/hooks"

    write_single_agent_command "$CURSOR_DIR/commands/mr-triage.md"
    echo "    Done: $CURSOR_DIR/commands/mr-triage.md"

    echo "==> [cursor] Installing hook scripts..."
    cp "$STAGING/mr-triage-preflight.sh" "$CURSOR_DIR/hooks/mr-triage-preflight.sh"
    cp "$STAGING/detect-mr-intent.sh"    "$CURSOR_DIR/hooks/detect-mr-intent.sh"
    chmod +x "$CURSOR_DIR/hooks/"*.sh
    echo "    Done."

    echo "==> [cursor] Updating hooks.json..."
    local HOOKS_FILE="$CURSOR_DIR/hooks.json"
    if [ ! -f "$HOOKS_FILE" ]; then
        echo '{"version":1,"hooks":{}}' > "$HOOKS_FILE"
    fi

    if ! require_jq_warn "$HOOKS_FILE"; then
        echo "Manually add this to ~/.cursor/hooks.json under hooks.beforeSubmitPrompt:"
        echo "  {\"command\": \"$CURSOR_DIR/hooks/detect-mr-intent.sh --json\"}"
        return 0
    fi

    if jq -e '.hooks.beforeSubmitPrompt[]? | select((.command // "") | contains("detect-mr-intent"))' "$HOOKS_FILE" > /dev/null 2>&1; then
        echo "    Hook already exists, skipping."
    else
        UPDATED=$(jq --arg cmd "$CURSOR_DIR/hooks/detect-mr-intent.sh --json" '
            .hooks.beforeSubmitPrompt = ((.hooks.beforeSubmitPrompt // []) + [{"command": $cmd}])
        ' "$HOOKS_FILE")
        echo "$UPDATED" > "$HOOKS_FILE"
        echo "    Hook added to hooks.json (beforeSubmitPrompt)."
    fi

    cat <<'CURSOR_DONE'

[cursor] Limitations vs Claude/opencode:
  - No custom sub-agents: fetcher/auto logic runs inline in one command.
  - beforeSubmitPrompt injects context only (cannot force reply placement).

[cursor] Required external setup (NOT auto-installed):
  1. GITLAB_TOKEN — export it in your shell.
  2. MCP server — register gitlab-communication-server in ~/.cursor/mcp.json.
     Without it, /mr-triage falls back to the GitLab REST API (still needs GITLAB_TOKEN).
  3. jq — used by the hook & preflight scripts.
  Restart Cursor to activate hooks.
CURSOR_DONE
}

# ----------------------------------------------------------------------
# Antigravity — plugin (skill + 2 subagents + PreInvocation hook)
# ----------------------------------------------------------------------
install_antigravity() {
    local PLUGIN_DIR="$HOME/.gemini/config/plugins/mr-triage"
    local PREFLIGHT_PATH="$PLUGIN_DIR/skills/mr-triage/scripts/mr-triage-preflight.sh"

    echo "==> [antigravity] Installing plugin at $PLUGIN_DIR..."
    mkdir -p "$PLUGIN_DIR/skills/mr-triage/scripts" "$PLUGIN_DIR/agents" "$PLUGIN_DIR/hooks"

    cat > "$PLUGIN_DIR/plugin.json" << 'PLUGIN_EOF'
{
  "name": "mr-triage",
  "displayName": "MR Triage",
  "version": "1.0.0",
  "description": "Triage unresolved GitLab Merge Request review threads into MUST_FIX, CONSIDER, or WONT_FIX with code verification and business context.",
  "suggestedPrompts": [
    "Triage unresolved threads on GitLab MR !123",
    "Run /mr-triage --auto --dry-run on my current MR",
    "Classify MR review feedback against repo business decisions"
  ]
}
PLUGIN_EOF

    cp "$STAGING/mr-triage.md" "$PLUGIN_DIR/skills/mr-triage/SKILL.md"
    cp "$STAGING/mr-triage-preflight.sh" "$PREFLIGHT_PATH"
    chmod +x "$PREFLIGHT_PATH"

    {
        cat << 'FETCHER_FM_EOF'
---
name: mr-triage-fetcher
description: Fetches GitLab MR threads, loads business context, and enriches with code snippets for the mr-triage workflow. Runs Steps 0–3 autonomously and returns structured JSON for the orchestrator to classify.
subagent: true
mainAgent: false
tools: [read_file, run_command, manage_task]
---

FETCHER_FM_EOF
        body_of "$STAGING/mr-triage-fetcher.md" \
            | sed "s|~/.claude/scripts/mr-triage-preflight.sh|$PREFLIGHT_PATH|g"
    } > "$PLUGIN_DIR/agents/mr-triage-fetcher.md"

    {
        cat << 'AUTO_FM_EOF'
---
name: mr-triage-auto
description: Autonomous mr-triage agent for --auto mode. Classifies threads, auto-publishes WONT_FIX replies, and reports MUST_FIX/CONSIDER without user interaction.
subagent: true
mainAgent: false
tools: [read_file, run_command, manage_task, invoke_subagent, manage_subagents, send_message]
---

AUTO_FM_EOF
        body_of "$STAGING/mr-triage-auto.md"
    } > "$PLUGIN_DIR/agents/mr-triage-auto.md"

    cp "$STAGING/detect-mr-intent.sh" "$PLUGIN_DIR/hooks/detect-mr-intent.sh"
    chmod +x "$PLUGIN_DIR/hooks/detect-mr-intent.sh"

    cat > "$PLUGIN_DIR/hooks.json" << 'HOOKS_EOF'
{
  "mr-triage-intent": {
    "PreInvocation": [
      {
        "type": "command",
        "command": "./hooks/detect-mr-intent.sh --antigravity",
        "timeout": 5
      }
    ]
  }
}
HOOKS_EOF

    echo "    Done: $PLUGIN_DIR"

    cat <<'AGY_DONE'

[antigravity] Required external setup (NOT auto-installed):
  1. GITLAB_TOKEN — export it in your shell profile (needed for REST API fallback).
  2. MCP server — register gitlab-communication-server in ~/.gemini/config/mcp_config.json.
     Without it, /mr-triage falls back to the GitLab REST API (still needs GITLAB_TOKEN).
  3. jq — used by the hook & preflight scripts.
AGY_DONE
    echo "==> [antigravity] Linking T3 Code profiles to the plugin folder..."
    link_t3_antigravity_plugins
}

# ----------------------------------------------------------------------
# Codex, Gemini CLI, Gemini.app — the single inlined command (no sub-agents, no hooks).
# Step 0 runs the preflight from a shared copy, because those tools have no ~/.cursor/hooks folder.
# ----------------------------------------------------------------------
MR_SHARED_DIR="$HOME/.config/ai-kit/mr-triage"
GEMINI_APP_UPLOADS_DIR="$HOME/.gemini/gemini-app-uploads"
STAMP="$(date +%Y%m%d-%H%M%S)"

# Write $1 (a temp file) to $2 unless $2 already has the same content.
replace_if_changed() {
    local tmp="$1"
    local target="$2"
    mkdir -p "$(dirname "$target")"
    if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        echo "    Already up to date: $target"
        return 0
    fi
    if [ -L "$target" ]; then
        rm -f "$target"
    elif [ -e "$target" ]; then
        echo "    Backing up existing file → ${target}.bak-${STAMP}"
        mv "$target" "${target}.bak-${STAMP}"
    fi
    mv "$tmp" "$target"
    echo "    Written: $target"
}

# The command body with Gemini-safe text: "!{" would be read as a shell injection by Gemini CLI.
portable_command_body() {
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/mr-triage-body.XXXXXX")"
    write_single_agent_command "$tmp"
    sed -e "s|~/.cursor/hooks/mr-triage-preflight.sh|~/.config/ai-kit/mr-triage/mr-triage-preflight.sh|g" \
        -e 's/!{/! {/g' "$tmp"
    rm -f "$tmp"
}

install_shared_preflight() {
    mkdir -p "$MR_SHARED_DIR"
    cp "$STAGING/mr-triage-preflight.sh" "$MR_SHARED_DIR/mr-triage-preflight.sh"
    chmod +x "$MR_SHARED_DIR/mr-triage-preflight.sh"
    echo "    Preflight: $MR_SHARED_DIR/mr-triage-preflight.sh"
}

install_codex() {
    local target="$HOME/.codex/prompts/mr-triage.md"
    local tmp
    echo "==> [codex] Installing /prompts:mr-triage..."
    tmp="$(mktemp "${TMPDIR:-/tmp}/mr-triage-codex.XXXXXX")"
    portable_command_body > "$tmp"
    replace_if_changed "$tmp" "$target"
    echo "    Best-effort: no sub-agents and no prompt hook on Codex. The command runs inline."
}

install_gemini() {
    local target="$HOME/.gemini/commands/mr-triage.toml"
    local body tmp
    echo "==> [gemini] Installing /mr-triage custom command..."
    body="$(portable_command_body)"
    case "$body" in
        *"'''"*) echo "ERROR: mr-triage command text contains triple single quotes; cannot write a TOML literal string." >&2; exit 1 ;;
    esac
    tmp="$(mktemp "${TMPDIR:-/tmp}/mr-triage-gemini.XXXXXX")"
    printf 'description = "%s"\nprompt = '"'''"'\n%s'"'''"'\n' \
        "Triage unresolved GitLab MR review threads into MUST_FIX, CONSIDER, or WONT_FIX." "$body" > "$tmp"
    replace_if_changed "$tmp" "$target"
    echo "    Best-effort: no sub-agents and no prompt hook on Gemini CLI. The command runs inline."
}

write_gemini_app_upload_zip() {
    local name="$1"
    local source_dir="$2"
    local dest="$GEMINI_APP_UPLOADS_DIR/$name.zip"
    local tmp
    if ! command -v zip >/dev/null 2>&1; then
        echo "      WARNING: zip is missing. Upload this folder instead: $source_dir"
        return 0
    fi
    mkdir -p "$GEMINI_APP_UPLOADS_DIR"
    tmp="${dest}.tmp-${STAMP}"
    rm -f "$tmp"
    (
        cd "$source_dir" || exit 1
        zip -qr -X "$tmp" . -x '*.DS_Store' -x '__MACOSX/*'
    )
    mv "$tmp" "$dest"
    echo "      Upload zip → $dest"
}


install_gemini_app() {
    local stage
    echo "==> [gemini-app] Packaging mr-triage for upload..."
    stage="$(mktemp -d "${TMPDIR:-/tmp}/mr-triage-gemini-app.XXXXXX")"
    mkdir -p "$stage/mr-triage"
    {
        printf -- '---\nname: mr-triage\ndescription: Triage unresolved GitLab MR review threads into MUST_FIX, CONSIDER, or WONT_FIX.\n---\n\n'
        portable_command_body
    } > "$stage/mr-triage/SKILL.md"
    write_gemini_app_upload_zip "mr-triage" "$stage/mr-triage"
    rm -rf "$stage"
    echo "    Best-effort: no sub-agents and no hook. Upload it in Customize → Skills → Create → Upload."
}

# ----------------------------------------------------------------------
echo "==> Installing mr-triage (target: $TARGET)"
# ----------------------------------------------------------------------

has_target claude      && install_claude
has_target opencode    && install_opencode
has_target cursor      && install_cursor
has_target antigravity && install_antigravity
has_target codex       && install_codex
has_target gemini      && install_gemini
has_target gemini-app  && install_gemini_app
if has_target codex || has_target gemini || has_target gemini-app; then
    install_shared_preflight
fi

if has_target claude-desktop; then
    echo "    not applicable: claude-desktop (mr-triage is a hook and a slash command; Claude Desktop has neither, and nothing is uploaded)"
fi

if has_target claude; then
cat <<'EOF_CLAUDE_DONE'

[claude] Required external setup (NOT auto-installed):
  1. GITLAB_TOKEN — set in ~/.claude/settings.json under "env":
       "env": { "GITLAB_TOKEN": "glpat-xxxxxxxxxxxx" }
     OR export it in your shell.
  2. MCP server gitlab-communication-server — must be registered
     (~/.mcp.json or ~/.claude.json). Without it, falls back to REST API.
  3. jq — used by the preflight & hook scripts.

Usage:
  /mr-triage <mr-id-or-url>             # interactive, thread-by-thread
  /mr-triage --auto <mr-id>             # autonomous WONT_FIX auto-resolve
  /mr-triage --auto --dry-run <mr-id>   # preview, no posts
EOF_CLAUDE_DONE
fi

echo ""
echo "==> Done!"
