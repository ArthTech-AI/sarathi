#!/bin/bash
# PostToolUse: compare shared spec body with its recorded hash; read-only.
set -euo pipefail
# Toolkit code only through the ONE resolver, Python only through arth_py (OD-47):
# hooks/lib/arth-toolkit.sh, found next to this hook's REAL file (symlinks followed).
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl

INPUT=$(cat)
# Claude Code shows a PostToolUse hook's plain stdout to the user only; the
# model sees hookSpecificOutput.additionalContext (verified live, 2.1.332).
_drift_event="$(printf '%s' "$INPUT" | arth_py -c 'import json,sys
try: print(json.load(sys.stdin).get("hook_event_name") or "")
except Exception: print("")' 2>/dev/null || true)"
_drift_out="$(arth_py - 3<<<"$INPUT" <<'PY'
import hashlib, json, os, re, sys
from pathlib import Path
try:
    with os.fdopen(3) as payload_stream:
        payload = json.load(payload_stream)
    args = payload.get('tool_input', {})
    file = Path(args.get('file_path', args.get('filePath', '')))
    if '/.claude/specs/' not in str(file) or file.suffix != '.md' or not file.is_file():
        sys.exit(0)
    if file.stat().st_size > 1048576:
        print('SPEC_DRIFT_UNVERIFIED: spec exceeds 1 MiB; compare manually.')
        sys.exit(0)
    content = file.read_text()
    match = re.match(r'^---\s*\n(.*?)\n---', content, re.DOTALL)
    if not match:
        sys.exit(0)
    metadata = {}
    for line in match.group(1).splitlines():
        if ':' in line:
            key, value = line.split(':', 1)
            metadata[key.strip()] = value.strip()
    stored = metadata.get('spec_hash')
    if not stored or stored == 'PENDING':
        sys.exit(0)
    body = re.sub(r'^---\s*\n.*?\n---\s*\n', '', content, count=1, flags=re.DOTALL)
    current = hashlib.sha256(' '.join(body.split()).encode()).hexdigest()
    if stored == current:
        sys.exit(0)
    feature = metadata.get('feature', 'unknown')[:200]
    if metadata.get('kind') == 'design-spec':
        print(f"DESIGN_SPEC_DRIFT_DETECTED: Design spec for '{feature}' has been edited (spec_hash mismatch). Run /planning {feature} --design-spec-only to regenerate from the PRD. (--sync mode lands in v1.1.)")
    else:
        print(f"SPEC_DRIFT_DETECTED: Spec for '{feature}' has changed since the plan was created. Run /planning {feature} --sync to update the plan, or /planning {feature} full to re-plan from scratch.")
except (OSError, ValueError, TypeError, AttributeError):
    print('SPEC_DRIFT_UNVERIFIED: could not read the edited spec.')
PY
)"
[ -n "$_drift_out" ] || exit 0
if [ "$_drift_event" = "PostToolUse" ]; then
    printf '%s' "$_drift_out" | arth_py -c 'import json,sys; print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": sys.stdin.read().strip()}}))'
else
    printf '%s\n' "$_drift_out"
fi
