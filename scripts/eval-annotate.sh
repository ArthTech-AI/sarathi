#!/usr/bin/env bash
# eval-annotate.sh — auxiliary Arth Decisions annotations for /eval (decisions-gates E5, #574).
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh or
# skills/_lib (N5) — enforced by tests/suites/mechanical/75. Annotations are
# a SEPARATE file that `/eval report --annotations <file>` prints as its own
# section; the journal, the attempts stream and pass/fail never read them.
#
# Usage:
#   eval-annotate.sh markers       --run RUN_ID [--out FILE]
#   eval-annotate.sh failures      --run RUN_ID [--out FILE]
#   eval-annotate.sh scaffold-leak --goal-file FILE | --task-id ID
#   eval-annotate.sh judge         --run RUN_ID [--judge-dir DIR] [--out FILE] [--rater-id ID]
#
# Refusal rule: a run whose config arm includes `decisions` gets NO annotations
# (exit 1, nothing written) — Arth Decisions never annotates work Arth Decisions steered.
#
# Exit codes: 0 ok · 1 refusal · 2 usage error · 3 wrapper answered nothing
#             (python3 / PyYAML missing → 3, as eval-runner.sh)

set -uo pipefail

# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


REPO_DIR="$ARTH_SELF_DIR/.."
PY="$ARTH_SELF_DIR/lib/eval_annotate.py"

[ -f "$PY" ] || { echo "eval-annotate.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "eval-annotate.sh: python3 not found" >&2; exit 3; }
python3 -I -c 'import os, pwd, site, sys; sys.path.append(site.getusersitepackages()); _r = os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _p = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _p not in sys.path and os.path.isdir(_p) and sys.path.append(_p); import yaml' 2>/dev/null || {
  echo "eval-annotate.sh: PyYAML missing. Fix: python3 -m pip install pyyaml" >&2; exit 3; }

exec python3 -I -c 'import os,pwd,runpy,site,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.path.append(site.getusersitepackages()); _r=os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _q=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _q not in sys.path and os.path.isdir(_q) and sys.path.append(_q); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" --repo-root "$REPO_DIR" "$@"
