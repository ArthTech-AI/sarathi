#!/bin/bash
# hooks/project-setup.sh — SessionStart hook: first-run project setup for marketplace installs.
#
# Runs on every SessionStart. Checks for marker file .claude/.toolkit-setup-done.
# If missing (or version is stale): creates CLAUDE.md from template, injects managed block,
# and ignores the toolkit's state files.
#
# It never modifies a file git tracks: a tracked CLAUDE.md or .gitignore that
# changes under the user makes the next /fix refuse ("Uncommitted changes
# present"). So the ignores go to the repository's .git/info/exclude (local,
# never committed), and a tracked CLAUDE.md is left alone with a one-line note.
#
# Templates are read from ${CLAUDE_PLUGIN_ROOT}/templates/ (bundled with the plugin).

set -euo pipefail

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
# Toolkit code only through the ONE resolver (OD-47).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl
PLUGIN_ROOT="${ARTH_TK_ROOT:-}"
MARKER_FILE="$PROJECT_DIR/.claude/.toolkit-setup-done"

# Exit silently when there is no toolkit root (not running from a plugin/install)
if [ -z "$PLUGIN_ROOT" ]; then
    exit 0
fi

TEMPLATES_DIR="$PLUGIN_ROOT/templates"
TEMPLATE_CLAUDE="$TEMPLATES_DIR/CLAUDE.md.template"
TEMPLATE_BLOCK="$TEMPLATES_DIR/CLAUDE.md.managed-block"

# Exit silently if templates are not bundled
if [ ! -f "$TEMPLATE_CLAUDE" ] || [ ! -f "$TEMPLATE_BLOCK" ]; then
    exit 0
fi

# Read toolkit version from VERSION file (bundled alongside plugin)
TOOLKIT_VERSION="0.0.0"
if [ -f "$PLUGIN_ROOT/VERSION" ]; then
    TOOLKIT_VERSION=$(cat "$PLUGIN_ROOT/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "0.0.0")
fi

MANAGED_START="<!-- >>> claude-agents toolkit (DO NOT EDIT THIS BLOCK) >>> -->"
MANAGED_END="<!-- <<< claude-agents toolkit <<< -->"
GITIGNORE_START="# >>> claude-agents managed (DO NOT EDIT THIS BLOCK) >>>"

# Check marker file — skip SETUP if current version is already done
SETUP_NEEDED=true
if [ -f "$MARKER_FILE" ]; then
    STORED_VERSION=$(cat "$MARKER_FILE" 2>/dev/null | tr -d '[:space:]' || echo "")
    if [ "$STORED_VERSION" = "$TOOLKIT_VERSION" ]; then
        SETUP_NEEDED=false
    fi
fi

# ---------------------------------------------------------------------------
# Project setup (only runs if setup is needed — no licence key required)
# ---------------------------------------------------------------------------

if ! $SETUP_NEEDED; then
    exit 0
fi

CLAUDE_MD="$PROJECT_DIR/CLAUDE.md"
GITIGNORE="$PROJECT_DIR/.gitignore"

# Succeeds when PATH (relative to the project) is tracked by git.
is_tracked() {
    git -C "$PROJECT_DIR" ls-files --error-unmatch -- "$1" >/dev/null 2>&1
}

# OD-64: a CLAUDE.md that is a symbolic link (dangling or untracked) is never written through; steps 1-2 then act on /dev/null.
arth_tk_proj_writable "$CLAUDE_MD" || CLAUDE_MD=/dev/null
# 1. Create CLAUDE.md from template if it doesn't exist (never overwrite existing)
if [ ! -f "$CLAUDE_MD" ]; then
    PROJECT_NAME=$(basename "$PROJECT_DIR")
    sed "s/{{PROJECT_NAME}}/$PROJECT_NAME/g" "$TEMPLATE_CLAUDE" > "$CLAUDE_MD"
fi

# 2. Inject managed block into CLAUDE.md if missing, or update if version is stale.
#    A CLAUDE.md git tracks is never modified (it would dirty the work tree).
CLAUDE_MD_TRACKED=false
if [ -f "$CLAUDE_MD" ] && is_tracked CLAUDE.md; then
    CLAUDE_MD_TRACKED=true
    if ! grep -qF "$MANAGED_START" "$CLAUDE_MD"; then
        echo "claude-agents: CLAUDE.md is tracked by git, so the toolkit section was not added. To add it, copy $TEMPLATE_BLOCK into CLAUDE.md."
    fi
fi
if [ -f "$CLAUDE_MD" ] && ! $CLAUDE_MD_TRACKED; then
    BLOCK_CONTENT=$(cat "$TEMPLATE_BLOCK")
    NEW_BLOCK=$(printf '%s\n<!-- version: %s -->\n%s\n%s' \
        "$MANAGED_START" "$TOOLKIT_VERSION" "$BLOCK_CONTENT" "$MANAGED_END")

    if ! grep -qF "$MANAGED_START" "$CLAUDE_MD"; then
        # Block missing — append it
        printf '\n\n%s\n' "$NEW_BLOCK" >> "$CLAUDE_MD"
    else
        # Block exists — update if version changed
        EXISTING_VERSION=$(grep -o '<!-- version: [^>]* -->' "$CLAUDE_MD" 2>/dev/null | head -1 | sed 's/<!-- version: //;s/ -->//' | tr -d '[:space:]' || echo "")
        if [ "$EXISTING_VERSION" != "$TOOLKIT_VERSION" ]; then
            # Replace block contents between markers
            tmp=$(mktemp)
            in_block=false
            wrote_block=false
            while IFS= read -r line; do
                if echo "$line" | grep -qF "$MANAGED_START"; then
                    in_block=true
                    printf '%s\n' "$NEW_BLOCK" >> "$tmp"
                    wrote_block=true
                    continue
                fi
                if echo "$line" | grep -qF "$MANAGED_END"; then
                    in_block=false
                    continue
                fi
                if ! $in_block; then
                    echo "$line" >> "$tmp"
                fi
            done < "$CLAUDE_MD"
            mv "$tmp" "$CLAUDE_MD"
        fi
    fi
fi

# 3. Ignore the toolkit's state files.
#    In a git work tree they go to .git/info/exclude, never to .gitignore
#    (which is usually tracked). Outside git, .gitignore is written as before.
GITIGNORE_BLOCK=$(printf '%s\n.claude/.toolkit-last-seen-sha\n.claude/.toolkit-setup-done\n.claude/.claude-agents.conf\n%s' \
    "$GITIGNORE_START" "# <<< claude-agents managed <<<")
IGNORE_FILE="$GITIGNORE"
if git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    IGNORE_FILE=$(git -C "$PROJECT_DIR" rev-parse --git-path info/exclude 2>/dev/null || echo "")
    case "$IGNORE_FILE" in
        "") ;;
        /*) ;;
        *) IGNORE_FILE="$PROJECT_DIR/$IGNORE_FILE" ;;
    esac
fi
# .gitignore is repo content (a committed link would redirect the append); a
# git dir's info/exclude is not shipped by a clone and may sit outside the project.
if [ -n "$IGNORE_FILE" ] && { [ "$IGNORE_FILE" != "$GITIGNORE" ] || arth_tk_proj_writable "$IGNORE_FILE"; } && ! grep -qF "$GITIGNORE_START" "$GITIGNORE" 2>/dev/null \
   && ! grep -qF "$GITIGNORE_START" "$IGNORE_FILE" 2>/dev/null; then
    mkdir -p "$(dirname "$IGNORE_FILE")"
    if [ -s "$IGNORE_FILE" ]; then
        printf '\n%s\n' "$GITIGNORE_BLOCK" >> "$IGNORE_FILE"
    else
        printf '%s\n' "$GITIGNORE_BLOCK" > "$IGNORE_FILE"
    fi
fi

# 4. Write marker file with current version
if arth_tk_proj_writable "$MARKER_FILE"; then
    mkdir -p "$PROJECT_DIR/.claude"
    printf '%s\n' "$TOOLKIT_VERSION" > "$MARKER_FILE"
fi

exit 0
