#!/bin/bash
# PostToolUse hook (Edit): Run linter on edited file and inject results.
# Catches lint errors at the point of introduction.
#
# stdout is injected as context.
# Only runs for known file types. Skips if linter not available.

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

# --- PostToolUse context -----------------------------------------------------
# Plain stdout from a PostToolUse/PostToolUseFailure hook never reaches the
# model; only hookSpecificOutput.additionalContext does (verified live on
# Claude Code 2.1.332). Under Claude Code (event decoded from stdin above),
# buffer stdout and re-emit it as that JSON, capped so a long summary cannot
# flood the context. Other callers (Codex adapter, tests) keep plain stdout.
case "${CLAUDE_HOOK_EVENT_NAME:-}" in PostToolUse|PostToolUseFailure)
    _ctx_buf="$(mktemp 2>/dev/null || echo "/tmp/hook-ctx-$$")"
    exec 3>&1 1>"$_ctx_buf"
    # shellcheck disable=SC2329  # invoked via the EXIT trap below
    _ctx_flush() {
        local rc=$?
        exec 1>&3 3>&-
        if [ -s "$_ctx_buf" ]; then
            arth_py -c '
import json, sys
t = sys.stdin.read().strip()
if len(t) > 2000:
    t = t[:2000].rstrip() + "\n… (truncated)"
if t:
    print(json.dumps({"hookSpecificOutput": {"hookEventName": sys.argv[1], "additionalContext": t}}))
' "$CLAUDE_HOOK_EVENT_NAME" < "$_ctx_buf" 2>/dev/null || cat "$_ctx_buf"
        fi
        rm -f "$_ctx_buf"
        return "$rc"
    }
    trap _ctx_flush EXIT ;;
esac
# -----------------------------------------------------------------------------

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"

# OFF by default (OD-35): linting runs code the project controls (configs,
# plugins). The user turns it on per project in ~/.arthai/config.json, never in a
# repo file: {"post_edit_lint": ["/abs/path/to/project"]}. /qa and /precheck still
# lint when the user runs them.
_lint_lib="$(arth_tk_path skills/_lib/arth_envfile.py)"
[ -n "$_lint_lib" ] || exit 0
arth_py "$_lint_lib" opt-in post_edit_lint "$PROJECT_DIR" >/dev/null 2>&1 || exit 0

# Extract file path
FILE_PATH="${CLAUDE_TOOL_INPUT_FILE_PATH:-}"
if [ -z "$FILE_PATH" ] && [ -n "${CLAUDE_TOOL_INPUT:-}" ]; then
    FILE_PATH=$(echo "$CLAUDE_TOOL_INPUT" | arth_py -c "import json,sys; print(json.load(sys.stdin).get('file_path',''))" 2>/dev/null) || true
fi

[ -z "$FILE_PATH" ] && exit 0
[ ! -f "$FILE_PATH" ] && exit 0

# ---------------------------------------------------------------------------
# Python files — ruff check
# ---------------------------------------------------------------------------
if echo "$FILE_PATH" | grep -qE '\.py$'; then
    # Opted in = the user trusts this project (OD-35), so its own ruff is used
    # first, then the one on PATH. Without the opt-in this code never runs.
    RUFF=""
    for candidate in "$PROJECT_DIR/backend/.venv/bin/ruff" "$PROJECT_DIR/.venv/bin/ruff" "$PROJECT_DIR/venv/bin/ruff"; do  # OD-35 opt-in only
        if [ -x "$candidate" ]; then RUFF="$candidate"; break; fi
    done
    [ -z "$RUFF" ] && command -v ruff &>/dev/null && RUFF="ruff"
    [ -z "$RUFF" ] && exit 0

    lint_status=0
    errors=$("$RUFF" check "$FILE_PATH" --no-fix --output-format concise 2>&1) || lint_status=$?
    if [ "$lint_status" -eq 0 ]; then
        echo "LINT (ruff): passed for $(basename "$FILE_PATH")"
    else
        echo "LINT (ruff): exit ${lint_status} in $(basename "$FILE_PATH")"
        printf '%s\n' "$errors" | head -8
    fi
    exit 0
fi

# ---------------------------------------------------------------------------
# TypeScript/JavaScript — only because the user turned post-edit lint on for
# this project (OD-35): the project's own eslint first, then the one on PATH.
# ---------------------------------------------------------------------------
if echo "$FILE_PATH" | grep -qE '\.(ts|tsx|js|jsx)$'; then
    ESLINT=""
    for dir in "$(dirname "$FILE_PATH")" "$PROJECT_DIR" "$PROJECT_DIR/frontend"; do
        if [ -x "$dir/node_modules/.bin/eslint" ]; then ESLINT="$dir/node_modules/.bin/eslint"; break; fi  # OD-35 opt-in only
    done
    [ -z "$ESLINT" ] && command -v eslint &>/dev/null && ESLINT="eslint"
    [ -z "$ESLINT" ] && exit 0
    lint_status=0
    errors=$(cd "$(dirname "$FILE_PATH")" && "$ESLINT" "$FILE_PATH" --no-warn-ignored --format stylish 2>&1) || lint_status=$?
    if [ "$lint_status" -eq 0 ]; then
        echo "LINT (eslint): passed for $(basename "$FILE_PATH")"
    else
        echo "LINT (eslint): exit ${lint_status} in $(basename "$FILE_PATH")"
        printf '%s\n' "$errors" | head -8
    fi
    exit 0
fi

exit 0
