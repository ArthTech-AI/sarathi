#!/usr/bin/env bash
# Compatibility shim for one release (removed in 1.2.0), source only: it is not
# in hook-defs.json, so it is never compiled. A symlink install that synced
# before the rename still points its settings.json hook entry at this path; the
# hook input arrives on stdin and is passed through unchanged.
# Toolkit code only through the ONE resolver (OD-47): hooks/lib/arth-toolkit.sh.
_arth_boot="${BASH_SOURCE[0]}"
while [ -L "$_arth_boot" ]; do _arth_bl="$(readlink "$_arth_boot" 2>/dev/null || true)"; [ -n "$_arth_bl" ] || break; case "$_arth_bl" in /*) _arth_boot="$_arth_bl" ;; *) _arth_boot="$(dirname "$_arth_boot")/$_arth_bl" ;; esac; done
# shellcheck source=/dev/null
if . "$(cd "$(dirname "$_arth_boot")" 2>/dev/null && pwd -P)/lib/arth-toolkit.sh" 2>/dev/null; then arth_tk_init "${BASH_SOURCE[0]}" || arth_tk_unresolved; else printf '%s\n' "Arth: toolkit code not found next to this hook (a copy inside the project?), so it runs nothing. Fix: install Arth as a plugin, or set \"toolkit_dir\" in ~/.arthai/config.json and re-run the installer." >&2; [ "${_arth_deny:-}" = 1 ] && exit 2; exit 0; fi
unset _arth_boot _arth_bl
_arth_target="$(arth_tk_path hooks/decisions-route-outcome.sh)"
[ -n "$_arth_target" ] || exit 0
exec bash "$_arth_target" "$@"
