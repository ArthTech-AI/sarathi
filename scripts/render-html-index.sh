#!/usr/bin/env bash
# render-html-index.sh — Refresh .claude/html-index.html for the current project.
#
# Wraps render-html-index.py. Idempotent — safe to call after every skill output.
# Quiet on success when CLAUDE_HTML_QUIET=1 (used by the post-html-render hook).
#
# Usage:
#   render-html-index.sh [project_dir]

set -uo pipefail

# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


SCRIPT_DIR="$ARTH_SELF_DIR"
PY="$SCRIPT_DIR/render-html-index.py"

if [ ! -f "$PY" ]; then
    echo "render-html-index.sh: missing render-html-index.py at $PY" >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    [ "${CLAUDE_HTML_QUIET:-0}" = "1" ] || echo "render-html-index.sh: python3 not found, skipping" >&2
    exit 1
fi

if [ "${CLAUDE_HTML_QUIET:-0}" = "1" ]; then
    python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" "$@" >/dev/null 2>&1
else
    python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" "$@"
fi
