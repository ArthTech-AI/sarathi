#!/usr/bin/env python3
"""env-write.py: the only writer of the toolkit's KEY=value env files.

`claude -p` denies direct writes under `.claude/` (#778). state-write.py
refuses these files on purpose, because hooks and install.sh read them (and
used to SOURCE two of them). This helper writes them through the shared schema
in arth_envfile.py: allowlisted keys only, values that can never execute when
sourced, and a loopback-only OTEL endpoint (v1.0.5 design, owner decisions §12).

Targets are NAMES, never paths:
    otel       .claude/.arth-otel.env
    conf       .claude/.claude-agents.conf      (USER_ROLE only)
    decisions  the decisions env file the wrapper reads: the current name when
               it is a file, else the legacy name when that is, else the current
               name (decisions.py env_file_path(); both names come from there).

Usage:
    env-write.py set <otel|conf|decisions> [--replace] [--stdin] [KEY=VALUE ...]
        Merge the keys into the file (or, with --replace, write exactly them).
        --stdin also reads KEY=VALUE lines from stdin (use it for secrets).
    env-write.py unset <name> KEY ...
    env-write.py remove <name>               decisions removes BOTH file names
    env-write.py decisions-mode <off|shadow|enforce>
        Set the mode in EVERY decisions env file present (both names, both key
        names), so every reader sees it. `off` always wins at this rung: a
        symlink at the path is replaced by a regular file (its target is never
        touched), and lines that fail the schema (including `export` lines,
        which the readers ignore) are dropped and reported. After an `off`, the
        mode is resolved the way decisions.py resolves it (shell env, project
        qa-config.json incl. per-gate modes, global ~/.arthai/config.json); if any
        of those still says shadow/enforce it prints `OFF NOT EFFECTIVE` and
        exits 5. ARTH_DECISIONS_STATE_DIR (or its legacy alias) is honoured when it
        is a plain relative directory inside the project; anything else exits 3.
    env-write.py check <name>                read-only; exit 3 on an invalid line

The project root is $CLAUDE_PROJECT_DIR, else $PWD, else the cwd. A root that
is the home directory (by $HOME, ~ or the passwd entry, compared by inode) or
`/` is refused. All file operations run through a directory fd for `.claude`
opened with O_NOFOLLOW, so a `.claude` swapped for a symlink cannot redirect
a write. Writes are atomic (temp + fsync + rename) and never in place. Exit
codes: 0 ok, 2 usage, 3 refused (nothing changed), 4 I/O, 5 written but a
higher setting still turns decisions on (`decisions-mode off` only).
"""
import os
import pwd
import re
import secrets
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import arth_envfile as ef  # noqa: E402

_DEC = ef.schema("decisions")
if len(_DEC["files"]) == 2:
    DECISIONS_NEW, DECISIONS_OLD = _DEC["files"]
else:                                      # decisions.py unreadable: decisions ops refuse
    DECISIONS_NEW, DECISIONS_OLD = ".arth-decisions.env", None
MODE_KEYS = _DEC["mode_keys"]


def fail(code, msg):
    print(("REFUSED: " if code == 3 else "ERROR: ") + msg, file=sys.stderr)
    sys.exit(code)


def say(msg):
    print(msg)


# --------------------------------------------------------------------------
# Root and .claude directory
# --------------------------------------------------------------------------

def open_root():
    if not (os.open in os.supports_dir_fd and os.rename in os.supports_dir_fd):
        fail(4, "this platform has no dir_fd file operations; run the setup interactively")
    root = os.path.abspath(os.environ.get("CLAUDE_PROJECT_DIR") or os.environ.get("PWD") or os.getcwd())
    try:
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    except OSError as e:
        fail(3, f"project root is not a directory: {root} ({e.strerror})")
    st = os.fstat(fd)
    homes = {os.environ.get("HOME") or "", os.path.expanduser("~"), "/"}
    try:
        homes.add(pwd.getpwuid(os.getuid()).pw_dir)
    except (KeyError, OSError):
        pass
    for h in homes:
        try:
            hs = os.stat(h) if h else None
        except OSError:
            continue
        if hs is not None and (hs.st_dev, hs.st_ino) == (st.st_dev, st.st_ino):
            os.close(fd)
            fail(3, f"project root is the home directory or /, refused: {root}")
    return root, fd


_REL = [".claude"]      # the state dir the current operation works in (messages too)


def _state_rel(schema):
    """`.claude`, or for the decisions file the ARTH_DECISIONS_STATE_DIR (or its
    legacy alias) that decisions.py honours. It must be a plain relative path
    inside the project; anything else is refused."""
    if schema != "decisions":
        return ".claude"
    names = ["ARTH_DECISIONS_STATE_DIR"] + [o for n, o in getattr(_DEC.get("module"), "ENV_ALIASES", ())
                                            if n == "ARTH_DECISIONS_STATE_DIR"]
    for n in names:
        v = os.environ.get(n, "")
        if not v:
            continue
        parts = v.rstrip("/").split("/")
        if v.startswith("/") or any(p in ("", ".", "..") or not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", p)
                                    for p in parts):
            fail(3, f"{n}={v} is not a plain relative directory inside the project; refused")
        return "/".join(parts)
    return ".claude"


def open_claude(root_fd, create, rel=None):
    """Open the state dir component by component with O_NOFOLLOW, from the root
    fd, creating missing components when asked. A symlink anywhere is refused."""
    rel = rel or _REL[0]
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    d = root_fd
    for part in rel.split("/"):
        try:
            nd = os.open(part, flags, dir_fd=d)
        except FileNotFoundError:
            if not create:
                return None
            try:
                os.mkdir(part, 0o755, dir_fd=d)
            except FileExistsError:
                pass
            except OSError as e:
                fail(4, f"can't create {rel}: {e.strerror}")
            try:
                nd = os.open(part, flags, dir_fd=d)
            except OSError as e:
                fail(3, f"{rel} is not a real directory (symlink or file): {e.strerror}")
        except OSError as e:
            fail(3, f"{rel} is not a real directory (symlink or file): {e.strerror}")
        d = nd
    return d


def lstat_at(d, name):
    try:
        return os.stat(name, dir_fd=d, follow_symlinks=False)
    except FileNotFoundError:
        return None


def is_file_at(d, name):
    """Path.is_file() semantics (follows a symlink), as decisions.py uses."""
    try:
        return stat.S_ISREG(os.stat(name, dir_fd=d).st_mode)
    except OSError:
        return False


def decisions_target(d):
    if is_file_at(d, DECISIONS_NEW):
        return DECISIONS_NEW
    if is_file_at(d, DECISIONS_OLD):
        return DECISIONS_OLD
    return DECISIONS_NEW


def read_at(d, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=d)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("not a regular file")
        data = os.read(fd, ef.MAX_FILE + 1)
    finally:
        os.close(fd)
    if len(data) > ef.MAX_FILE or b"\0" in data or b"\r" in data:
        raise ValueError("file is too large or has NUL/CR bytes")
    return data.decode("utf-8")


def write_at(d, name, text, mode):
    data = text.encode("utf-8")
    if len(data) > ef.MAX_FILE:
        fail(3, f"{name} would exceed {ef.MAX_FILE} bytes")
    tmp = ".env-write-%s" % secrets.token_hex(8)
    try:
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=d)
    except OSError as e:
        fail(4, f"can't create a temp file in .claude: {e.strerror}")
    try:
        try:
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            os.fchmod(fd, mode)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(tmp, name, src_dir_fd=d, dst_dir_fd=d)   # POSIX rename: atomic replace
        os.fsync(d)
    except OSError as e:
        try:
            os.unlink(tmp, dir_fd=d)
        except OSError:
            pass
        fail(4, f"can't write {_REL[0]}/{name}: {e.strerror}")


# --------------------------------------------------------------------------
# Content model
# --------------------------------------------------------------------------

def parse_existing(schema, text):
    """[(kind, payload)] where kind is 'raw' (comment/blank, kept verbatim) or
    'kv' (export, key, value); plus the list of invalid line numbers."""
    items, bad = [], []
    for n, line in enumerate(text.splitlines(), 1):
        p = ef.parse_line(line)
        if p == "skip":
            if any(ord(c) < 32 and c != "\t" for c in line):
                bad.append(n)
            else:
                items.append(("raw", line))
            continue
        if p is None or not ef.valid(schema, p[1], p[2], p[0]) or \
                any(k == "kv" and v[1] == p[1] for k, v in items):
            bad.append(n)
            continue
        items.append(("kv", p))
    return items, bad


def render(schema, items):
    quoted = ef.schema(schema)["quoted"]
    out = []
    for kind, payload in items:
        if kind == "raw":
            out.append(payload)
            continue
        export, key, value = payload
        out.append("%s%s=%s" % ("export " if export else "", key,
                                '"%s"' % value if quoted else value))
    return "\n".join(out) + "\n"


def set_key(items, key, value):
    for i, (kind, payload) in enumerate(items):
        if kind == "kv" and payload[1] == key:
            items[i] = ("kv", (payload[0], key, value))
            return
    items.append(("kv", (False, key, value)))


def file_mode(schema, st):
    want = ef.schema(schema)["mode"]
    if st is None or schema != "conf":
        return want
    return stat.S_IMODE(st.st_mode) & want          # keep a narrower mode, never widen


def load_target(schema, d, name, op):
    """(items, st, replaced_link). Refuses what `set`/`unset` must not touch."""
    st = lstat_at(d, name)
    if st is None:
        return [], None, False
    if stat.S_ISLNK(st.st_mode):
        return [], None, True                          # never read through a link
    if not stat.S_ISREG(st.st_mode):
        fail(3, f"{_REL[0]}/{name} is not a regular file")
    if st.st_nlink != 1:
        fail(3, f"{_REL[0]}/{name} has {st.st_nlink} hard links; refusing to {op} it")
    if st.st_uid != os.geteuid():
        fail(3, f"{_REL[0]}/{name} is owned by another user")
    try:
        text = read_at(d, name)
    except (OSError, ValueError, UnicodeDecodeError) as e:
        fail(3, f"{_REL[0]}/{name} can't be read safely: {e}")
    items, bad = parse_existing(schema, text)
    if bad:
        fail(3, f"{_REL[0]}/{name} has lines that are not allowlisted KEY=value "
                f"(line {', '.join(map(str, bad))}); fix or delete them, then re-run")
    return items, st, False


# --------------------------------------------------------------------------
# Operations
# --------------------------------------------------------------------------

def parse_pairs(schema, pairs):
    out = []
    for pair in pairs:
        key, sep, value = pair.partition("=")
        if not sep:
            fail(2, f"expected KEY=VALUE, got {pair.split('=')[0]!r}")
        if schema == "conf" and (key != "USER_ROLE" or value not in ef.WRITE_ROLES):
            fail(3, "conf: only USER_ROLE=<%s> is writable here" % "|".join(ef.WRITE_ROLES))
        if not ef.valid(schema, key, value):
            fail(3, f"{schema}: {key} is not an allowed key, or its value is not allowed"
                    + ("" if key in ef.schema(schema)["secret"] else f": {value!r}"))
        if any(k == key for k, _ in out):
            fail(3, f"{key} given twice")
        out.append((key, value))
    return out


def shown(schema, key, value):
    return "<redacted>" if key in ef.schema(schema)["secret"] else value


def op_set(schema, args):
    _REL[0] = _state_rel(schema)
    replace, use_stdin, pairs = False, False, []
    for a in args:
        if a == "--replace":
            replace = True
        elif a == "--stdin":
            use_stdin = True
        else:
            pairs.append(a)
    if use_stdin:
        data = sys.stdin.read(ef.MAX_FILE + 1)
        if len(data) > ef.MAX_FILE:
            fail(3, "stdin is too large")
        pairs += [l for l in data.splitlines() if l.strip()]
    kv = parse_pairs(schema, pairs)
    if not kv:
        fail(2, "nothing to set")
    _, root_fd = open_root()
    d = open_claude(root_fd, create=True)
    name = decisions_target(d) if schema == "decisions" else ef.schema(schema)["files"][0]
    items, st, relinked = load_target(schema, d, name, "update")
    if replace:
        items = []
    for key, value in kv:
        set_key(items, key, value)
    write_at(d, name, render(schema, items), file_mode(schema, st))
    if relinked:
        say(f"replaced a symlink at {_REL[0]}/{name} with a regular file (its target was not touched)")
    say(f"wrote {_REL[0]}/{name} (" + ", ".join(f"{k}={shown(schema, k, v)}" for k, v in kv) + ")")


def op_unset(schema, keys):
    _REL[0] = _state_rel(schema)
    if not keys:
        fail(2, "unset needs at least one KEY")
    for k in keys:
        if k not in ef.schema(schema)["keys"]:
            fail(3, f"{schema}: {k} is not an allowed key")
    _, root_fd = open_root()
    d = open_claude(root_fd, create=False)
    if d is None:
        say("nothing to unset (no .claude directory)")
        return
    name = decisions_target(d) if schema == "decisions" else ef.schema(schema)["files"][0]
    if lstat_at(d, name) is None:
        say(f"nothing to unset ({_REL[0]}/{name} does not exist)")
        return
    items, st, relinked = load_target(schema, d, name, "update")
    if relinked:
        fail(3, f"{_REL[0]}/{name} is a symlink; refusing to unset through it")
    items = [(k, p) for k, p in items if not (k == "kv" and p[1] in keys)]
    write_at(d, name, render(schema, items), file_mode(schema, st))
    say(f"removed {', '.join(keys)} from {_REL[0]}/{name}")


def op_remove(schema):
    _REL[0] = _state_rel(schema)
    _, root_fd = open_root()
    d = open_claude(root_fd, create=False)
    if d is None:
        say("nothing to remove (no .claude directory)")
        return
    for name in ef.schema(schema)["files"]:
        st = lstat_at(d, name)
        if st is None:
            continue
        if stat.S_ISDIR(st.st_mode):
            fail(3, f"{_REL[0]}/{name} is a directory")
        try:
            os.unlink(name, dir_fd=d)                  # removes the entry; never follows a link
        except OSError as e:
            fail(4, f"can't remove {_REL[0]}/{name}: {e.strerror}")
        say(f"removed {_REL[0]}/{name}")


def _off_overrides(root):
    """Settings that still turn decisions on after an `off` at the env-file rung,
    as decisions.py resolves them: [(where, mode)]."""
    mod = _DEC.get("module")
    if mod is None:
        return [("decisions.py", "unreadable")]
    old = os.environ.get("CLAUDE_PROJECT_DIR")
    os.environ["CLAUDE_PROJECT_DIR"] = root
    try:
        found = []
        for n, o in getattr(mod, "ENV_ALIASES", ()):
            if n == "ARTH_DECISIONS_MODE":
                for name in (n, o):
                    v = (os.environ.get(name) or "").strip().lower()
                    if v and v != "off":
                        found.append((f"shell env {name}", v))
        qa = mod._config_sections(mod._load_json(mod.qa_config_path()))
        gates = set()
        for section in qa:
            g = section.get("gates")
            if isinstance(g, dict):
                gates.update(k for k in g if isinstance(k, str))
        def qa_says(gate):
            for section in qa:
                g = section.get("gates")
                if gate and isinstance(g, dict) and isinstance(g.get(gate), dict) and g[gate].get("mode"):
                    return True
                if section.get("mode"):
                    return True
            return False
        for gate in [None] + sorted(gates):
            m = mod.resolve_mode(gate=gate)
            if m != "off" and not found:
                where = "project .claude/qa-config.json" if qa_says(gate) else "~/.arthai/config.json"
                found.append((where + (f" (gate {gate})" if gate else ""), m))
        return found
    finally:
        if old is None:
            os.environ.pop("CLAUDE_PROJECT_DIR", None)
        else:
            os.environ["CLAUDE_PROJECT_DIR"] = old


def _report_off(root):
    over = _off_overrides(root)
    if over:
        for where, m in over:
            say(f"decisions: OFF NOT EFFECTIVE: {where} sets {m}")
        sys.exit(5)


def op_decisions_mode(mode):
    if mode not in ("off", "shadow", "enforce"):
        fail(2, "decisions-mode takes off|shadow|enforce")
    _REL[0] = _state_rel("decisions")
    root, root_fd = open_root()
    d = open_claude(root_fd, create=False)
    present = [n for n in (DECISIONS_NEW, DECISIONS_OLD) if d is not None and lstat_at(d, n) is not None]
    if not present:
        say("decisions: not set up in this project (no env file); nothing to switch")
        if mode == "off":
            _report_off(root)
        return
    # Validate every file before writing any, so a refusal changes nothing.
    plan = []
    for name in present:
        st = lstat_at(d, name)
        if stat.S_ISLNK(st.st_mode):
            if mode != "off":
                fail(3, f"{_REL[0]}/{name} is a symlink; only `off` replaces it")
            plan.append((name, [], None, "replaced a symlink with a regular file (its target was not touched)"))
            continue
        if not stat.S_ISREG(st.st_mode):
            if mode != "off":
                fail(3, f"{_REL[0]}/{name} is not a regular file")
            plan.append((name, None, None, "skipped: not a regular file (no reader uses it)"))
            continue
        try:
            text = read_at(d, name)
        except (OSError, ValueError, UnicodeDecodeError) as e:
            if mode != "off":
                fail(3, f"{_REL[0]}/{name} can't be read safely: {e}")
            text = ""
        items, bad = parse_existing("decisions", text)
        note = ""
        if bad:
            if mode != "off":
                fail(3, f"{_REL[0]}/{name} has invalid lines ({', '.join(map(str, bad))}); "
                        "only `off` rewrites such a file")
            note = f"dropped invalid line(s) {', '.join(map(str, bad))}"
        if (st.st_nlink != 1 or st.st_uid != os.geteuid()) and mode != "off":
            fail(3, f"{_REL[0]}/{name} is hard-linked or owned by another user; only `off` rewrites it")
        plan.append((name, items, st, note))
    for name, items, st, note in plan:
        if items is None:
            say(f"decisions: {_REL[0]}/{name} {note}")
            continue
        hit = False
        for i, (kind, p) in enumerate(items):
            if kind == "kv" and p[1] in MODE_KEYS:
                items[i] = ("kv", (p[0], p[1], mode))
                hit = True
        if not hit:
            items.append(("kv", (False, "ARTH_DECISIONS_MODE", mode)))
        write_at(d, name, render("decisions", items), ef.schema("decisions")["mode"])
        say(f"decisions: {_REL[0]}/{name} mode={mode}" + (f" ({note})" if note else ""))
    if mode == "off":
        _report_off(root)


def op_check(schema):
    _REL[0] = _state_rel(schema)
    _, root_fd = open_root()
    d = open_claude(root_fd, create=False)
    names = ef.schema(schema)["files"] if d is not None else ()
    for name in names:
        st = lstat_at(d, name)
        if st is None:
            continue
        if not stat.S_ISREG(st.st_mode):
            fail(3, f"{_REL[0]}/{name} is not a regular file")
        try:
            _, bad = parse_existing(schema, read_at(d, name))
        except (OSError, ValueError, UnicodeDecodeError) as e:
            fail(3, f"{_REL[0]}/{name} can't be read safely: {e}")
        if bad:
            fail(3, f"{_REL[0]}/{name}: invalid line(s) {', '.join(map(str, bad))}")
        say(f"{_REL[0]}/{name}: ok")


def main(argv):
    names = ef.NAMES
    if len(argv) >= 3 and (argv[2] == "decisions" or argv[1] == "decisions-mode") and not _DEC["files"]:
        fail(4, "decisions.py is not next to env-write.py, so the decisions env file names are unknown")
    if len(argv) >= 3 and argv[1] == "set" and argv[2] in names:
        op_set(argv[2], argv[3:])
    elif len(argv) >= 3 and argv[1] == "unset" and argv[2] in names:
        op_unset(argv[2], argv[3:])
    elif len(argv) == 3 and argv[1] == "remove" and argv[2] in names:
        op_remove(argv[2])
    elif len(argv) == 3 and argv[1] == "decisions-mode":
        op_decisions_mode(argv[2])
    elif len(argv) == 3 and argv[1] == "check" and argv[2] in names:
        op_check(argv[2])
    else:
        print("usage: env-write.py set <otel|conf|decisions> [--replace] [--stdin] [KEY=VALUE ...]"
              " | unset <name> KEY... | remove <name> | decisions-mode <off|shadow|enforce>"
              " | check <name>", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
