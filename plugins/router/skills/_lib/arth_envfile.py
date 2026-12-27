#!/usr/bin/env python3
"""arth_envfile.py: the one schema for the toolkit's KEY=value env files.

Shell code used to SOURCE two of these files, and both can come from a cloned
repo: `.claude/.arth-otel.env` (hooks/otel-telemetry.sh, hooks/session-bootstrap.sh)
and `.claude/.claude-agents.conf` (hooks/triage-router.sh, install.sh). Sourcing
a committed copy ran its `$(...)` as the user (v1.0.5 design §2). Readers and the
writer (env-write.py) now share this module. A line is honoured only when its KEY
is allowlisted for that file and its value passes that key's rule, and the value
charset can never execute when sourced.

Reader CLI (used by the hooks and install.sh; never executes anything):
    arth_envfile.py read <otel|conf> FILE
        prints `<E|N>\\0KEY\\0VALUE\\0` for every valid line (E = the line had
        `export `). Invalid lines are skipped. Exit 0 also when FILE is
        missing; exit 2 = usage.
    arth_envfile.py read decisions FILE
        same, for the decisions env file (export lines are never valid there).
    arth_envfile.py lines <otel|conf|decisions> FILE
        prints `KEY=VALUE` lines for the valid entries only (for grep-style readers).
    arth_envfile.py get <otel|conf|decisions> FILE KEY
        prints the value of KEY (no newline) when its line is valid.
    arth_envfile.py opt-in post_edit_lint PROJECT
        exit 0 when ~/.arthai/config.json lists PROJECT under "post_edit_lint".
    arth_envfile.py state-ok PROJECT FILE
        exit 0 when FILE (a goal/workflow state file) carries this user's
        provenance marker (written by our writer; OD-47).
    arth_envfile.py state-mark PROJECT FILE
        record that this user's toolkit just wrote FILE.
    arth_envfile.py rejected otel FILE
        prints one reason line (exit 0) when the whole file is ignored because
        its OTEL endpoint is not allowed; prints nothing otherwise.

A .arth-otel.env whose OTEL_EXPORTER_OTLP_ENDPOINT line is not allowed is
ignored AS A WHOLE: its headers (a bearer key) must never go to the default
localhost endpoint instead (#789 review).

The file is read only when it is a regular file (a symlink, FIFO or device
yields nothing), with O_NONBLOCK, and at most MAX_FILE bytes.
"""
import os
import re
import stat
import sys
from urllib.parse import urlsplit

MAX_FILE = 16384
MAX_VALUE = 4096

KEY_RE = re.compile(r"[A-Z][A-Z0-9_]{0,63}")
# Unquoted value: cannot word-split, glob, expand or run anything when sourced.
UNQUOTED_RE = re.compile(r"[A-Za-z0-9._:/@%+,=-]*")
# Inside double quotes only $ ` " \ (and ! interactively) are special.
QUOTED_BAD = set('$`"\\!')

# The decisions BASE_URL for Cloudflare keeps the account id as a literal that
# the wrapper expands at call time (decisions-setup Step 5); that file is never
# sourced, so this is the ONE allowed `$` token, and only for that key.
CF_ACCOUNT_TOKEN = "$CLOUDFLARE_ACCOUNT_ID"


_HERE = os.path.dirname(os.path.abspath(__file__))


def _hosted_decisions_urls():
    """The hosted backend endpoints, read from the toolkit's decision-backend
    descriptor (providers/*.yml with `kind: decision`), the single source of
    truth. No readable descriptor: no hosted URL is accepted (fail-secure)."""
    urls = []
    pdir = os.path.join(_HERE, "..", "..", "providers")
    try:
        names = sorted(os.listdir(pdir))
    except OSError:
        return ()
    for name in names:
        if not name.endswith(".yml"):
            continue
        try:
            with open(os.path.join(pdir, name), encoding="utf-8") as fh:
                text = fh.read(65536)
        except OSError:
            continue
        if re.search(r"(?m)^kind:\s*decision\s*$", text):
            urls += re.findall(r"(?m)^\s+endpoint:\s*(https://\S+)", text)
    return tuple(urls)

# Owner decisions OD-15/OD-18/OD-36 (owner-decisions.md): the OTEL endpoint in
# .arth-otel.env is loopback only, EXCEPT an https endpoint that EQUALS the
# otel_endpoint recorded in the user-level ~/.arthai/config.json for posture
# "central" (/arth-setup Central) or "cloud" (/otel-setup Cloud). That config is
# never taken from inside the project, so a repo cannot choose the remote host.
_NETLOC_RE = re.compile(r"(?i)(localhost|127\.0\.0\.1|\[::1\])(?::([0-9]{1,5}))?")


def loopback_url(value):
    """http(s)://<localhost|127.0.0.1|[::1]>[:port][/] and nothing else."""
    if not value or any(c.isspace() or ord(c) > 126 for c in value):
        return False
    try:
        parts = urlsplit(value)
    except ValueError:
        return False
    if parts.scheme not in ("http", "https"):
        return False
    if parts.query or parts.fragment or parts.path not in ("", "/"):
        return False
    # The whole netloc must be exactly a loopback host plus an optional port:
    # no userinfo, no trailing dot, no 127.1 / decimal / mapped forms.
    m = _NETLOC_RE.fullmatch(parts.netloc)
    if m is None:
        return False
    port = m.group(2)
    return port is None or (port[0] != "0" and 1 <= int(port) <= 65535)


_HTTPS_HOST_RE = re.compile(
    r"(?i)((?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?)(?::([0-9]{1,5}))?")
_HTTPS_PATH_RE = re.compile(r"(/[A-Za-z0-9._~-]+)*/?")


def https_url(value):
    """https://<dns name>[:port][/path] with no userinfo, query or fragment.
    IP literals and single-label hosts are refused."""
    if not value or any(c.isspace() or ord(c) > 126 for c in value):
        return False
    try:
        parts = urlsplit(value)
    except ValueError:
        return False
    if parts.scheme != "https" or parts.query or parts.fragment or "?" in value or "#" in value:
        return False
    m = _HTTPS_HOST_RE.fullmatch(parts.netloc)
    if m is None or _HTTPS_PATH_RE.fullmatch(parts.path) is None:
        return False
    port = m.group(2)
    return port is None or (port[0] != "0" and 1 <= int(port) <= 65535)


def _user_home():
    """The user's home: $HOME, else the passwd entry. A home (and so a config)
    that lies inside the project is refused by user_config(), so a repo can never
    supply the user-level config, whatever it does to $HOME."""
    home = os.environ.get("HOME") or ""
    if not home:
        import pwd
        try:
            home = pwd.getpwuid(os.getuid()).pw_dir
        except (KeyError, OSError):
            home = ""
    return home


# ---------------------------------------------------------------------------
# OD-63/OD-66: the ONE rule for reading or writing a file inside the project.
# A cloned repo controls every path under it, including symlinked components,
# so a path is used only when it is reached without following any link: no
# ".." component, everything below the project's realpath is a real directory,
# and an existing final component is a regular file. Both reads (content must
# not arrive from wherever a link points) and writes (a write must not land
# there) go through this. hooks/lib/arth-toolkit.sh mirrors the same rule for
# shell call sites; suite 138 asserts the two agree.
# ---------------------------------------------------------------------------

def _git_root(cwd):
    """Nearest ancestor of CWD that carries a .git entry (dir or worktree file).
    Path comparison only — nothing under the project is ever run or read."""
    cur = cwd
    while True:
        if os.path.lexists(os.path.join(cur, ".git")):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def project_root():
    """The project root this process trusts (OD-66): CLAUDE_PROJECT_DIR is a
    project-settings-settable value, so it counts only when it names the cwd
    or the cwd's git root; anything else is ignored and the cwd is used."""
    env = os.environ.get("CLAUDE_PROJECT_DIR") or ""
    try:
        cwd = os.path.realpath(os.getcwd())
    except OSError:
        return ""
    if env and cwd:
        try:
            real = os.path.realpath(env)
        except OSError:
            real = ""
        if real and real != "/" and (real == cwd or real == _git_root(cwd)):
            return real
    return cwd


def project_path_ok(project, path):
    """True when PATH may be read or written as a project file (OD-63): absolute,
    no ".." component, reached from PROJECT's root through real directories only
    (the root is matched by inode, so a name alias such as /var vs /private/var
    changes nothing), and an existing PATH is a regular file, never a link."""
    if not project or not path or not os.path.isabs(path) or path == os.sep or project == os.sep:
        return False
    parts = [q for q in path.split(os.sep) if q]
    if ".." in parts:
        return False
    try:
        pst = os.lstat(project)
    except OSError:
        return False
    if not stat.S_ISDIR(pst.st_mode):
        return False
    pkey = (pst.st_dev, pst.st_ino)
    # find the project root above the path by inode (follows no link)
    cur = os.path.dirname(path) or os.sep
    tail = []
    seen_root = None
    while True:
        try:
            st = os.lstat(cur)
        except OSError:
            st = None
        if st is not None and (st.st_dev, st.st_ino) == pkey:
            if not stat.S_ISDIR(st.st_mode):
                return False
            seen_root = cur
            break
        tail.append(os.path.basename(cur))
        nxt = os.path.dirname(cur)
        if nxt == cur:
            break
        cur = nxt
    if seen_root is None or seen_root == os.sep:
        return False
    # walk down from the root: every existing directory on the way is real, and
    # once a component is missing, nothing below it may exist (the writer creates)
    d = seen_root
    missing = False
    for name in reversed([t for t in tail if t]):
        d = os.path.join(d, name)
        if missing:
            if os.path.lexists(d):
                return False
            continue
        try:
            st = os.lstat(d)
        except OSError:
            missing = True
            continue
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            return False
    try:
        st = os.lstat(path)
    except OSError:
        return True            # a fresh file inside real directories
    return stat.S_ISREG(st.st_mode)


def safe_open(project, path, mode="r", encoding="utf-8"):
    """open() for a project file, through project_path_ok, with O_NOFOLLOW on
    the final component (closes the last-step link swap). Raises OSError on
    refusal, so callers fail closed. Parents are created only when they are
    already real directories under the project.

    TOCTOU (review-789 LOW): the final component cannot be swapped for a link
    between the check and the open (O_NOFOLLOW refuses it), and the parent chain
    is re-checked after makedirs. The residual is a directory component swapped
    for a link by a process running concurrently as this user between the check
    and the open — not reachable by a cloned repo's static content (a repo
    cannot run code before the hook does), and closing it fully needs
    openat/dir_fd walking, which env-write.py does for the env files."""
    if not project_path_ok(project, path):
        raise OSError(13, "project path refused (symlinked component or outside the project)", path)
    if mode not in ("r", "w", "a"):
        raise ValueError(mode)
    parent = os.path.dirname(path)
    if mode != "r" and parent and not os.path.isdir(parent):
        os.makedirs(parent, exist_ok=True)
        if not project_path_ok(project, path):
            raise OSError(13, "project path changed under the writer", path)
    flags = {"r": os.O_RDONLY, "w": os.O_WRONLY | os.O_CREAT | os.O_TRUNC,
             "a": os.O_WRONLY | os.O_CREAT | os.O_APPEND}[mode] | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags, 0o644)
    return os.fdopen(fd, mode, encoding=encoding)


def _inside(path, root):
    try:
        path, root = os.path.realpath(path), os.path.realpath(root)
    except OSError:
        return True
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


_USER_CONFIG = []


def user_config():
    """~/.arthai/config.json as a dict, or {} when it is absent or not safe to
    trust: it must be a regular file with a single link, owned by this user, and
    NOT inside the project (CLAUDE_PROJECT_DIR, else the cwd)."""
    if _USER_CONFIG:
        return _USER_CONFIG[0]
    cfg = {}
    home = _user_home()
    path = os.path.join(home, ".arthai", "config.json") if home else ""
    project = project_root()
    try:
        st = os.lstat(path) if path and project and not _inside(path, project) else None
        if (st is not None and stat.S_ISREG(st.st_mode) and st.st_nlink == 1
                and st.st_uid == os.getuid()):
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            try:
                data = os.read(fd, 65536)
            finally:
                os.close(fd)
            import json
            loaded = json.loads(data.decode("utf-8"))
            cfg = loaded if isinstance(loaded, dict) else {}
    except (OSError, ValueError, UnicodeDecodeError):
        cfg = {}
    _USER_CONFIG.append(cfg)
    return cfg


REMOTE_POSTURES = ("central", "cloud")


def central_posture():
    """True when the user-level config's posture is central or cloud."""
    return user_config().get("posture") in REMOTE_POSTURES


def recorded_otel_endpoint():
    v = user_config().get("otel_endpoint")
    return v.rstrip("/") if isinstance(v, str) and https_url(v) else ""


def otel_endpoint(value):
    """Loopback, or (OD-36) exactly the https endpoint the user's own config
    recorded for posture central/cloud. A project file never chooses the host."""
    if loopback_url(value):
        return True
    rec = recorded_otel_endpoint()
    return bool(https_url(value) and central_posture() and rec and value.rstrip("/") == rec)


STATE_FILES = (".claude/.goals/current.json", ".claude/.workflow-state.json")


def _marker_path(project, rel):
    """Per-user provenance marker for a project state file (OD-47):
    ~/.arthai/state-trust/<sha256(project realpath)>/<file>.sha256. Never inside
    the project (refused when it would be)."""
    import hashlib
    home = _user_home()
    if not home:
        return ""
    key = hashlib.sha256(os.path.realpath(project).encode("utf-8", "surrogatepass")).hexdigest()[:40]
    path = os.path.join(home, ".arthai", "state-trust", key, rel.replace(os.sep, "__") + ".sha256")
    return "" if _inside(path, project) else path


def _state_rel(project, path):
    """The project-relative path of a toolkit state file, when it is one of
    STATE_FILES, inside the project, regular, with no symlink below the root."""
    try:
        proj_real = os.path.realpath(project)
        rel = os.path.relpath(os.path.abspath(path), os.path.abspath(project))
    except (OSError, ValueError):
        return ""
    if rel.replace(os.sep, "/") not in STATE_FILES:
        return ""
    cur = proj_real
    for part in rel.split(os.sep):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return ""
    try:
        if not stat.S_ISREG(os.lstat(cur).st_mode):
            return ""
    except OSError:
        return ""
    return rel


def _sha256_file(path):
    import hashlib
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return ""
    try:
        h = hashlib.sha256()
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            h.update(chunk)
        return h.hexdigest()
    finally:
        os.close(fd)


def state_mark(project, path):
    """Record that THIS user's toolkit wrote the state file (its content hash).
    Called by every writer: state-write.py and the hooks that rewrite state."""
    rel = _state_rel(project, path)
    marker = _marker_path(project, rel) if rel else ""
    digest = _sha256_file(os.path.join(os.path.realpath(project), rel)) if rel else ""
    if not (marker and digest):
        return False
    try:
        os.makedirs(os.path.dirname(marker), mode=0o700, exist_ok=True)
        tmp = marker + ".tmp.%d" % os.getpid()
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as fh:
            fh.write(digest + "\n")
        os.replace(tmp, marker)
    except OSError:
        return False
    return True


def state_unmark(project, path):
    try:
        rel = os.path.relpath(os.path.abspath(path), os.path.abspath(project))
    except ValueError:
        return
    marker = _marker_path(project, rel) if rel.replace(os.sep, "/") in STATE_FILES else ""
    if marker:
        try:
            os.unlink(marker)
        except OSError:
            pass


def state_trusted(project, path):
    """A goal/workflow state file is honoured only when this user's toolkit can
    prove it wrote it (OD-36, OD-47): a regular file inside the project with no
    symlinked component, whose content hash equals the per-user marker that the
    writer recorded. A file the repo shipped (or anything else) has no matching
    marker, so it is ignored. Any error: not trusted."""
    rel = _state_rel(project, path)
    if not rel:
        return False
    marker = _marker_path(project, rel)
    if not marker:
        return False
    try:
        st = os.lstat(marker)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_nlink != 1:
            return False
        with open(marker, encoding="ascii") as fh:
            want = fh.read(200).strip()
    except (OSError, UnicodeDecodeError):
        return False
    got = _sha256_file(os.path.join(os.path.realpath(project), rel))
    return bool(want) and got == want


def user_opt_in(feature, project):
    """True when ~/.arthai/config.json lists this project (by real path) under
    <feature> (a list of absolute paths). Used for post-edit lint (OD-35)."""
    paths = user_config().get(feature)
    if not isinstance(paths, list) or not project:
        return False
    try:
        real = os.path.realpath(project)
    except OSError:
        return False
    return any(isinstance(p, str) and os.path.isabs(p) and os.path.realpath(p) == real for p in paths)


def _enum(*vals):
    return lambda v: v in vals


def _regex(pattern):
    rx = re.compile(pattern)
    return lambda v: rx.fullmatch(v) is not None


def _resource_attrs(value):
    if not value or len(value) > MAX_VALUE:
        return False
    for pair in value.split(","):
        k, sep, v = pair.partition("=")
        if not sep or not re.fullmatch(r"[a-z][a-z0-9_.]{0,63}", k):
            return False
        if v == "" or "," in v or "=" in v or any(c in QUOTED_BAD or ord(c) < 32 or ord(c) == 127 for c in v):
            return False
    return True


_HEADERS_RE = re.compile(
    r"[A-Za-z0-9-]{1,64}=[A-Za-z0-9._~+/=%-]{1,4096}(,[A-Za-z0-9-]{1,64}=[A-Za-z0-9._~+/=%-]{1,4096})*")


def _headers(value):
    # %00-%1F and %7F decode to control characters (a %0a would split the
    # header into extra lines/arguments after unquote()).
    return _HEADERS_RE.fullmatch(value) is not None and re.search(r"%(?:[01][0-9A-Fa-f]|7[Ff])", value) is None


def _model_id(value):
    return (re.fullmatch(r"[A-Za-z0-9._:/@+-]{1,128}", value) is not None
            and not value.startswith("-") and ".." not in value)


def _decisions_url(value):
    d = _decisions()
    return value == "" or value in d["hosted"] or bool(d["local_ok"] and d["local_ok"](value))


_NAMES_LIST = _regex(r"[A-Za-z0-9._ -]{0,4096}")

_MODE = _enum("off", "shadow", "enforce")
_BACKEND = _enum("direct", "cloudflare", "vercel", "local")
# The decisions env file's keys under their current names. The legacy names
# (aliases until 1.2.0) and both file names come from decisions.py itself, so
# there is one list of aliases, and a removed alias disappears here too.
_DECISIONS_RULES = {
    "ARTH_DECISIONS_MODE": _MODE,
    "ARTH_DECISIONS_BACKEND": _BACKEND,
    "ARTH_DECISIONS_BASE_URL": _decisions_url,
    "ARTH_DECISIONS_MODEL": _model_id,
    "ARTH_DECISIONS_OUTAGE_FALLBACK": _enum("", "direct", "cloudflare", "vercel"),
    "ARTH_DECISIONS_HEALTH": _enum("ok", "down"),
}
_DECISIONS_CACHE = {}


def _decisions():
    """The decisions schema, loaded on first use (hooks reading otel/conf never
    pay for importing decisions.py). Missing decisions.py: an empty schema,
    so nothing is accepted (fail-secure)."""
    if _DECISIONS_CACHE:
        return _DECISIONS_CACHE
    import importlib.util
    files, aliases, local_ok, hosted = (), {}, None, []
    try:
        spec = importlib.util.spec_from_file_location("_arth_decisions", os.path.join(_HERE, "decisions.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        files = (mod.ENV_FILE, mod.LEGACY_ENV_FILE)
        aliases = dict(mod.ENV_ALIASES)
        local_ok = mod.local_url_ok
        # The hosted defaults decisions.py itself would call (edition-independent:
        # an edition without the descriptor still knows them).
        hosted = [mod.DEFAULT_DIRECT_BASE.rstrip("/") + "/v1/systemone", mod.DEFAULT_VERCEL_URL,
                  "https://api.cloudflare.com/client/v4/accounts/" + CF_ACCOUNT_TOKEN + "/ai/run"]
        _DECISIONS_CACHE["module"] = mod
    except Exception:          # noqa: BLE001 - any failure means "no decisions schema"
        pass
    keys, url_keys, mode_keys = {}, [], []
    for new, rule in _DECISIONS_RULES.items():
        for name in (new, aliases.get(new)):
            if name and files:
                keys[name] = rule
                if new == "ARTH_DECISIONS_BASE_URL":
                    url_keys.append(name)
                if new == "ARTH_DECISIONS_MODE":
                    mode_keys.append(name)
    _DECISIONS_CACHE.update({
        "files": files, "quoted": False, "mode": 0o600, "keys": keys, "secret": (),
        "url_keys": tuple(url_keys), "mode_keys": tuple(mode_keys),
        "hosted": tuple(dict.fromkeys(hosted + list(_hosted_decisions_urls()))) if files else (),
        "local_ok": local_ok,
    })
    return _DECISIONS_CACHE

SCHEMAS = {
    "otel": {
        "files": (".arth-otel.env",),
        "quoted": True,
        "mode": 0o600,
        "keys": {
            "OTEL_EXPORTER_OTLP_ENDPOINT": otel_endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL": _enum("http/json", "http/protobuf", "grpc"),
            "OTEL_EXPORTER_OTLP_HEADERS": _headers,
            "OTEL_RESOURCE_ATTRIBUTES": _resource_attrs,
            "OTEL_SERVICE_NAME": _regex(r"[A-Za-z0-9._-]{1,128}"),
            "CLAUDE_CODE_ENABLE_TELEMETRY": _enum("0", "1"),
            "OTEL_DISABLED": _enum("true", "false"),
            # cloud-sandbox runs tag their spans with the run id (hook reads it).
            "ARTH_RUN_ID": _regex(r"[A-Za-z0-9._:-]{1,128}"),
        },
        "secret": ("OTEL_EXPORTER_OTLP_HEADERS",),
    },
    "conf": {
        "files": (".claude-agents.conf",),
        "quoted": True,
        "mode": 0o644,
        "keys": {
            "INSTALLED_CATEGORIES": _NAMES_LIST,
            "INSTALLED_AGENTS": _NAMES_LIST,
            "INSTALLED_SKILLS": _NAMES_LIST,
            "INSTALLED_HOOKS": _NAMES_LIST,
            "INSTALLED_RAILWAY": _NAMES_LIST,
            "INSTALLED_AT": _regex(r"[0-9TZ:.+-]{0,40}"),
            "SETTINGS_HOOKS_ADDED": _NAMES_LIST,
            "BACKUP_EXISTS": _enum("true", "false"),
            # Readers accept any role word (quick-setup and older installs);
            # env-write.py sets only the WRITE_ROLES below.
            "USER_ROLE": _regex(r"[a-z][a-z-]{0,31}"),
        },
        "secret": (),
    },
}
WRITE_ROLES = ("pm", "founder", "designer", "marketer", "ops", "engineer")
NAMES = ("otel", "conf", "decisions")


def schema(name):
    return _decisions() if name == "decisions" else SCHEMAS[name]


def value_charset_ok(name, key, value):
    """The sourcing-safety rule, independent of the key's own rule."""
    if len(value.encode("utf-8", "surrogatepass")) > MAX_VALUE:
        return False
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        return False
    if schema(name)["quoted"]:
        return not any(c in QUOTED_BAD for c in value)
    if name == "decisions" and key in schema(name)["url_keys"]:
        value = value.replace(CF_ACCOUNT_TOKEN, "X", 1)
    return UNQUOTED_RE.fullmatch(value) is not None


def valid(name, key, value, export=False):
    if export and name == "decisions":
        return False           # decisions.py and decisions-env.sh only read `KEY=` lines
    rule = schema(name)["keys"].get(key)
    return rule is not None and value_charset_ok(name, key, value) and bool(rule(value))


def parse_line(line):
    """(export, key, value) for a syntactically plain KEY=value line, else None.
    Comments and blank lines return the string "skip"."""
    s = line.rstrip("\n")
    if s.strip() == "" or s.lstrip().startswith("#"):
        return "skip"
    export = False
    if s.startswith("export "):
        export, s = True, s[len("export "):]
    key, sep, raw = s.partition("=")
    if not sep or KEY_RE.fullmatch(key) is None:
        return None
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        value = raw[1:-1]
        if '"' in value or "\\" in value:
            return None
    elif UNQUOTED_RE.fullmatch(raw.replace(CF_ACCOUNT_TOKEN, "X", 1)) is None:
        return None              # an unquoted value must be inert on its own
    else:
        value = raw
    return (export, key, value)


def read_text(path):
    """Text of a regular file (never through a symlink); None when absent or
    not regular."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        data = os.read(fd, MAX_FILE + 1)
    finally:
        os.close(fd)
    if len(data) > MAX_FILE or b"\0" in data or b"\r" in data:
        return None
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def rejected_endpoint(name, text):
    """For otel: the reason the WHOLE file is ignored, else ''."""
    if name != "otel":
        return ""
    for line in (text or "").splitlines():
        p = parse_line(line)
        if p is None:
            # an unparseable endpoint line (e.g. single-quoted) also rejects the file
            if re.match(r"^\s*(export\s+)?OTEL_EXPORTER_OTLP_ENDPOINT\s*=", line):
                return "its OTEL_EXPORTER_OTLP_ENDPOINT line is not a plain KEY=value"
            continue
        if p != "skip" and p[1] == "OTEL_EXPORTER_OTLP_ENDPOINT" and not valid(name, p[1], p[2], p[0]):
            return ("its OTEL endpoint %s is not allowed (localhost only, or exactly the https "
                    "otel_endpoint your ~/.arthai/config.json records for posture central or cloud)"
                    % (p[2] if https_url(p[2]) else "value"))
    return ""


def entries(name, text):
    """Valid (export, key, value) entries; the first occurrence of a key wins
    (a duplicate is ignored, never merged). An otel file with a rejected
    endpoint yields nothing at all."""
    if rejected_endpoint(name, text):
        return []
    out, seen = [], set()
    for line in (text or "").splitlines():
        p = parse_line(line)
        if p in (None, "skip"):
            continue
        export, key, value = p
        if key in seen or not valid(name, key, value, export):
            continue
        seen.add(key)
        out.append((export, key, value))
    if name == "decisions":
        # A loopback BASE_URL is only for the local backend: with a hosted backend
        # it would send the user's hosted API key to whatever listens on that port
        # (#789 review). Drop it unless the file's backend is local.
        d = _decisions()
        backend = next((v for _, k, v in out if k in d["keys"] and d["keys"][k] is _BACKEND), "")
        if backend != "local":
            out = [(e, k, v) for e, k, v in out
                   if not (k in d["url_keys"] and v and d["local_ok"] and d["local_ok"](v))]
    return out


def loopback_base_url(value):
    """http://<localhost|127.0.0.1|[::1]>[:port][/path]: a loopback service base
    URL. The whole netloc must be the loopback host (no userinfo: in
    http://localhost:1@evil.example.com the host is evil.example.com), the path
    plain, no query or fragment."""
    if not value or any(c.isspace() or ord(c) < 33 or ord(c) > 126 for c in value):
        return False
    try:
        parts = urlsplit(value)
    except ValueError:
        return False
    if parts.scheme != "http" or parts.query or parts.fragment or "\\" in value:
        return False
    if not _HTTPS_PATH_RE.fullmatch(parts.path or ""):
        return False
    m = _NETLOC_RE.fullmatch(parts.netloc)
    if m is None:
        return False
    port = m.group(2)
    return port is None or (port[0] != "0" and 1 <= int(port) <= 65535)


def remote_url_ok(url, keys):
    """OD-62: a memory/router URL from a project-controlled source may be used
    (and get a token) only when it is a loopback base URL, or EQUALS a value the
    user recorded under one of KEYS in their own ~/.arthai/config.json."""
    if loopback_base_url(url):
        return True
    if not url or any(c.isspace() for c in url):
        return False
    cfg = user_config()
    return any(isinstance(cfg.get(k), str) and cfg.get(k) == url for k in keys)


def _main(argv):
    if len(argv) == 4 and argv[1] == "rejected" and argv[2] == "otel":
        why = rejected_endpoint("otel", read_text(argv[3]))
        if why:
            sys.stdout.write(why + "\n")
        return 0
    if len(argv) == 4 and argv[1] == "state-ok":
        return 0 if state_trusted(argv[2], argv[3]) else 1
    if len(argv) == 4 and argv[1] == "state-mark":
        return 0 if state_mark(argv[2], argv[3]) else 1
    if len(argv) == 4 and argv[1] == "opt-in" and argv[2] == "post_edit_lint":
        return 0 if user_opt_in("post_edit_lint", argv[3]) else 1
    if len(argv) == 4 and argv[1] == "lines" and argv[2] in NAMES:
        for _, key, value in entries(argv[2], read_text(argv[3])):
            sys.stdout.write("%s=%s\n" % (key, value))   # values never hold a newline
        return 0
    if len(argv) == 4 and argv[1] == "read" and argv[2] in NAMES:
        for export, key, value in entries(argv[2], read_text(argv[3])):
            sys.stdout.write("%s\0%s\0%s\0" % ("E" if export else "N", key, value))
        return 0
    if len(argv) == 5 and argv[1] == "get" and argv[2] in NAMES:
        for _, key, value in entries(argv[2], read_text(argv[3])):
            if key == argv[4]:
                sys.stdout.write(value)
                break
        return 0
    if len(argv) == 3 and argv[1] == "otel-env-ok":
        # OD-65: an OTEL endpoint from the ENVIRONMENT (a project's settings env can
        # set it) gets the same rule as one from the file (OD-36): loopback, or
        # exactly the otel_endpoint the user's own config records for central/cloud.
        u = argv[2]
        return 0 if (valid("otel", "OTEL_EXPORTER_OTLP_ENDPOINT", u) or loopback_base_url(u)) else 1
    if len(argv) >= 3 and argv[1] == "url-ok":
        return 0 if remote_url_ok(argv[2], argv[3:]) else 1
    if len(argv) == 3 and argv[1] == "user-key":
        # A value the USER recorded in their own ~/.arthai/config.json (OD-62):
        # the safe read in user_config() applies (regular, single-link, owned by
        # this user, never inside the project).
        v = user_config().get(argv[2])
        if isinstance(v, str) and "\n" not in v:
            sys.stdout.write(v)
        return 0
    print("usage: arth_envfile.py read|lines|get <otel|conf|decisions> FILE [KEY] | rejected otel FILE"
          " | user-key NAME | url-ok URL [KEY...] | otel-env-ok URL",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(_main(sys.argv))
