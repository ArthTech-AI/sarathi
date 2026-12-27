#!/usr/bin/env bash
# routing-feedback.sh — W4 routing feedback: eval aggregates → PROPOSED
# model-policy.override.yml diff → explicit human apply (build-plan §3-W4;
# provider-registry-and-routing-feedback.md §6).
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh,
# or skills/_lib (N5) — enforced by tests/suites/mechanical/66. Same posture
# as git-survival.sh / kpi-composite.sh / eval-runner.sh.
#
# Usage:
#   routing-feedback.sh propose [--journal PATH] [--min-cells N] [--json]
#   routing-feedback.sh apply <proposal.diff> [--yes]
#
# Contracts:
#   * propose NEVER applies anything: it writes the proposal artifacts
#     (unified diff + exact proposed content + evidence sidecar) to
#     ~/.arthai/proposals/ and the (task-family × dated-model) aggregates to
#     ~/.arthai/eval/router-history.json — the router history-signal payload,
#     pointed at / served only if the user runs arth-router.
#   * apply is the explicit human step: shows the diff, requires interactive
#     confirmation (--yes only after a human reviewed the diff), validates
#     the result against the model-policy.yml schema, records the applied
#     proposal + evidence in ~/.arthai/routing/applied.jsonl. Under
#     posture: central it refuses — the proposal file is the deliverable
#     (seat proposes → admin approves).
#   * safety rails: protected paths never re-routed; abstain-when-thin
#     (insufficient evidence is stated, never guessed over); cheat-marker
#     cells excluded from pass-rate aggregates with the exclusion counted.
#   * deterministic only — no LLM anywhere; no new env vars (N1).
#
# Exit codes:
#   0  success
#   1  refusal (stale/central/unconfirmed/invalid) or declined confirm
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
PY="$ARTH_SELF_DIR/lib/routing_feedback.py"

[ -f "$PY" ] || { echo "routing-feedback.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "routing-feedback.sh: python3 not found" >&2; exit 3; }
python3 -I -c 'import os, pwd, site, sys; sys.path.append(site.getusersitepackages()); _r = os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _p = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _p not in sys.path and os.path.isdir(_p) and sys.path.append(_p); import yaml' 2>/dev/null || {
  echo "routing-feedback.sh: PyYAML missing. Fix: python3 -m pip install pyyaml" >&2; exit 3; }

exec python3 -I -c 'import os,pwd,runpy,site,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.path.append(site.getusersitepackages()); _r=os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _q=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _q not in sys.path and os.path.isdir(_q) and sys.path.append(_q); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" --repo-root "$REPO_DIR" "$@"
