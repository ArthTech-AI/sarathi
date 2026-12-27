# shellcheck shell=bash
# arth-toolkit.sh: the ONE place toolkit shell code resolves toolkit code, and the
# ONE way it runs Python (owner decisions OD-47/OD-49, v1.0.5 security fix).
#
# Hooks and toolkit scripts run in whatever project the user opened, and a cloned
# repo controls every file under it. So toolkit code (skills/_lib/*, scripts/*,
# hooks/decisions/*) comes only from a root that is NOT inside the project:
#   1. CLAUDE_PLUGIN_ROOT — set by the host (Claude Code's plugin loader, or the
#      shell for a symlink install);
#   2. the hook's / script's own real location, with symlinks followed;
#   3. ~/.claude-agents.
# Any candidate inside the project is refused, always: that closes the symlink
# install, where `dirname "${BASH_SOURCE[0]}"` pointed at <project>/.claude/hooks
# and so at <project>/.claude/skills/_lib (OD-49a). Copy-mode installs (the hook
# file itself lives in the project) therefore get no toolkit code and the hooks
# do nothing; re-run the installer. Python always runs with -I (no cwd on
# sys.path, no PYTHON* env, no user site), heredoc forms included.
#
# Sourced by every hook through this fixed bootstrap (suite 138 checks the text):
#   _arth_boot="${BASH_SOURCE[0]}"
#   while [ -L "$_arth_boot" ]; do ...; done
#   . "<real dir of the hook>/lib/arth-toolkit.sh" && arth_tk_init "${BASH_SOURCE[0]}"

_arth_realdir() { (cd "$1" 2>/dev/null && pwd -P); }

# The ONE line every hook prints when no toolkit root resolves (OD-61).
ARTH_TK_FIX_LINE="Arth: toolkit code not found outside this project, so Arth hooks run nothing here. Fix: install Arth as a plugin, or set \"toolkit_dir\" (an absolute path outside the project) in ~/.arthai/config.json."

# _arth_config_toolkit_dir: "toolkit_dir" from the user's ~/.arthai/config.json,
# parsed as data (never sourced). Ignored unless the file is a regular file owned
# by this user, and the value is an absolute path. The candidate still goes
# through every refusal in arth_tk_init.
_arth_config_toolkit_dir() {
    local cfg="${HOME:-/nonexistent}/.arthai/config.json"
    [ -f "$cfg" ] && [ ! -L "$cfg" ] && [ -O "$cfg" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 -I -c 'import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
v = d.get("toolkit_dir") if isinstance(d, dict) else None
if isinstance(v, str) and v.startswith("/") and "\n" not in v:
    print(v)' "$cfg" 2>/dev/null || true
}

# arth_tk_init HOOK_OR_SCRIPT_PATH: fills ARTH_TK_ROOTS (in order) and
# ARTH_TK_ROOT (the first). Returns 1 when no toolkit root is available.
# Candidates: CLAUDE_PLUGIN_ROOT, the caller's own real location, ~/.claude-agents,
# then "toolkit_dir" from ~/.arthai/config.json. Every candidate must be absolute
# and resolve, and its real path must not sit under the project's real path:
# CLAUDE_PLUGIN_ROOT included, since a project .claude/settings.json can set env
# (OD-58).
arth_tk_init() {
    local self proj cand root cfgdir
    self="$(_arth_resolve_link "${1:-}")"
    ARTH_TK_ROOT=""
    ARTH_TK_ROOTS=()
    arth_tk_normalise_env || return 1
    proj="$(_arth_realdir "${CLAUDE_PROJECT_DIR:-$PWD}")" || proj=""
    # Fail CLOSED (OD-47/M2): with no resolvable project directory the refusal
    # below cannot run, so take no toolkit root at all.
    [ -n "$proj" ] || return 1
    cfgdir="$(_arth_config_toolkit_dir)"
    for cand in "${CLAUDE_PLUGIN_ROOT:-}" "$(dirname "$self")/.." "${HOME:-/nonexistent}/.claude-agents" "$cfgdir"; do
        [ -n "$cand" ] || continue
        # A relative root resolves against the cwd, which a repo can influence:
        # only absolute candidates count.
        case "$cand" in /*) ;; *) continue ;; esac
        root="$(_arth_realdir "$cand")" || continue
        [ -n "$root" ] || continue
        [ -d "$root/skills/_lib" ] || continue
        case "$root/" in "$proj"/*) continue ;; esac          # never toolkit code from the project
        ARTH_TK_ROOTS+=("$root")
        [ -n "$ARTH_TK_ROOT" ] || ARTH_TK_ROOT="$root"
    done
    [ -n "$ARTH_TK_ROOT" ]
}

# arth_tk_unresolved: what a hook does when arth_tk_init found no root (OD-61):
# print the one fix line on stderr, then stop. A guard hook (it sets
# _arth_deny=1 before the bootstrap) DENIES the call (exit 2, the reason on
# stderr reaches Claude); every other hook exits 0 having run nothing.
arth_tk_unresolved() {
    if [ "${_arth_deny:-}" = 1 ]; then
        printf 'Arth guard blocked this call. %s\n' "${ARTH_TK_FIX_LINE#Arth: }" >&2
        exit 2
    fi
    printf '%s\n' "$ARTH_TK_FIX_LINE" >&2
    exit 0
}

# arth_tk_path REL: the first candidate root that has REL, else nothing. Per-file
# search lets a plugin root supply the lib while the hook's own dir supplies its
# question files, and vice versa.
arth_tk_path() {
    local r
    for r in "${ARTH_TK_ROOTS[@]:-}"; do
        [ -n "$r" ] || continue
        if [ -e "$r/$1" ]; then printf '%s' "$r/$1"; return 0; fi
    done
    return 0
}

# arth_tk_url_allowed URL KEYS... (OD-62): 0 when a project-sourced remote URL may
# be used — loopback, or one a key in the user's own ~/.arthai/config.json records
# (checked in order; the first match wins). Anything else: 1. A token is attached
# only where this returns 0.
# One check for every site (arth_envfile.py url-ok): a glob like http://localhost:*
# also matches http://localhost:1@evil.example.com, whose host is evil.example.com.
arth_tk_url_allowed() {
    local lib
    lib="$(arth_tk_path skills/_lib/arth_envfile.py)"
    [ -n "$lib" ] || return 1
    arth_py "$lib" url-ok "$@" 2>/dev/null
}

# arth_tk_normalise_env (OD-66): the environment a hook or lib inherited can be
# set by a project's .claude/settings.json env block, so nothing in it is trusted
# raw. HOME must be absolute and outside the project (else the real user home
# from passwd, else nothing resolves and the caller fails closed); PATH keeps
# only non-empty absolute entries; CLAUDE_PROJECT_DIR counts only when it names
# the cwd or the cwd's git root (matched by inode/realpath, never a link).
# Runs at the top of arth_tk_init and in the libs that source this file, so the
# ONE definition covers every later $HOME/$PATH/$CLAUDE_PROJECT_DIR use.
arth_tk_normalise_env() {
    # Builtins only for the walks (callers such as decisions.sh must work with an
    # EMPTY PATH, and a missing `dirname` once made an unbounded loop); every walk
    # is bounded by its path depth.
    local _pwd _real _gr _cur _home _st _n
    _pwd="$(pwd -P 2>/dev/null)" || return 1
    [ -n "$_pwd" ] || return 1
    # CLAUDE_PROJECT_DIR: keep only the cwd or the cwd's git root
    if [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
        _real="$(_arth_realdir "${CLAUDE_PROJECT_DIR%/}")" || _real=""
        if [ -n "$_real" ] && [ "$_real" != "/" ] && [ "$_real" != "$_pwd" ]; then
            _gr="$_pwd"; _n=0
            while [ -n "$_gr" ] && [ "$_gr" != "/" ] && [ ! -e "$_gr/.git" ] && [ "$_n" -lt 256 ]; do
                _gr="${_gr%/*}"; _n=$((_n + 1))
            done
            [ -n "$_gr" ] && [ -e "$_gr/.git" ] && [ "$_real" = "$_gr" ] || unset CLAUDE_PROJECT_DIR
        elif [ -z "$_real" ] || [ "$_real" = "/" ]; then
            unset CLAUDE_PROJECT_DIR
        fi
    fi
    # PATH: only non-empty absolute entries (a relative entry resolves against
    # the project, so a repo's "./python3" would run). An empty PATH stays empty.
    local _np="" _rest="${PATH:-}"
    while [ -n "$_rest" ]; do
        case "$_rest" in
            *:*) _cur="${_rest%%:*}"; _rest="${_rest#*:}" ;;
            *)   _cur="$_rest"; _rest="" ;;
        esac
        case "$_cur" in /*) _np="${_np:+$_np:}$_cur" ;; esac
    done
    PATH="$_np"
    export PATH
    # HOME: absolute, resolvable, outside the project — else the passwd home
    local _proj
    _proj="$(_arth_realdir "${CLAUDE_PROJECT_DIR:-$PWD}")" || _proj="$_pwd"
    _st=0
    case "${HOME:-}" in /*) ;; *) _st=1 ;; esac
    if [ "$_st" = 0 ]; then
        _real="$(_arth_realdir "$HOME")" || _real=""
        [ -n "$_real" ] || _st=1
        [ "$_st" = 0 ] && case "$_real/" in "$_proj"/*) _st=1 ;; esac
    fi
    if [ "$_st" = 1 ]; then
        # the real user home from passwd, never from a shell tilde (a tilde with a
        # variable never expands): getent (Linux), dscacheutil (macOS), else
        # python3's pwd module; all fail closed
        _home=""
        if command -v getent >/dev/null 2>&1 && command -v id >/dev/null 2>&1; then
            _home="$(getent passwd "$(id -u)" 2>/dev/null)" || _home=""
            _home="${_home#*:*:*:*:*:}"; _home="${_home%%:*}"
        fi
        if [ -z "$_home" ] && command -v dscacheutil >/dev/null 2>&1 && command -v id >/dev/null 2>&1; then
            _home="$(dscacheutil -q user -a uid "$(id -u)" 2>/dev/null)" || _home=""
            case "$_home" in *"dir: "*) _home="${_home#*dir: }"; _home="${_home%%
*}" ;; *) _home="" ;; esac
        fi
        if [ -z "$_home" ] && command -v python3 >/dev/null 2>&1; then
            _home="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null)" || _home=""
        fi
        [ -n "$_home" ] || return 1
        case "$_home/" in "$_proj"/*) return 1 ;; esac
        HOME="$_home"
    fi
    export HOME
    return 0
}

# arth_tk_proj_path_ok PROJECT FILE: the shell mirror of arth_envfile.py's
# project_path_ok (OD-63, reads and writes): FILE absolute, no ".." component,
# reached from PROJECT through real directories (the root matched by inode via
# stat, so name aliases like /var vs /private/var change nothing), no symlinked
# component, and an existing FILE is a regular file. PROJECT "/" never counts.
_arth_same_dir() {   # $1 $2: 0 when both name the same directory (physical path)
    # Builtins only and portable (L-81: no BSD-then-GNU `stat` fallback — GNU
    # `stat -f` succeeds with different output); pwd -P resolves /var vs
    # /private/var the same way on both platforms.
    local a b
    [ -d "$1" ] && [ -d "$2" ] || return 1
    a="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    b="$(cd "$2" 2>/dev/null && pwd -P)" || return 1
    [ -n "$a" ] && [ "$a" = "$b" ]
}
arth_tk_proj_path_ok() {
    local proj="$1" f="$2" d cur names=""
    [ -n "$proj" ] && [ "$proj" != "/" ] || return 1
    [ -n "$f" ] || return 1
    case "$f" in /*) ;; *) return 1 ;; esac
    case "/$f/" in */../*) return 1 ;; esac     # a lexical ".." component (never a name like a..b)
    [ -d "$proj" ] || return 1
    # find the project root above FILE's directory (walking up, links never followed)
    d="$(dirname "$f")"
    local root="" tail=""
    cur="$d"
    while :; do
        if _arth_same_dir "$cur" "$proj"; then root="$cur"; break; fi
        [ "$cur" = "/" ] && break
        tail="$(basename "$cur") $tail"
        cur="$(dirname "$cur")"
    done
    [ -n "$root" ] && [ "$root" != "/" ] || return 1
    # walk down: existing components are real dirs; after the first missing one,
    # nothing below may exist
    local missing=0
    d="$root"
    for cur in $tail; do
        [ -n "$cur" ] || continue
        d="$d/$cur"
        if [ "$missing" = 1 ]; then
            [ ! -e "$d" ] || return 1
            continue
        fi
        if [ -L "$d" ]; then return 1; fi
        if [ ! -e "$d" ]; then missing=1; continue; fi
        [ -d "$d" ] || return 1
    done
    # final component: never a link; existing means regular file
    [ ! -L "$f" ] || return 1
    if [ -e "$f" ]; then [ -f "$f" ] || return 1; fi
    return 0
}

# arth_tk_proj_writable FILE: the OD-63 check for a hook reading or writing FILE
# in the project it was opened with (the validated CLAUDE_PROJECT_DIR, else cwd).
arth_tk_proj_writable() {
    local proj="${CLAUDE_PROJECT_DIR:-$PWD}"
    arth_tk_proj_path_ok "$proj" "$1"
}

# _arth_resolve_link PATH: PATH with every symlink in its last component followed.
_arth_resolve_link() {
    local p="$1" l
    while [ -L "$p" ]; do
        l="$(readlink "$p" 2>/dev/null || true)"
        [ -n "$l" ] || break
        case "$l" in /*) p="$l" ;; *) p="${p%/*}/$l" ;; esac
    done
    printf '%s' "$p"
}

# arth_py ARGS...: the ONE way toolkit shell code runs Python. Always -I. For a
# script run (first argument is a file, not an option), the script's own real
# directory goes on sys.path (-I drops it) so it can import its siblings; the
# working directory never does (OD-49b).
arth_py() {
    case "${1:-}" in
        -* | "") python3 -I "$@" ;;
        *)
            local _arth_script="$1"
            shift
            python3 -I -c 'import os, runpy, sys
p = os.path.realpath(sys.argv[1])
sys.path.insert(0, os.path.dirname(p))
sys.argv = sys.argv[1:]
runpy.run_path(p, run_name="__main__")' "$_arth_script" "$@"
            ;;
    esac
}

# Run as a program (skill markdown, OD-60):
#   bash <root>/hooks/lib/arth-toolkit.sh root '${CLAUDE_PLUGIN_ROOT}'
# prints the toolkit root, or prints the fix line on stderr and exits 1 (the
# caller's path then names no file: nothing runs). The argument is single-quoted
# in the markdown, so it is either the plugin path Claude Code's loader wrote in,
# or the unexpanded text '${CLAUDE_PLUGIN_ROOT}' (a symlink install), which is
# ignored: an environment value, which a project's settings can set, never counts.
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${1:-}" = root ]; then
    case "${2:-}" in /*) CLAUDE_PLUGIN_ROOT="$2" ;; *) CLAUDE_PLUGIN_ROOT="" ;; esac
    if arth_tk_init "$(cd "$(dirname "$(_arth_resolve_link "$0")")" 2>/dev/null && pwd -P)/../lib-cli"; then
        printf '%s\n' "$ARTH_TK_ROOT"
        exit 0
    fi
    printf '%s\n' "$ARTH_TK_FIX_LINE" >&2
    exit 1
fi
