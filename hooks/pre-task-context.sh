#!/bin/bash
# PreToolUse hook (Task): Inject project context when spawning agents.
# Gives every agent a warm start with project state awareness.
#
# v3: Emits a byte-stable, cache-anchored STABLE prefix (project identity, stack,
#     conventions, domain rules) followed by a VOLATILE session-state suffix.
#
# The region between <!-- CACHE_ANCHOR_START --> and <!-- CACHE_ANCHOR_END --> is
# byte-identical across agent spawns in the same session (absent input changes).
# This lets Claude Code's automatic prompt caching dedupe it across team-spawned
# agents — M2 of the toolkit-claude-upgrade plan.
#
# Cache is regenerated only when CLAUDE.md, .claude/project-profile.md, or any
# .md under .claude/knowledge/ changes (content hash). Preserves the legacy
# haiku-skip (explore-light, Explore, claude-code-guide) and the 5-minute
# project-state-cache fast path written by session-bootstrap.sh.
#
# stdout is injected as context into the conversation (visible to the spawned agent).

set -euo pipefail

# --- Tool-call input -------------------------------------------------------
# Claude Code passes the tool call ONLY as stdin JSON ({"hook_event_name",
# "tool_name","tool_input",["tool_response"|"error"]}); it sets no
# CLAUDE_TOOL_* variables (0 occurrences in the 2.1.332 binary). When none is
# set, decode stdin into them so the rest of this hook is unchanged; callers
# that set them (the Codex adapter, tests) keep working. `read -t 1`: an
# inherited stdin that never closes cannot wedge the hook.
# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

if [ -z "${CLAUDE_TOOL_INPUT:-}${CLAUDE_TOOL_INPUT_COMMAND:-}${CLAUDE_TOOL_INPUT_FILE_PATH:-}" ] && [ ! -t 0 ]; then
    _hook_stdin=""
    IFS= read -r -d '' -t 1 _hook_stdin || true
    if [ -n "$_hook_stdin" ] && command -v python3 >/dev/null 2>&1; then
        eval "$(printf '%s' "$_hook_stdin" | arth_py -c '
import json, shlex, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)
ti = d.get("tool_input") if isinstance(d.get("tool_input"), dict) else {}
tr = d.get("tool_response")
tr = tr if isinstance(tr, dict) else ({"stdout": tr} if isinstance(tr, str) else {})
ev = str(d.get("hook_event_name") or "")
out, err = str(tr.get("stdout") or ""), str(tr.get("stderr") or "")
if ev == "PostToolUseFailure":
    err, code = err or str(d.get("error") or ""), "1"
else:
    code = next((str(tr[k]) for k in ("exit_code", "exitCode", "returncode", "code") if tr.get(k) is not None),
                "0" if ev == "PostToolUse" else "")
v = {"CLAUDE_TOOL_INPUT": json.dumps(ti), "CLAUDE_TOOL_NAME": str(d.get("tool_name") or ""),
     "CLAUDE_HOOK_EVENT_NAME": ev,
     "CLAUDE_TOOL_INPUT_COMMAND": str(ti.get("command") or ""),
     "CLAUDE_TOOL_INPUT_FILE_PATH": str(ti.get("file_path") or ""),
     "CLAUDE_TOOL_INPUT_SUBAGENT_TYPE": str(ti.get("subagent_type") or "")}
if ev in ("PostToolUse", "PostToolUseFailure"):
    v.update(CLAUDE_TOOL_OUTPUT=(out + ("\n" + err if err else ""))[-32000:],
             CLAUDE_TOOL_RESULT_STDOUT=out[-32000:], CLAUDE_TOOL_RESULT_STDERR=err[-32000:],
             CLAUDE_TOOL_EXIT_CODE=code, CLAUDE_TOOL_RESULT_EXIT_CODE=code)
for k, x in v.items():
    print("export %s=%s" % (k, shlex.quote(x)))
' 2>/dev/null || true)"
    fi
    unset _hook_stdin
fi
# ---------------------------------------------------------------------------

# --- PreToolUse context ------------------------------------------------------
# Plain stdout from a PreToolUse hook that exits 0 never reaches the model;
# only hookSpecificOutput.additionalContext does (verified live on Claude Code
# 2.1.332). Under Claude Code (event decoded from stdin above), buffer stdout
# and re-emit it as that JSON. An exit-2 block keeps its stderr reason; callers
# without a stdin event (the Codex adapter, tests) keep plain stdout.
if [ "${CLAUDE_HOOK_EVENT_NAME:-}" = "PreToolUse" ]; then
    _ctx_buf="$(mktemp 2>/dev/null || echo "/tmp/hook-ctx-$$")"
    exec 3>&1 1>"$_ctx_buf"
    _ctx_flush() {
        local rc=$?
        exec 1>&3 3>&-
        if [ "$rc" -eq 0 ] && [ -s "$_ctx_buf" ]; then
            arth_py -c '
import json, sys
t = sys.stdin.read().strip()
if t:
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": t}}))
' < "$_ctx_buf" 2>/dev/null || cat "$_ctx_buf"
        elif [ "$rc" -ne 0 ]; then
            cat "$_ctx_buf"
        fi
        rm -f "$_ctx_buf"
        return "$rc"
    }
    trap _ctx_flush EXIT
fi
# -----------------------------------------------------------------------------

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"

# Only act if we have a CLAUDE.md (otherwise nothing to inject)
[ ! -f "$PROJECT_DIR/CLAUDE.md" ] && exit 0

# Don't inject for explore-light or haiku agents (keep them fast/cheap)
SUBAGENT_TYPE="${CLAUDE_TOOL_INPUT_SUBAGENT_TYPE:-}"
if [ -z "$SUBAGENT_TYPE" ] && [ -n "${CLAUDE_TOOL_INPUT:-}" ]; then
    SUBAGENT_TYPE=$(echo "$CLAUDE_TOOL_INPUT" | arth_py -c "import json,sys; print(json.load(sys.stdin).get('subagent_type',''))" 2>/dev/null) || true
fi

case "$SUBAGENT_TYPE" in
    explore-light|Explore|explore|claude-code-guide)
        # These are lightweight/research agents — don't add overhead
        exit 0
        ;;
esac

# ---------------------------------------------------------------------------
# CC version gate (T13): disable anchor emission on older Claude Code that
# lacks agent-level prompt caching. session-bootstrap.sh writes the cache.
# ---------------------------------------------------------------------------

CC_VERSION_CACHE="$PROJECT_DIR/.claude/.cc-version.cache"
CACHE_ANCHORS_ENABLED=true

if [ -f "$CC_VERSION_CACHE" ] && arth_tk_proj_writable "$CC_VERSION_CACHE"; then
    cc_anchor_ok=$(arth_py -c "
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print('yes' if d.get('cache_anchors_supported', True) else 'no')
except Exception:
    print('yes')
" "$CC_VERSION_CACHE" 2>/dev/null) || cc_anchor_ok="yes"
    [ "$cc_anchor_ok" = "no" ] && CACHE_ANCHORS_ENABLED=false
fi

# ---------------------------------------------------------------------------
# Hash helper (prefers shasum on macOS, sha256sum on Linux)
# ---------------------------------------------------------------------------

_hash_file() {
    if command -v shasum &>/dev/null; then
        shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
    elif command -v sha256sum &>/dev/null; then
        sha256sum "$1" 2>/dev/null | awk '{print $1}'
    else
        # Fallback: size+mtime (less precise, still deterministic per boot)
        if [ "$(uname)" = "Darwin" ]; then
            stat -f "%z-%m" "$1" 2>/dev/null
        else
            stat -c "%s-%Y" "$1" 2>/dev/null
        fi
    fi
}

_hash_stdin() {
    if command -v shasum &>/dev/null; then
        shasum -a 256 | awk '{print $1}'
    elif command -v sha256sum &>/dev/null; then
        sha256sum | awk '{print $1}'
    else
        # Fallback: md5/cksum
        cksum | awk '{print $1}'
    fi
}

# ---------------------------------------------------------------------------
# Compute input signature — deterministic, sorted
# ---------------------------------------------------------------------------

_compute_signature() {
    {
        [ -f "$PROJECT_DIR/CLAUDE.md" ] && arth_tk_proj_writable "$PROJECT_DIR/CLAUDE.md" && _hash_file "$PROJECT_DIR/CLAUDE.md"
        [ -f "$PROJECT_DIR/.claude/project-profile.md" ] && arth_tk_proj_writable "$PROJECT_DIR/.claude/project-profile.md" && _hash_file "$PROJECT_DIR/.claude/project-profile.md"
        if [ -d "$PROJECT_DIR/.claude/knowledge" ] && _arth_kb_dir_ok; then
            # A symlinked knowledge dir is the /memory-setup shared store: -L
            # follows it (only after _arth_kb_dir_ok validated the target), so
            # the cache still invalidates. In a REAL directory -L is off: a
            # repo-committed link inside .claude/ never reaches the context.
            if [ -L "$PROJECT_DIR/.claude/knowledge" ]; then
                find -L "$PROJECT_DIR/.claude/knowledge" -type f -name "*.md" 2>/dev/null
            else
                find "$PROJECT_DIR/.claude/knowledge" -type f -name "*.md" ! -type l 2>/dev/null
            fi \
                | LC_ALL=C sort \
                | while read -r f; do
                    _hash_file "$f"
                done
        fi
    } | _hash_stdin
}

# ---------------------------------------------------------------------------
# Render the stable prefix block (sourced deterministically from inputs)
# ---------------------------------------------------------------------------

_render_stable_block() {
    # Project identity — H1 from CLAUDE.md, else directory basename
    local proj_line=""
    if arth_tk_proj_writable "$PROJECT_DIR/CLAUDE.md"; then
        proj_line=$(awk '/^# /{sub(/^# /,""); print; exit}' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null)
    fi
    [ -z "$proj_line" ] && proj_line="$(basename "$PROJECT_DIR")"

    echo "<!-- CACHE_ANCHOR_START -->"
    echo "## Project"
    echo "$proj_line"

    # Tech Stack block from CLAUDE.md (## Tech Stack section, capped at 10 lines)
    local stack
    if arth_tk_proj_writable "$PROJECT_DIR/CLAUDE.md"; then
        stack=$(awk '/^## Tech Stack/{flag=1;next} /^## /{flag=0} flag && NF' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null | head -10)
    fi
    if [ -n "$stack" ]; then
        echo ""
        echo "## Stack"
        echo "$stack"
    fi

    # Memory store pointer — org-wide KB/KG lives in one local store; this repo's
    # .claude/knowledge symlinks into it. Tell agents where it is so skills
    # (/implement, /planning, /qa, …) treat it as the source of context. Byte-stable
    # (a fixed path), so it doesn't disturb the cache anchor.
    # Toolkit copies only, never the project's .claude/ (a cloned repo could plant one).
    local _mem_lib
    _mem_lib="$(arth_tk_path skills/_lib/arth-memory.sh)"
    if [ -f "$_mem_lib" ]; then
        local _mem_dir
        _mem_dir=$(bash "$_mem_lib" context-dir 2>/dev/null || true)
        if [ -n "$_mem_dir" ] && [ -d "$_mem_dir" ]; then
            echo ""
            echo "## Memory Store"
            echo "Org-wide knowledge (KB/KG for every repo) lives in: $_mem_dir"
            echo "This repo's .claude/{knowledge,project-profile.md,okf} symlink into it. Use it as context."
        fi
    fi

    # Conventions (first 40 lines — enough for headers + top rules)
    if [ -f "$PROJECT_DIR/.claude/knowledge/shared/conventions.md" ] && _arth_kb_file_ok "$PROJECT_DIR/.claude/knowledge/shared/conventions.md"; then
        echo ""
        echo "## Conventions (from .claude/knowledge/shared/conventions.md)"
        head -40 "$PROJECT_DIR/.claude/knowledge/shared/conventions.md"
    fi

    # Domain rules (first 40 lines)
    if [ -f "$PROJECT_DIR/.claude/knowledge/shared/domain.md" ] && _arth_kb_file_ok "$PROJECT_DIR/.claude/knowledge/shared/domain.md"; then
        echo ""
        echo "## Domain Rules (from .claude/knowledge/shared/domain.md)"
        head -40 "$PROJECT_DIR/.claude/knowledge/shared/domain.md"
    fi

    # Vocabulary (first 20 lines)
    if [ -f "$PROJECT_DIR/.claude/knowledge/shared/vocabulary.md" ] && _arth_kb_file_ok "$PROJECT_DIR/.claude/knowledge/shared/vocabulary.md"; then
        echo ""
        echo "## Vocabulary (from .claude/knowledge/shared/vocabulary.md)"
        head -20 "$PROJECT_DIR/.claude/knowledge/shared/vocabulary.md"
    fi

    echo "<!-- CACHE_ANCHOR_END -->"
}

# ---------------------------------------------------------------------------
# Emit AGENT CONTEXT header (kept for back-compat with test 16, assertion)
# ---------------------------------------------------------------------------

echo "AGENT CONTEXT (auto-injected by toolkit):"
echo ""

# _arth_kb_dir_ok: 0 when $PROJECT_DIR/.claude/knowledge may be read. A REAL
# directory is fine (files are then checked per file). A LINKED knowledge dir is
# the /memory-setup shared store (<memory_dir>/<scope>/knowledge) or the exported
# org store (<kb_dir>/...): honoured only when its realpath lies under the kb_dir
# or memory_dir the user's own ~/.arthai/config.json records (a user file a repo
# cannot set); a repo-committed link to anywhere else (e.g. ~/.ssh) never reaches
# the context.
_arth_kb_dir_ok() {
    local k="$PROJECT_DIR/.claude/knowledge" rec real lib _kbn
    [ -L "$k" ] || return 0
    lib="$(arth_tk_path skills/_lib/arth_envfile.py)"
    [ -n "$lib" ] || return 1
    real="$(_arth_realdir "$k")" || return 1
    [ -n "$real" ] || return 1
    for _kbn in kb_dir memory_dir; do
        rec="$(arth_py "$lib" user-key "$_kbn" 2>/dev/null)" || rec=""
        case "$rec" in /*) ;; *) rec="" ;; esac
        rec="${rec%/}"
        [ -n "$rec" ] || continue
        case "$real" in "$rec"|"$rec"/*) return 0 ;; esac
    done
    return 1
}

# _arth_kb_file_ok FILE: 0 when a file under .claude/knowledge may be read: all
# of the validated user store, or (in a real directory) only link-free files.
_arth_kb_file_ok() {
    if [ -L "$PROJECT_DIR/.claude/knowledge" ]; then
        _arth_kb_dir_ok
        return
    fi
    arth_tk_proj_writable "$1"
}

# ---------------------------------------------------------------------------
# Stable prefix: cache hit = reuse; miss = regenerate + save
# ---------------------------------------------------------------------------

if $CACHE_ANCHORS_ENABLED; then
    STABLE_CACHE="$PROJECT_DIR/.claude/.context-block.cache"
    sig=$(_compute_signature 2>/dev/null) || sig=""

    # A cache reached through a repo-planted link is neither read (it would put
    # that file into the context) nor written (arth_tk_proj_writable).
    if [ -n "$sig" ] && ! arth_tk_proj_writable "$STABLE_CACHE"; then
        _render_stable_block
    elif [ -n "$sig" ]; then
        if [ -f "$STABLE_CACHE" ]; then
            stored_sig=$(head -1 "$STABLE_CACHE" 2>/dev/null | sed 's/^# sig: //')
            if [ "$stored_sig" = "$sig" ]; then
                tail -n +2 "$STABLE_CACHE"
            else
                mkdir -p "$(dirname "$STABLE_CACHE")" 2>/dev/null || true
                { echo "# sig: $sig"; _render_stable_block; } > "$STABLE_CACHE" 2>/dev/null || true
                tail -n +2 "$STABLE_CACHE" 2>/dev/null || _render_stable_block
            fi
        else
            mkdir -p "$(dirname "$STABLE_CACHE")" 2>/dev/null || true
            { echo "# sig: $sig"; _render_stable_block; } > "$STABLE_CACHE" 2>/dev/null || true
            tail -n +2 "$STABLE_CACHE" 2>/dev/null || _render_stable_block
        fi
    else
        # No hash tool available — render inline (still anchor-wrapped but uncached)
        _render_stable_block
    fi
    echo ""
fi

# ---------------------------------------------------------------------------
# Volatile suffix: current session state (read from session-bootstrap cache)
# ---------------------------------------------------------------------------

echo "## Session State"

CACHE_FILE="$PROJECT_DIR/.claude/.project-state-cache.json"
use_cache=false

if [ -f "$CACHE_FILE" ] && arth_tk_proj_writable "$CACHE_FILE"; then
    if [ "$(uname)" = "Darwin" ]; then
        cache_age=$(( $(date +%s) - $(stat -f%m "$CACHE_FILE") ))
    else
        cache_age=$(( $(date +%s) - $(stat -c%Y "$CACHE_FILE") ))
    fi
    if [ "$cache_age" -lt 300 ]; then
        use_cache=true
    fi
fi

if $use_cache; then
    branch=$(arth_py -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('branch',''))" "$CACHE_FILE" 2>/dev/null) || true
    uncommitted=$(arth_py -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('uncommitted',0))" "$CACHE_FILE" 2>/dev/null) || true
    docker_status=$(arth_py -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('docker_status',''))" "$CACHE_FILE" 2>/dev/null) || true
    alembic_status=$(arth_py -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('alembic_status',''))" "$CACHE_FILE" 2>/dev/null) || true
    active_plan=$(arth_py -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('active_plan',''))" "$CACHE_FILE" 2>/dev/null) || true

    [ -n "$branch" ] && echo "  Branch: ${branch} (${uncommitted:-0} uncommitted files)"
    [ -n "$docker_status" ] && echo "  Docker: ${docker_status}"
    if [ "$alembic_status" = "⚠ pending migrations" ]; then
        echo "  ⚠ Alembic: local behind head (run 'alembic upgrade head')"
    elif [ -n "$alembic_status" ] && [ "$alembic_status" != "✓" ]; then
        echo "  Alembic: ${alembic_status}"
    fi
    [ -n "$active_plan" ] && echo "  Active plan: ${active_plan}"
else
    # Slow path: compute directly (backward compatible)
    if [ -d "$PROJECT_DIR/.git" ]; then
        branch=$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null) || true
        uncommitted=$(git -C "$PROJECT_DIR" status --short 2>/dev/null | wc -l | tr -d ' ') || true
        [ -n "$branch" ] && echo "  Branch: ${branch} (${uncommitted:-0} uncommitted files)"
    fi

    if [ -f "$PROJECT_DIR/docker-compose.yml" ] && command -v docker &>/dev/null; then
        running=$(docker ps --format '{{.Names}}' 2>/dev/null | tr '\n' ', ' | sed 's/,$//' ) || true
        [ -n "$running" ] && echo "  Docker running: ${running}"
    fi

    # Alembic state is not probed: it would source the project's .venv and run
    # its migrations env.py (code a cloned repo controls). v1.0.5 security fix.

    if [ -d "$PROJECT_DIR/.claude/plans" ] && [ ! -L "$PROJECT_DIR/.claude/plans" ]; then
        plan_file=$(ls -t "$PROJECT_DIR/.claude/plans/"*.md 2>/dev/null | head -1) || true
        if [ -n "$plan_file" ] && [ ! -L "$plan_file" ]; then
            echo "  Active plan: $(basename "$plan_file")"
        fi
    fi
fi

exit 0
