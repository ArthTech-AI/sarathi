#!/usr/bin/env bash
# judge-lane.sh — the rung-3 judge lane: blind pairwise packets, verdict
# collection, and the 0.8 human-agreement calibration gate.
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh,
# or skills/_lib (N5) — enforced by tests/suites/mechanical/67. The judge
# lane is a SEPARATE report axis: `/eval report --chain` shows a judge
# column only when `calibrate` has written a calibrated record, and it is
# never blended into pass rate.
#
# Usage:
#   judge-lane.sh packets   --run RUN_ID [--seed N] [--calibration N]
#   judge-lane.sh collect   --run RUN_ID --verdicts FILE
#   judge-lane.sh calibrate --run RUN_ID --judge-id <model>@YYYY-MM-DD
#
# Contracts (build-plan.md §3-W3 judge lane; tracker #520 step 8):
#   * pairwise + blind: arm identity is stripped and A/B order is randomized
#     by a seeded RNG recorded in every packet (keys/ restores identity at
#     collect time — never shown to a rater).
#   * cross-family only: a judge model never rates its own family's output.
#   * calibration gate: below 0.8 judge-vs-human agreement on the
#     calibration subset, judge-lane columns are REFUSED, never emitted.
#   * no LLM is invoked here — verdicts are ingested files; judging is a
#     human-run step at study time.
#   * no new environment variables — everything is a flag (N1).
#
# Exit codes:
#   0  success
#   1  refusal (uncalibrated / same-family / thin data)
#   2  usage error
#   3  missing dependency (python3 or PyYAML)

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
PY="$ARTH_SELF_DIR/lib/judge_lane.py"

[ -f "$PY" ] || { echo "judge-lane.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "judge-lane.sh: python3 not found" >&2; exit 3; }
python3 -I -c 'import os, pwd, site, sys; sys.path.append(site.getusersitepackages()); _r = os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _p = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _p not in sys.path and os.path.isdir(_p) and sys.path.append(_p); import yaml' 2>/dev/null || {
  echo "judge-lane.sh: PyYAML missing. Fix: python3 -m pip install pyyaml" >&2; exit 3; }

exec python3 -I -c 'import os,pwd,runpy,site,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.path.append(site.getusersitepackages()); _r=os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _q=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _q not in sys.path and os.path.isdir(_q) and sys.path.append(_q); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" --repo-root "$REPO_DIR" "$@"
