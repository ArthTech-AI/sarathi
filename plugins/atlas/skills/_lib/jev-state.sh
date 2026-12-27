#!/usr/bin/env bash
# Compatibility shim for one release (removed in 1.2.0): this file's old name
# still appears in user-overridden skills and symlink installs. It runs the
# renamed wrapper that sits next to it, with the same arguments, stdin, stdout
# and exit code.
# Self-location (OD-54): resolve THIS script's symlink first, then its directory
# with pwd -P, so toolkit siblings are found from the real file, never the cwd.
_arth_self="${BASH_SOURCE[0]}"
while [ -L "$_arth_self" ]; do _arth_link="$(readlink "$_arth_self" 2>/dev/null || true)"; [ -n "$_arth_link" ] || break; case "$_arth_link" in /*) _arth_self="$_arth_link" ;; *) _arth_self="${_arth_self%/*}/$_arth_link" ;; esac; done
_arth_dir="${_arth_self%/*}"; [ "$_arth_dir" = "$_arth_self" ] && _arth_dir="."
ARTH_SELF_DIR="$(cd "$_arth_dir" && pwd -P)"   # builtins only: works with an empty PATH
unset _arth_dir
unset _arth_self _arth_link


_self="${ARTH_SELF_DIR}/$(basename "$0")"
# Follow symlinks so a linked install finds the target next to the real file.
while [ -L "$_self" ]; do
    _link="$(readlink "$_self")"
    case "$_link" in /*) _self="$_link" ;; *) _self="$(dirname "$_self")/$_link" ;; esac
done
exec bash "$(cd "$(dirname "$_self")" && pwd -P)/decisions-state.sh" "$@"
