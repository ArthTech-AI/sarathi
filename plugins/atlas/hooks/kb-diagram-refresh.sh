#!/bin/bash
# kb-diagram-refresh.sh — PostToolUse hook (Edit/Write on KB shared files)
#
# Fires when a KB markdown file in .claude/knowledge/shared/ is saved.
# Re-renders the KB architecture diagram in the background.
# Uses a lock file to prevent thundering-herd on rapid saves (EC-5).
#
# Hook type: PostToolUse (Edit, Write)
# Fires: after any Edit or Write to .claude/knowledge/shared/*.md
#
# Resilience: this hook MUST NOT break a Claude Code session. Every failure
# path — missing deps, unparseable input, unwritable lock dir, stat failure —
# exits 0 silently. No `set -e`.

# Read hook input (may be empty or malformed)
# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

INPUT=$(cat 2>/dev/null || true)

# Parse file_path with python3 if available; otherwise grep fallback.
FILE_PATH=""
if command -v python3 >/dev/null 2>&1; then
    FILE_PATH=$(printf '%s' "$INPUT" | arth_py -c "
import sys, json
try:
    data = json.loads(sys.stdin.read() or '{}')
    ti = data.get('tool_input', {}) or {}
    print(ti.get('file_path', ti.get('filePath', '')))
except Exception:
    print('')
" 2>/dev/null || echo "")
fi

# Only act on KB shared markdown files
case "$FILE_PATH" in
    */.claude/knowledge/shared/*.md) ;;
    *) exit 0 ;;
esac

# Derive project root from file path (strip /.claude/knowledge/shared/...)
PROJECT_ROOT="${FILE_PATH%%/.claude/knowledge/shared/*}"
if [[ -z "$PROJECT_ROOT" ]]; then
    exit 0
fi

LOCK_FILE="${PROJECT_ROOT}/.claude/knowledge/graph/.kb-diagram.lock"
# Toolkit copies only (plugin root, then this hook's own toolkit), never the
# project's .claude/: a cloned repo could plant a script there (v1.0.5 security fix).
KB_DIAGRAM="$(arth_tk_path skills/kb-architecture-diagram/kb-diagram.sh)"

if [[ ! -x "$KB_DIAGRAM" ]]; then
    # Cannot locate kb-diagram.sh — skip silently
    exit 0
fi

# Lock check: skip if lock file is < 10 seconds old (EC-5 debounce)
if [[ -f "$LOCK_FILE" ]]; then
    lock_mtime=$(stat -f "%m" "$LOCK_FILE" 2>/dev/null || stat -c "%Y" "$LOCK_FILE" 2>/dev/null || echo 0)
    now=$(date +%s 2>/dev/null || echo 0)
    age=$(( now - lock_mtime ))
    if [[ "$age" -ge 0 && "$age" -lt 10 ]]; then
        exit 0
    fi
fi

# Never through a link the repo planted (the lock, or any directory above it):
# that would create files, and run kb-diagram, wherever the link points (#789).
arth_tk_proj_writable "$LOCK_FILE" || exit 0

# Best-effort lock write — NEVER let a mkdir/touch failure break the session
mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || exit 0
touch "$LOCK_FILE" 2>/dev/null || exit 0

# Run kb-diagram.sh in background from project root, suppress all output
( cd "$PROJECT_ROOT" 2>/dev/null && nohup "$KB_DIAGRAM" >/dev/null 2>&1 & ) 2>/dev/null || true

exit 0
