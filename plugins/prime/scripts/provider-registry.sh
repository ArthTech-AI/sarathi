#!/usr/bin/env bash
# provider-registry.sh — validate / generate / probe provider descriptors.
#
# Opt-in ONLY. Never sourced or invoked by hooks/, install.sh, compiler.sh, or
# skills/_lib (N5) — enforced by tests/suites/mechanical/58 and 60.
#
# Usage:
#   provider-registry.sh <subcommand> [args]
#
#   validate [<name>...]           validate all descriptors (or the named ones)
#   generate [<name>...]           validate, then emit the fan-out
#   probe <name> [--fixture <dir>] [--max-context-tokens N] [--reps N]
#                                    requests are pinned to fixed sampling controls (temperature 0,
#                                    + seed on the openai-compatible wire); --reps N measures the
#                                    distribution instead of trusting one sample (PASS only if every
#                                    run passed). Writes the conformance/<name>-<date>.json latest-pointer
#                                    plus an append-only conformance-history/<name>-<run_id>.json —
#                                    re-probing never overwrites the evidence of an earlier run.
#   admission <name>                is <name> admissible for execution right now, and
#                                    why — one line, tab-separated: name / true|false / reason.
#                                    Requires tool_use_multiturn AND system_prompt_under_load to pass
#                                    on EVERY rep POOLED across every run inside 14 days — not the
#                                    latest run, whose verdict flips with vendor drift. The reason
#                                    carries the ratio: `system_prompt_under_load=8/36 across 6 runs`.
#   liveness <name> [--fixture <dir>]
#                                    one live call to <name> right now, independent of any cached
#                                    record's age — one line, tab-separated: name / verdict / reason.
#                                    hosting: api (<=5s):    ok|auth|not_served|rate_limited|upstream_error|network
#                                    hosting: local (<=30s): ok|not_loaded|too_slow|not_served|context_too_small|
#                                                            upstream_error|network
#   list                           one line per descriptor: name kind wire hosting models
#
# Flags (global):
#   --providers-dir <dir>          same as ARTH_PROVIDERS_DIR
#   -h | --help
#
# Env:
#   ARTH_PROVIDERS_DIR             override the descriptor dir (default <repo>/providers)
#
# Exit codes:
#   0  success — INCLUDING "providers/ absent" (silent, zero stdout, zero writes)
#   1  validation failure / probe subcommand error (a FAILED probe still exits 0)
#   2  usage error (unknown subcommand, unknown provider name, bad flag)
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
PY="$ARTH_SELF_DIR/lib/provider_registry.py"

[ -f "$PY" ] || { echo "provider-registry.sh: missing $PY" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "provider-registry.sh: python3 not found" >&2; exit 3; }
python3 -I -c 'import os, pwd, site, sys; sys.path.append(site.getusersitepackages()); _r = os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _p = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _p not in sys.path and os.path.isdir(_p) and sys.path.append(_p); import yaml' 2>/dev/null || {
  echo "provider-registry.sh: PyYAML missing. Fix: python3 -m pip install pyyaml" >&2; exit 3; }

exec python3 -I -c 'import os,pwd,runpy,site,sys; p=os.path.realpath(sys.argv[1]); sys.path.insert(0,os.path.dirname(p)); sys.path.append(site.getusersitepackages()); _r=os.path.relpath(site.getusersitepackages(), os.path.expanduser("~")); _q=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, _r); _q not in sys.path and os.path.isdir(_q) and sys.path.append(_q); sys.argv=sys.argv[1:]; runpy.run_path(p, run_name="__main__")' "$PY" --repo-root "$REPO_DIR" "$@"
