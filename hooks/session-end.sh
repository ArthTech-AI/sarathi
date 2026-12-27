#!/bin/bash
# SessionEnd hook — saves session state to memory for next conversation
# Receives JSON on stdin with: session_id, transcript_path, cwd, reason

set -euo pipefail

# Parse stdin
# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

INPUT=$(cat)
TRANSCRIPT_PATH=$(echo "$INPUT" | arth_py -c "import sys,json; print(json.load(sys.stdin).get('transcript_path',''))" 2>/dev/null || echo "")
SESSION_ID=$(echo "$INPUT" | arth_py -c "import sys,json; print(json.load(sys.stdin).get('session_id',''))" 2>/dev/null || echo "unknown")
CWD=$(echo "$INPUT" | arth_py -c "import sys,json; print(json.load(sys.stdin).get('cwd',''))" 2>/dev/null || echo "")

# Skip if no working directory
if [ -z "$CWD" ]; then
    exit 0
fi

# Derive project memory directory from CWD
# Claude Code stores project memory at ~/.claude/projects/-<path-with-dashes>/memory/
PROJECT_KEY=$(echo "$CWD" | sed 's|^/||' | sed 's|/|-|g')
MEMORY_DIR="$HOME/.claude/projects/-${PROJECT_KEY}/memory"
SESSION_STATE="$MEMORY_DIR/last-session.md"
TASK_DIR="$HOME/.claude/tasks"

mkdir -p "$MEMORY_DIR"

# Get current git state
BRANCH=$(cd "$CWD" 2>/dev/null && git branch --show-current 2>/dev/null || echo "unknown")
UNCOMMITTED=$(cd "$CWD" 2>/dev/null && git diff --name-only 2>/dev/null | head -10 || echo "none")
LAST_COMMIT=$(cd "$CWD" 2>/dev/null && git log --oneline -1 2>/dev/null || echo "unknown")

# Get task list state (if any active team)
TASKS=""
for team_dir in "$TASK_DIR"/*/; do
    if [ -d "$team_dir" ]; then
        TEAM_NAME=$(basename "$team_dir")
        for task_file in "$team_dir"*.json; do
            if [ -f "$task_file" ]; then
                TASK_INFO=$(arth_py -c "
import json, sys
try:
    with open(sys.argv[1]) as f:
        t = json.load(f)
    status = t.get('status', 'unknown')
    subject = t.get('subject', 'unknown')
    if status != 'completed':
        print(f'- [{status}] {subject}')
except: pass
" "$task_file" 2>/dev/null)
                if [ -n "$TASK_INFO" ]; then
                    TASKS="$TASKS\n$TASK_INFO"
                fi
            fi
        done
    fi
done

# Extract last ~20 assistant messages from transcript for summary context
RECENT_CONTEXT=""
if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    RECENT_CONTEXT=$(tail -50 "$TRANSCRIPT_PATH" 2>/dev/null | arth_py -c "
import sys, json
messages = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
        role = msg.get('role', '')
        if role == 'assistant':
            content = msg.get('content', '')
            if isinstance(content, list):
                text_parts = [p.get('text','') for p in content if isinstance(p, dict) and p.get('type') == 'text']
                content = ' '.join(text_parts)
            if isinstance(content, str) and len(content) > 20:
                # Take first 200 chars of each message
                messages.append(content[:200])
    except: pass
# Show last 5 messages
for m in messages[-5:]:
    print(f'- {m}')
" 2>/dev/null || echo "Could not parse transcript")
fi

# Write session state
cat > "$SESSION_STATE" << ENDOFSTATE
# Last Session State
**Updated**: $(date -u +"%Y-%m-%d %H:%M UTC")
**Session**: $SESSION_ID
**Branch**: $BRANCH
**Last Commit**: $LAST_COMMIT

## Uncommitted Changes
$UNCOMMITTED

## Pending Tasks
$(echo -e "$TASKS" | grep -v '^$' || echo "None")

## Recent Activity (last 5 messages)
$RECENT_CONTEXT

## Next Steps
Check /continue for full context restoration.
ENDOFSTATE

# ── Rebuild Knowledge Graph if KB files changed during this session ──────
# Check if any .claude/knowledge/shared/*.md files were modified
if [ -d "$CWD/.claude/knowledge/shared" ]; then
    # Marketplace plugin first (${CLAUDE_PLUGIN_ROOT}), then this hook's own
    # toolkit dir (a symlink install's .claude/hooks/../skills). Never a path
    # under the project's .claude/ by itself: a cloned repo could plant a script.
    KG_INGEST=""
    for _kg_cand in "$(arth_tk_path skills/knowledge-graph/kg-ingest.sh)"; do
        if [ -f "$_kg_cand" ]; then KG_INGEST="$_kg_cand"; break; fi
    done
    if [ -n "$KG_INGEST" ]; then
        # Check if any KB files have been modified in the last 60 minutes (during this session)
        KB_CHANGED=$(find "$CWD/.claude/knowledge/shared" -name "*.md" -mmin -60 2>/dev/null | head -1)
        if [ -n "$KB_CHANGED" ]; then
            # Rebuild graph in background — don't block session end
            (cd "$CWD" && bash "$KG_INGEST" --rebuild 2>/dev/null) &
        fi
    fi
fi

exit 0
