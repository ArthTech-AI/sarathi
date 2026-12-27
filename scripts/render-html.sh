#!/usr/bin/env bash
# render-html.sh — Convert a single markdown output into a polished HTML sibling.
#
# Wraps render-html.py for skills, hooks, and CLI use. Quiet on success
# (prints the output path); never aborts the caller on render failure.
#
# Usage:
#   render-html.sh <input.md> [output.html]
#
# Returns:
#   0 on success
#   2 on bad arguments
#   1 on any render failure (logged to stderr, suppressed when CLAUDE_HTML_QUIET=1)

set -uo pipefail

# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


if [ $# -lt 1 ]; then
    echo "usage: render-html.sh <input.md> [output.html]" >&2
    exit 2
fi

SCRIPT_DIR="$ARTH_SELF_DIR"
PY="$SCRIPT_DIR/render-html.py"

if [ ! -f "$PY" ]; then
    echo "render-html.sh: missing render-html.py at $PY" >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    [ "${CLAUDE_HTML_QUIET:-0}" = "1" ] || echo "render-html.sh: python3 not found, skipping HTML render" >&2
    exit 1
fi

if [ "${CLAUDE_HTML_QUIET:-0}" = "1" ]; then
    python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" "$@" >/dev/null 2>&1
else
    python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" "$@"
fi
