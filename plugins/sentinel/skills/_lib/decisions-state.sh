#!/usr/bin/env bash
# decisions-state.sh — gate call sites' ONE command (skills/_lib/decisions-guard.md §10).
#
# Thin, fail-open bash entry for decisions-state.py (python3 stdlib only), which
# builds a gate's state JSON from argv-named files, resolves the per-gate
# mode through decisions.sh, asks, applies the question file's thresholds and
# prints a decision token. Same shape as decisions.sh: this wrapper only locates
# the implementation and execs python3.
#
# ── Usage ────────────────────────────────────────────────────────────────────
#   decisions-state.sh <gate> --mode <off|shadow|enforce> --skill S --step T [gate inputs…]
#   decisions-state.sh outcome <gate> --ids '<json qid→decision_id>' <outcome inputs…>
#   gates: verifier_qa verifier_pr pbt review_depth triage strategy a2 kb_dedupe
#
# ── stdout / exit ───────────────────────────────────────────────────────────
#   decision=<token>        (off | shadow | fallback | the gate's enforce tokens)
#   ids=<json>              ({} when no ask ran)
#   pbt --index adds `function=<name>`; pbt --count prints only the integer;
#   outcome prints `outcome=<json qid→value>`.
#   Exit 0 always. `--mode off` → decision=off with zero subprocesses (handled
#   here, before python3 is even looked up). python3 or decisions-state.py missing →
#   decision=off, exit 0 (the gate takes today's path).
#
# Plugin-root idiom at call sites (one trivial command per line):
#   bash "$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/decisions-state.sh" pbt --mode "$DECISIONS_MODE_RESOLVED" …

set -uo pipefail

# `--mode off` (or --mode=off) → nothing runs, not even python3.
# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


_prev=""
for _arg in "$@"; do
  if [ "$_prev" = "--mode" ] && [ "$_arg" = "off" ] || [ "$_arg" = "--mode=off" ]; then
    echo "decision=off"
    echo "ids={}"
    exit 0
  fi
  _prev="$_arg"
done

# Locate the implementation without external commands (dirname is not a
# builtin — this must work even when PATH is empty).
_DECISIONS_SELF="${ARTH_SELF_DIR}/$(basename "$0")"
_DECISIONS_DIR="${_DECISIONS_SELF%/*}"
# (ARTH_SELF_DIR is absolute, so the %/* above always leaves a directory)
DECISIONS_STATE_PY="$_DECISIONS_DIR/decisions-state.py"

if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$DECISIONS_STATE_PY" ]; then
  echo "decision=off"
  echo "ids={}"
  exit 0
fi

exec python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$DECISIONS_STATE_PY" "$@"
