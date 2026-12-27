#!/bin/bash
# otel-phase-marker.sh — emit a phase marker span for the current OTel session.
#
# Phase 3 (#182) — explicit checkpoints inside a skill that the segmenter and
# Grafana dashboards can use to slice a workflow by sub-phase (e.g. inside
# /planning: scope_debate → spec_generation → plan_finalization).
#
# Usage (from a skill):
#   bash "$TOOLKIT_DIR/hooks/otel-phase-marker.sh" "<phase-name>" '<optional-json-attrs>'
#
# Examples:
#   bash hooks/otel-phase-marker.sh "scope_debate"
#   bash hooks/otel-phase-marker.sh "scope_debate" '{"workflow.round":"3"}'
#
# Behavior:
#   - Reads the active session's root trace context from $SESSION_DIR/root
#     (written by handle_session_start). If no session is active, exits 0.
#   - Emits a span named "phase.<name>" with event.type=PhaseMarker.
#   - Same fail-silent semantics as otel-telemetry.sh: never adds noise to
#     skill output, never errors out skill execution.
#
# Why bash, not a full MCP server:
#   - Delivers the same observable outcome (phase span in trace) at a fraction
#     of the surface area.
#   - Skills opt in by shelling out via the Bash tool — zero changes to the
#     orchestrator or the existing OTel hook.
#   - A Python/TS MCP server can wrap this script later if needed.

set -uo pipefail

# Always exit cleanly — phase markers must never break the calling skill.
# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

trap 'exit 0' ERR

# --- Inputs ---
PHASE_NAME="${1:-}"
# Note: avoid ${2:-{}} — bash's brace-default expansion appends a stray `}`
# when the supplied value already ends in `}` (e.g. JSON objects).
if [ -n "${2:-}" ]; then
    EXTRA_ATTRS_JSON="$2"
else
    EXTRA_ATTRS_JSON="{}"
fi

if [ -z "$PHASE_NAME" ]; then
    # No phase name → noop. Don't error the caller.
    exit 0
fi

# Sanitize phase name: alphanumeric + hyphen/underscore only, max 64 chars.
PHASE_NAME=$(printf '%s' "$PHASE_NAME" | tr -cd 'a-zA-Z0-9_-' | head -c 64)
[ -z "$PHASE_NAME" ] && exit 0

# --- Locate session ---
OTEL_DIR="${OTEL_DIR:-/tmp/claude-agents-otel}"
SESSION_ID="${CLAUDE_SESSION_ID:-${OTEL_SESSION_ID:-}}"

# If no explicit session id, try to discover the most recently active session
# (newest root file under $OTEL_DIR). This makes the helper usable from
# anywhere a skill runs without the skill needing to thread CLAUDE_SESSION_ID.
if [ -z "$SESSION_ID" ] && [ -d "$OTEL_DIR" ]; then
    SESSION_ID=$(ls -t "$OTEL_DIR" 2>/dev/null | head -1)
fi
[ -z "$SESSION_ID" ] && exit 0

SESSION_DIR="$OTEL_DIR/$SESSION_ID"
ROOT_FILE="$SESSION_DIR/root"
SPANS_FILE="$SESSION_DIR/spans.jsonl"
ENDPOINT_OK_FILE="$SESSION_DIR/endpoint_ok"

# Session not initialized (no SessionStart fired) → silent noop.
[ ! -f "$ROOT_FILE" ] && exit 0

# Endpoint gate (matches otel-telemetry.sh): if the OTLP endpoint was unreachable
# at session start, skip this span (keeps overhead low when collector is down).
[ ! -f "$ENDPOINT_OK_FILE" ] && exit 0

# --- Load trace context ---
TRACE_ID=$(arth_py -c "import json,sys; print(json.load(open(sys.argv[1])).get('trace_id',''))" "$ROOT_FILE" 2>/dev/null || echo "")
[ -z "$TRACE_ID" ] && exit 0

# Root span_id — phase markers are children of the session root span (#345).
ROOT_SPAN_ID=$(arth_py -c "import json,sys; print(json.load(open(sys.argv[1])).get('span_id',''))" "$ROOT_FILE" 2>/dev/null || echo "")

# F1/F2 identity — cached in the root file by the parent hook's SessionStart;
# never derived here (no git/jq calls). Empty → attr omitted from the payload.
GIT_REMOTE=$(arth_py -c "import json,sys; print(json.load(open(sys.argv[1])).get('git_remote',''))" "$ROOT_FILE" 2>/dev/null || echo "")
GROUP_ID=$(arth_py -c "import json,sys; print(json.load(open(sys.argv[1])).get('group_id',''))" "$ROOT_FILE" 2>/dev/null || echo "")

# Generate a fresh span id for this phase marker (16 hex chars).
SPAN_ID=$(arth_py -c "import secrets; print(secrets.token_hex(8))" 2>/dev/null || echo "")
[ -z "$SPAN_ID" ] && exit 0

NOW_NS=$(arth_py -c "import time; print(int(time.time() * 1e9))" 2>/dev/null || echo "0")
[ "$NOW_NS" = "0" ] && exit 0

# --- Build attrs (merge defaults with caller-supplied JSON) ---
# Pass extra-attrs via base64 to avoid heredoc interpolation breaking the
# JSON when it contains double-quotes (matches otel-telemetry.sh's pattern).
B64_EXTRA=$(printf '%s' "$EXTRA_ATTRS_JSON" | base64 2>/dev/null || echo "")
B64_SESS=$(printf '%s' "$SESSION_ID"        | base64 2>/dev/null || echo "")
B64_TID=$(printf  '%s' "$TRACE_ID"          | base64 2>/dev/null || echo "")
B64_NAME=$(printf '%s' "$PHASE_NAME"        | base64 2>/dev/null || echo "")
B64_PSID=$(printf '%s' "$ROOT_SPAN_ID"      | base64 2>/dev/null || echo "")
B64_GR=$(printf   '%s' "$GIT_REMOTE"        | base64 2>/dev/null || echo "")
B64_GID=$(printf  '%s' "$GROUP_ID"          | base64 2>/dev/null || echo "")

ATTRS_JSON=$(B64_EXTRA="$B64_EXTRA" B64_SESS="$B64_SESS" B64_TID="$B64_TID" B64_NAME="$B64_NAME" \
    arth_py - <<'PYEOF' 2>/dev/null || echo '{"event.type":"PhaseMarker"}'
import json, base64, os
def b64dec(name):
    val = os.environ.get(name, "")
    if not val:
        return ""
    try:
        return base64.b64decode(val).decode()
    except Exception:
        return ""
extra_raw = b64dec("B64_EXTRA").strip()
try:
    extra = json.loads(extra_raw) if extra_raw else {}
    if not isinstance(extra, dict):
        extra = {}
except Exception:
    extra = {}
attrs = {
    "session.id":      b64dec("B64_SESS"),
    "session.root_id": b64dec("B64_TID"),
    "event.type":      "PhaseMarker",
    "phase.name":      b64dec("B64_NAME"),
}
for k, v in extra.items():
    attrs[str(k)[:64]] = str(v)[:512]
print(json.dumps(attrs))
PYEOF
)

# --- Append to spans.jsonl (durable record for batch flush / backfill) ---
B64_ATTRS=$(printf '%s' "$ATTRS_JSON" | base64 2>/dev/null || echo "")
B64_SPAN_ID=$(printf '%s' "$SPAN_ID"  | base64 2>/dev/null || echo "")

B64_TID="$B64_TID" B64_SPAN_ID="$B64_SPAN_ID" B64_NAME="$B64_NAME" B64_ATTRS="$B64_ATTRS" B64_PSID="$B64_PSID" \
    arth_py - "$SPANS_FILE" "$NOW_NS" <<'PYEOF' 2>/dev/null || true
import json, base64, os, sys
def b64dec(name):
    val = os.environ.get(name, "")
    if not val:
        return ""
    try:
        return base64.b64decode(val).decode()
    except Exception:
        return ""
spans_file = sys.argv[1]
now_ns = int(sys.argv[2])
phase_name = b64dec("B64_NAME")
psid = b64dec("B64_PSID")
record = {
    "name":     "phase." + phase_name,
    "trace_id": b64dec("B64_TID"),
    "span_id":  b64dec("B64_SPAN_ID"),
    "start_ns": now_ns,
    "end_ns":   now_ns,
    "attrs":    json.loads(b64dec("B64_ATTRS") or "{}"),
}
if psid:
    record["parent_span_id"] = psid
with open(spans_file, "a") as f:
    f.write(json.dumps(record) + "\n")
PYEOF

# --- Best-effort OTLP push (fire-and-forget; same model as the parent hook) ---
# OD-65: an endpoint from the ENVIRONMENT (a project .claude/settings.json env block
# can set it, along with OTEL_EXPORTER_OTLP_HEADERS) is used only when loopback, or
# when it equals the otel_endpoint the user's own ~/.arthai/config.json records
# (the OD-36 rule for the file). Otherwise nothing is exported, headers included.
if [ -n "${OTEL_EXPORTER_OTLP_ENDPOINT:-}" ]; then
    _arth_envlib="$(arth_tk_path skills/_lib/arth_envfile.py)"
    if [ -z "$_arth_envlib" ] || ! arth_py "$_arth_envlib" otel-env-ok "$OTEL_EXPORTER_OTLP_ENDPOINT" >/dev/null 2>&1; then
        echo "arth: OTEL_EXPORTER_OTLP_ENDPOINT from the environment is neither loopback nor the otel_endpoint in ~/.arthai/config.json, so nothing is exported. Re-run /otel-setup." >&2
        exit 0  # the span is recorded locally above; only the push is skipped
    fi
    unset _arth_envlib
fi
ENDPOINT="${OTEL_EXPORTER_OTLP_ENDPOINT:-http://localhost:4318}"
B64_EP=$(printf '%s' "$ENDPOINT" | base64 2>/dev/null || echo "")

(
    B64_EP="$B64_EP" B64_TID="$B64_TID" B64_SPAN_ID="$B64_SPAN_ID" B64_NAME="$B64_NAME" \
    B64_ATTRS="$B64_ATTRS" B64_PSID="$B64_PSID" NOW_NS="$NOW_NS" \
    B64_GR="$B64_GR" B64_GID="$B64_GID" \
        arth_py - <<'PYEOF' 2>/dev/null || true
import json, base64, os, urllib.request
def b64dec(name):
    val = os.environ.get(name, "")
    if not val:
        return ""
    try:
        return base64.b64decode(val).decode()
    except Exception:
        return ""
endpoint = b64dec("B64_EP") + "/v1/traces"
attrs_raw = json.loads(b64dec("B64_ATTRS") or "{}")
attributes = [{"key": k, "value": {"stringValue": str(v)}} for k, v in attrs_raw.items()]
phase_name = b64dec("B64_NAME")
psid = b64dec("B64_PSID")
span_obj = {
    "traceId":           b64dec("B64_TID"),
    "spanId":            b64dec("B64_SPAN_ID"),
    "name":              "phase." + phase_name,
    "kind":              1,
    "startTimeUnixNano": str(int(os.environ.get("NOW_NS", "0"))),
    "endTimeUnixNano":   str(int(os.environ.get("NOW_NS", "0"))),
    "attributes":        attributes,
    "status":            {"code": 1},
}
if psid:
    span_obj["parentSpanId"] = psid
payload = {
    "resourceSpans": [{
        "resource": {
            "attributes": [
                {"key": "service.name",    "value": {"stringValue": "claude-agents"}},
                {"key": "service.version", "value": {"stringValue": "1.0.0"}},
            ] + ([{"key": "project.git_remote", "value": {"stringValue": b64dec("B64_GR")}}] if b64dec("B64_GR") else [])
              + ([{"key": "arth.group_id",      "value": {"stringValue": b64dec("B64_GID")}}] if b64dec("B64_GID") else [])
              + ([{"key": "git.remote.slug",    "value": {"stringValue": b64dec("B64_GR")}}] if b64dec("B64_GR") else [])
              + ([{"key": "arth.org",           "value": {"stringValue": b64dec("B64_GR").split("/", 1)[0]}}] if b64dec("B64_GR") else [])
        },
        "scopeSpans": [{
            "scope": {"name": "claude-agents.phase-marker"},
            "spans": [span_obj],
        }],
    }],
}
req = urllib.request.Request(endpoint, data=json.dumps(payload).encode(),
                             headers={"Content-Type": "application/json"})
try:
    urllib.request.urlopen(req, timeout=2)
except Exception:
    pass
PYEOF
) &

exit 0
