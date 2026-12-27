#!/usr/bin/env bash
# decisions.sh — the ONLY caller of the Arth Decisions decision API (the online System One decision API).
#
# Thin, fail-open entry point for skills, hooks and tests. Every subcommand is
# implemented by decisions.py (python3 stdlib only) next to this file; this wrapper
# resolves the project, loads keys, reads the project env file safely and
# execs python3. Contract: skills/_lib/decisions-guard.md (§2 CLI, §3 mode ladder,
# §4 request pipeline, §6 log row, §7 stats, §8 offline harness).
#
# ── Exit codes ───────────────────────────────────────────────────────────────
#   ask                → 0 with answers JSON on stdout, or 1 with ONE
#                        `Arth Decisions: <reason>` line on stderr and NO stdout
#   validate-question  → 0 when the file conforms to §5, else 1
#   everything else    → 0 always (status prints off|shadow|enforce; detect-local
#                        reports a failed --test-call as `ok: false` in its JSON)
#   python3 missing    → `status` prints `off`; every other subcommand exits 1
#                        silently. Callers gate on status/mode first, so the
#                        toolkit behaves exactly as today (F8 fail-open).
#
# ── Usage ────────────────────────────────────────────────────────────────────
#   decisions.sh status
#   decisions.sh mode  [--decisions MODE] [--gate ID]
#   decisions.sh ask   <state.json> <questions.json> [--gate ID] [--skill S] [--step T]
#                [--old-decision V] [--decisions MODE] [--max-state-tokens N]
#   decisions.sh outcome <decision_id> <value> [--source TAG]
#   decisions.sh router-link <decision_id> [--router-file F] [--hint-sent true|false]
#                [--hint-reason R] [--type-hint T] [--risk L] [--complexity L]
#                [--confidence C]
#                (R1: stamps `router` on the route row — the Arth Router's pick
#                for the same message and the hint Arth Decisions' answer produced)
#   decisions.sh row <decision_id>      (prints the log row as JSON; nothing when absent)
#   decisions.sh router-outcome <router_decision_id> [--success B] [--overridden B]
#                [--gates-passed B] [--review-status S] [--evaluation-id E]
#                (R3: mirrors the evidence reported to the Arth Router onto the
#                Arth Decisions row linked to that router decision, as router.outcome)
#   decisions.sh annotate <decision_id[,decision_id…]> '<json object>'
#                (adds the whitelisted gate-action fields of decisions-guard §6 — lane_rung,
#                router_decision_id, … — to existing rows; exit 0 always)
#   decisions.sh cell-verdict <run_id> <cell_id> pass|fail [--gates-passed true|false]
#                (eval E4: stamps cell_verdict on that cell's rows; proxy-labels
#                unlabelled rows with outcome_source=cell-verdict)
#   decisions.sh stats   [question_id] [--json] [--check-locks] [--target P] [--include-proxy]
#   decisions.sh compare [question_id] [--json]
#   decisions.sh validate-question <file>
#   decisions.sh detect-local [--json] [--test-call MODEL [--runtime R] [--gate G] [--trim N]
#                [--runs N] [--cold] [--under-load] [--timeout-ms N]]
#                [--save]
#                (decisions-guard §12: a loopback probe of LM Studio :1234 and Ollama :11434.
#                A plain probe writes NOTHING. --save (decisions-setup, once Local is chosen)
#                writes ~/.arthai/decisions/decisions-local-runtime.json. --test-call sends REAL asks
#                to the named local model on shipped synthetic state and records
#                warm_ms / cold_ms / under_load_ms in ~/.arthai/decisions/decisions-local-measurements.json.
#                Both files live in the user's own $HOME, never the project: a committed
#                project file must not be able to forge measurements or the engine cache)
#
# Plugin-root idiom at call sites (one trivial command per line):
#   bash "$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/decisions.sh" status
#
# ── Env (all optional; see decisions-guard §2) ─────────────────────────────────────
#   ARTH_DECISIONS_MODE, ARTH_DECISIONS_BACKEND (direct|cloudflare|vercel|local), ARTH_DECISIONS_BASE_URL,
#   ARTH_DECISIONS_MODEL (jev-latest), ARTH_DECISIONS_OUTAGE_FALLBACK (cloudflare), ARTH_DECISIONS_TIMEOUT_MS
#   (3000), ARTH_DECISIONS_CONTEXT (hook|skill),
#   ARTH_DECISIONS_FAKE_RESPONSES (file|dir → zero network), ARTH_DECISIONS_STATE_DIR (.claude),
#   ARTH_DECISIONS_CIRCUIT_FAILURES (3) / ARTH_DECISIONS_CIRCUIT_OPEN_MS (300000; 0 disables) —
#   after N consecutive primary outages every ask is refused instantly
#   (`Arth Decisions: circuit open`) for the window; state in qa-knowledge/decisions-circuit.json,
#   TYPESAFE_API_KEY, CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID,
#   AI_GATEWAY_API_KEY, CLAUDE_PROJECT_DIR, EVAL_RUN_ID, EVAL_CELL_ID.
#
# ── .claude/.arth-decisions.env (written by decisions-setup; F6-namespaced) ─────────────
# Plain `KEY=value` lines: ARTH_DECISIONS_MODE, ARTH_DECISIONS_BACKEND, ARTH_DECISIONS_BASE_URL, ARTH_DECISIONS_MODEL,
# ARTH_DECISIONS_OUTAGE_FALLBACK, ARTH_DECISIONS_HEALTH. SECURITY: this file is untrusted input (a repo can commit a
# poisoned copy) — it is NEVER dot-sourced or eval'd. It is read with
# `_env_file_get` (grep+cut line parsing only). ARTH_DECISIONS_BACKEND/ARTH_DECISIONS_BASE_URL/
# ARTH_DECISIONS_MODEL from the file are defaults under the process env; ARTH_DECISIONS_MODE from
# the file is handed to decisions.py as ARTH_DECISIONS_ENVFILE_MODE so it sits at its own
# ladder rung (below project qa-config, above ~/.arthai/config.json).
#
# Keys live in ~/.arthai/.env (mode 600) and are loaded with
# `set -a; . file; set +a` — the file the owner wrote, never the repo's.

set -uo pipefail

# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
# OD-66: normalise HOME/PATH/CLAUDE_PROJECT_DIR through the ONE resolver lib
# BEFORE $HOME/.arthai/.env is sourced: HOME=. (a project settings env value)
# would source the repo's own .arthai/.env as shell. Without the lib, or when
# normalisation refuses, no .env is sourced at all (fail closed: no token).
_arth_env_ok=false
if . "$ARTH_SELF_DIR/../../hooks/lib/arth-toolkit.sh" 2>/dev/null; then
    arth_tk_normalise_env && _arth_env_ok=true
fi

unset _arth_dir
unset _arth_self _arth_link


PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
export CLAUDE_PROJECT_DIR="$PROJECT_DIR"

# Locate the implementation without external commands (dirname is not a
# builtin — this must work even when PATH is empty, see the python3 check).
_DECISIONS_SELF="$ARTH_SELF_DIR/${0##*/}"
_DECISIONS_DIR="${_DECISIONS_SELF%/*}"
# (ARTH_SELF_DIR is absolute, so the %/* above always leaves a directory)
DECISIONS_PY="$_DECISIONS_DIR/decisions.py"

# python3 (or decisions.py) missing: status → off, everything else → silent exit 1.
if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$DECISIONS_PY" ]; then
  if [ "${1:-}" = "status" ]; then
    echo off
    exit 0
  fi
  exit 1
fi

# Shared platform keys (single source of truth), silent no-op when absent.
# Sourced only after the OD-66 normalisation above (HOME=. would source the
# repo's own .arthai/.env as shell).
if $_arth_env_ok && [ -f "$HOME/.arthai/.env" ]; then
    set -a
    . "$HOME/.arthai/.env" 2>/dev/null
    set +a
fi

# Line-oriented KEY=value read of an untrusted env file — never sourced.
_env_file_get() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- || true
}

# Env file + name aliases (whole-file precedence, new name first): see
# decisions-env.sh. Read with grep+cut only; never sourced from the project.
# shellcheck source=/dev/null
if [ -f "$_DECISIONS_DIR/decisions-env.sh" ]; then
  . "$_DECISIONS_DIR/decisions-env.sh"
else
  unset ARTH_DECISIONS_ENVFILE_MODE   # a partial install: the Python side reads the env file itself
fi

exec python3 -I -c 'import os,runpy,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$DECISIONS_PY" "$@"
