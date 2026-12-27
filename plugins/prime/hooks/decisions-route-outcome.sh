#!/bin/bash
# decisions-route-outcome.sh — PreToolUse (Skill) hook: labels the triage router's
# last Arth Decisions route decision with the skill that actually started.
#
# The triage router (hooks/triage-router.sh) asks Arth Decisions "which toolkit route does
# this message want?" and remembers the row's decision id in
# .claude/.decisions-pending-outcomes.jsonl (gate "route"). Nothing knew whether that
# route was right. This hook closes the loop: when Claude invokes a skill via
# the Skill tool, the started skill is mapped back to a route option
# (hooks/lib/decisions-routing.py SKILL_TO_ROUTE) and written as the row's
# `outcome` with `outcome_source: skill-start`, so `decisions.sh stats route` reports
# precision instead of only agreement with the keyword ladder.
#
# Deterministic — no judgment, no Arth Decisions call (CLAUDE.md "Decisions Go Through
# Arth Decisions": deterministic checks stay code). Fail-open: any missing piece exits 0
# silently; never blocks the tool call; never prints to the transcript.
#
# Inputs: CLAUDE_TOOL_INPUT (JSON, `skill` key) or the PreToolUse stdin
#         envelope (`tool_input.skill`); CLAUDE_PROJECT_DIR.

set -euo pipefail

# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
PENDING="$PROJECT_DIR/.claude/.decisions-pending-outcomes.jsonl"
for _dec_n in .decisions-pending-outcomes.jsonl .jev-pending-outcomes.jsonl; do   # legacy alias: the ledger's two names
    [ "$_dec_n" = "${PENDING##*/}" ] || PENDING_OTHER="$PROJECT_DIR/.claude/$_dec_n"
done

# Cheapest exit first: nothing pending in either ledger → nothing to label.
[ -f "$PENDING" ] || [ -f "$PENDING_OTHER" ] || exit 0
grep -qs '"gate": *"route"' "$PENDING" "$PENDING_OTHER" || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

# Which skill is starting? Env form first (what the other hooks read), then
# the stdin envelope. Never read more than one small JSON.
TOOL_INPUT="${CLAUDE_TOOL_INPUT:-}"
if [ -z "$TOOL_INPUT" ] && [ ! -t 0 ]; then
    TOOL_INPUT="$(head -c 65536 2>/dev/null || true)"
fi
[ -n "$TOOL_INPUT" ] || exit 0
SKILL_NAME="$(printf '%s' "$TOOL_INPUT" | arth_py -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if isinstance(d, dict) and isinstance(d.get("tool_input"), dict):
    d = d["tool_input"]
if not isinstance(d, dict):
    raise SystemExit(0)
for k in ("skill", "name", "skill_name"):
    v = d.get(k)
    if isinstance(v, str) and v.strip():
        print(v.strip()); break
' 2>/dev/null || true)"
[ -n "$SKILL_NAME" ] || exit 0

DECISIONS_HELPER="$(arth_tk_path hooks/lib/decisions-routing.py)"
DECISIONS_SH="$(arth_tk_path skills/_lib/decisions.sh)"   # toolkit copy only (OD-47)
[ -n "$DECISIONS_HELPER" ] && [ -n "$DECISIONS_SH" ] || exit 0

# The helper takes the newest pending route row, maps the skill to its route
# and back-fills the log row. Bounded by the helper's own 3 s subprocess
# timeout (no `timeout` binary on macOS); exit 0 whatever happens.
_dec_legacy_env=(JEV_CONTEXT=hook)                                             # legacy alias
( export CLAUDE_PROJECT_DIR="$PROJECT_DIR" ARTH_DECISIONS_CONTEXT=hook "${_dec_legacy_env[@]}"
  arth_py "$DECISIONS_HELPER" --outcome-for-skill "$SKILL_NAME" --decisions-sh "$DECISIONS_SH" ) >/dev/null 2>&1 || true
exit 0
