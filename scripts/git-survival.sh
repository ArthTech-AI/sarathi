#!/usr/bin/env bash
# git-survival.sh — rung-1 git-survival computation (W3).
#
# Fraction of the lines a session wrote that still survive in HEAD after N
# days, attributed via `git blame`. Read-only over git history; the only
# write is the optional --record append to ~/.arthai/survival/git-survival.jsonl.
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh,
# or skills/_lib (N5) — same posture as provider-registry.sh.
#
# Usage:
#   git-survival.sh --repo <dir> --range main..tip [--days 7] [--record]
#   git-survival.sh --repo <dir> --commits <sha,sha> [--session-id ID]
#
# Exit codes:
#   0  success
#   1  computation error (bad repo / unresolvable range)
#   2  usage error
#   3  missing dependency (python3 or git)

set -uo pipefail

# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


PY="$ARTH_SELF_DIR/lib/git_survival.py"

[ -f "$PY" ] || { echo "git-survival.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "git-survival.sh: python3 not found" >&2; exit 3; }
command -v git >/dev/null 2>&1 || { echo "git-survival.sh: git not found" >&2; exit 3; }

exec python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" "$@"
