#!/usr/bin/env bash
# eval-runner.sh — the /eval engine: preflight, matrix runner, journal, report.
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh, or
# skills/_lib (N5) — enforced by tests/suites/mechanical/65. The user-facing
# surface is the /eval skill; this wrapper is its mechanical arm.
#
# Usage:
#   eval-runner.sh preflight --set <name> --arms <csv> [--reps N] [--ceiling USD] [--json]
#   eval-runner.sh run       --set <name> --arms <csv> [--reps N] --ceiling USD
#                            [--dry-run] [--resume RUN_ID] [--attempts PATH]
#   eval-runner.sh regrade   --run RUN_ID [--cell CELL_ID] [--sut PATH_OR_URL]
#   eval-runner.sh status    [--run RUN_ID]
#   eval-runner.sh report    [--run RUN_ID] [--json]
#   eval-runner.sh scaffold  --id <task-id> --goal-file <path> [--source REF]
#
# Contracts (build-plan.md §3-W3):
#   * preflight validates everything, installs nothing; the spend gate is the
#     LAST step and --ceiling is a hard abort threshold stamped into the run
#     record.
#   * arms are validated against fresh conformance passes — an unprobed or
#     probe-failed model is refused with the exact probe command.
#   * --dry-run estimates cost with zero API calls, zero checkouts, zero
#     journal writes (and builds no grading environment or baseline).
#   * pass/fail is deterministic (graders + hidden tests); NO LLM judge.
#     ruff/mypy/pytest/tsc/jest commands are graded DIFFERENTIALLY — no NEW
#     failures versus a cached baseline at base_sha, inside the set's
#     prepared grading environment (grader_setup → ~/.arthai/eval/envs/).
#     Preflight step 6 builds both; a grader that cannot run is a refusal.
#   * regrade re-grades finished cells from their persisted diffs and APPENDS
#     a `regrade` record — a cell record is never rewritten; report/compare
#     read the latest regrade verdict and say so.
#   * each terminal cell additionally emits a privacy-preserving Evaluation
#     Attempt v1 record to attempts.jsonl (raw goals/prompts are hashed, not
#     exported), for optional Intelligence/Router ingestion.
#   * no new environment variables — everything is a flag (N1).
#
# Exit codes:
#   0  success
#   1  preflight refusal / run failure
#   2  usage error (unknown subcommand, unknown set/arm, bad flag)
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
PY="$ARTH_SELF_DIR/lib/eval_runner.py"

[ -f "$PY" ] || { echo "eval-runner.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "eval-runner.sh: python3 not found" >&2; exit 3; }
python3 -I -c 'import os, pwd, site, sys; sys.path.append(site.getusersitepackages()); _r = os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _p = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _p not in sys.path and os.path.isdir(_p) and sys.path.append(_p); import yaml' 2>/dev/null || {
  echo "eval-runner.sh: PyYAML missing. Fix: python3 -m pip install pyyaml" >&2; exit 3; }

exec python3 -I -c 'import os,pwd,runpy,site,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.path.append(site.getusersitepackages()); _r=os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _q=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _q not in sys.path and os.path.isdir(_q) and sys.path.append(_q); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" --repo-root "$REPO_DIR" "$@"
