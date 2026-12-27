#!/usr/bin/env python3
"""state-write.py — write toolkit state under a project from a Bash step.

`claude -p` denies the Write/Edit tools for any `.claude/` path (Claude Code
treats it as a sensitive file, safetyCheck), so unattended /calibrate runs
cannot use those tools for their state (#778). Skills write their state through
this script instead: a Bash call is not subject to the sensitive-file rule.
Interactive runs may still use Write/Edit.

Usage:
    state-write.py file PATH        content on stdin; atomic write
    state-write.py append PATH      stdin appended (file created if missing)
    state-write.py remove PATH      delete PATH (missing = no-op, like rm -f)
    state-write.py rename SRC DST   atomic rename; both must be state paths
    state-write.py ensure-dir DIR   create DIR (inside an allowed state path)

`claude -p` also denies Bash commands that write `.claude/` directly — `>`,
`>>`, `mkdir`, `rm`, `mv`, `cp`, `sed -i` (live probe, Claude Code 2.1.346) —
hence append/remove/rename here.

The project root is $CLAUDE_PROJECT_DIR, else $PWD, else the physical cwd. A
root reached through a symlink (e.g. macOS /tmp) is accepted: the path is
rebased onto the resolved root.

Least privilege (#783 review): only toolkit STATE paths are writable —
  .claude/project-profile.md  .claude/verification-pending
  .claude/.fix-scope-lock.json  .claude/.fix-baseline-summary.txt
  .claude/.fix-behavior-contract.md
  .claude/.routine-draft.json  .claude/.routine-prompt.tmp  .claude/.wizard-state.json
  .claude/.toolkit-last-seen-sha  .claude/.precheck-passed
  .claude/.workflow-state.json  .claude/qa-config.json

  .claude/knowledge/  .claude/agents/  .claude/skills/  .claude/monitors/
  .claude/specs/  .claude/plans/  .claude/qa-knowledge/  .claude/okf/
  .claude/session-state/  .claude/wikis/  .claude/shared/
  .claude/.goals/  .claude/findings/
Claude Code's own config (.claude/settings*.json, .claude/hooks/), .git/,
CLAUDE.md, .mcp.json, .claude/skills/_lib/ (toolkit code) and every other path are
refused: those stay interactive. So are the toolkit env files (.claude/.arth-*.env,
.claude/.claude-agents.conf; their only writer is env-write.py, which validates every
key and value) and .claude/extensions/ (compliance waivers need a person): #785
security review. A project root equal to $HOME is
refused (it would make ~/.claude the target).

Refused (exit 3): a path outside the project, not in the allowlist, a symlink
anywhere below the root (checked on the UNRESOLVED path — realpath would hide
it), or an existing target that is not a regular file. Exit 2 = usage, 4 = I/O.
An existing file's mode is preserved; a new file gets 0666 & ~umask (the Write
tool's 0644 under the usual umask).
"""
import os
import pwd
import stat
import sys
import tempfile

ALLOWED_FILES = (
    ".claude/project-profile.md",
    # Workflow breadcrumbs and /fix state (owner decision 2026-12-12: exact
    # names only). `claude -p` denies even `echo >`/`rm`/`mv` on these.
    ".claude/verification-pending",
    ".claude/.fix-scope-lock.json",
    ".claude/.fix-baseline-summary.txt",
    ".claude/.fix-behavior-contract.md",
    # Per-skill state and toolkit env files (exact names; #778 sweep).
    ".claude/.routine-draft.json",       # /schedule-routine
    ".claude/.routine-prompt.tmp",       # /schedule-routine
    ".claude/.wizard-state.json",        # /wizard
    ".claude/.toolkit-last-seen-sha",    # /onboard
    ".claude/.precheck-passed",          # /precheck
    ".claude/.workflow-state.json",      # /autopilot (read by hooks/autopilot-auto-continue.sh)
    ".claude/qa-config.json",            # /qa
)
ALLOWED_DIRS = (
    ".claude/monitors/",
    ".claude/knowledge/",
    ".claude/agents/",
    ".claude/skills/",
    ".claude/specs/",
    ".claude/plans/",
    ".claude/qa-knowledge/",
    ".claude/okf/",
    ".claude/session-state/",   # /continue
    ".claude/wikis/",           # /wiki-knowledge-base
    ".claude/shared/",          # /share
    ".claude/.goals/",          # /goal
    ".claude/findings/",        # /security-review, /adversarial-pr-review, /red-team-security-review
)


def fail(code, msg):
    print(("REFUSED: " if code == 3 else "ERROR: ") + msg, file=sys.stderr)
    sys.exit(code)


def raw_root():
    return os.path.abspath(
        os.environ.get("CLAUDE_PROJECT_DIR")
        or os.environ.get("PWD")
        or os.getcwd()
    )


def project_root():
    root = os.path.realpath(raw_root())
    # #785 security review: CLAUDE_PROJECT_DIR=$HOME would make "the project's
    # .claude/" the user's GLOBAL ~/.claude (agents, skills, ...). Never a project.
    # Compare by file identity, not by string: macOS keeps the typed case in
    # realpath(), and $HOME can be spoofed, so check $HOME AND the passwd home.
    homes = {os.environ.get("HOME") or "", os.path.expanduser("~")}
    try:
        homes.add(pwd.getpwuid(os.getuid()).pw_dir)
    except (KeyError, OSError):
        pass
    for h in homes:
        try:
            if h and os.path.samefile(root, h):
                fail(3, f"project root is the home directory, refused: {root}")
        except OSError:
            continue
    return root


def _rel_under(path, root):
    """Relative path if `path` is under `root`, else None."""
    if path == root:
        return "."
    if path.startswith(root + os.sep):
        return os.path.relpath(path, root)
    return None


def _allowed(rel, allow_dir):
    # Casefold for every decision: APFS/NTFS are case-insensitive, so
    # `.claude/skills/_LIB/x` IS `_lib/x` on disk. All allowlist entries are
    # lowercase ASCII.
    rel = rel.replace(os.sep, "/").casefold()
    # The toolkit's own code (this helper, its libraries) is never state, even in
    # a copy-mode install where it sits inside the allowed .claude/skills/.
    if rel == ".claude/skills/_lib" or rel.startswith(".claude/skills/_lib/"):
        return False
    if allow_dir:
        return rel == ".claude" or any(d.startswith(rel + "/") or rel.startswith(d)
                                       for d in ALLOWED_DIRS)
    return rel in ALLOWED_FILES or any(rel.startswith(d) for d in ALLOWED_DIRS)


def checked(path, allow_dir=False):
    root = project_root()
    ap = os.path.abspath(path)
    # Prefer the textual relationship to the root as the user spelled it (that
    # is where a symlinked root like /tmp -> /private/tmp shows up); fall back
    # to the resolved path for callers that pass an already-resolved path.
    rel = _rel_under(ap, raw_root())
    if rel is None:
        rel = _rel_under(os.path.realpath(ap), root)
        if rel is None:
            fail(3, f"path outside the project root {root}: {ap}")
    # Walk the unresolved components BELOW the root: realpath() would follow a
    # symlink first, so islink() on the resolved path could never see it.
    cur = root
    for part in ([] if rel == "." else rel.split(os.sep)):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            fail(3, f"symlink in path refused: {cur}")
    p = os.path.join(root, rel) if rel != "." else root
    if not _allowed(rel, allow_dir):
        fail(3, f"not a toolkit state path (see the allowlist): {rel}")
    if os.path.exists(p) and not os.path.isfile(p) and not (allow_dir and os.path.isdir(p)):
        fail(3, f"not a regular file: {p}")
    return p


def write_file(path, prefix=b""):
    p = checked(path)
    data = prefix + sys.stdin.buffer.read()
    d = os.path.dirname(p) or "."
    try:
        os.makedirs(d, exist_ok=True)
    except OSError as e:
        fail(4, f"can't create {d}: {e}")
    p = checked(path)  # re-check: makedirs may have crossed a symlink
    if os.path.exists(p):
        mode = stat.S_IMODE(os.stat(p).st_mode)
    else:
        mask = os.umask(0)
        os.umask(mask)
        mode = 0o666 & ~mask
    try:
        fd, tmp = tempfile.mkstemp(prefix=".state-write-", dir=d)
    except OSError as e:
        fail(4, f"can't create a temp file in {d}: {e}")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, mode)
        os.replace(tmp, p)
    except OSError as e:
        fail(4, f"can't write {p}: {e}")
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def append_file(path):
    """Append stdin to PATH (created if missing) with O_APPEND, like `>>`:
    concurrent appenders (parallel agents) never drop each other's lines
    (#785 review: read + replace lost 4 of 40). O_NOFOLLOW refuses a symlink
    swapped in after checked()."""
    p = checked(path)
    data = sys.stdin.buffer.read()
    d = os.path.dirname(p) or "."
    try:
        os.makedirs(d, exist_ok=True)
    except OSError as e:
        fail(4, f"can't create {d}: {e}")
    p = checked(path)  # re-check: makedirs may have crossed a symlink
    try:
        fd = os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
                     | os.O_NONBLOCK, 0o666)
    except OSError as e:
        fail(3 if os.path.islink(p) else 4, f"can't open {p} for append: {e}")
    st = os.fstat(fd)
    # A hardlink shares its inode with a file outside the project, and a FIFO or
    # device swapped in after checked() is not state: refuse both.
    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        os.close(fd)
        fail(3, f"not a single-link regular file: {p}")
    try:
        view = memoryview(data)
        while view:
            n = os.write(fd, view)
            view = view[n:]
    except OSError as e:
        fail(4, f"can't append to {p}: {e}")
    finally:
        os.close(fd)


def remove_file(path):
    """Remove PATH. A missing file is not an error (callers use rm -f)."""
    p = checked(path)
    if not os.path.exists(p):
        return
    try:
        os.unlink(p)
    except OSError as e:
        fail(4, f"can't remove {p}: {e}")


def rename_file(src, dst):
    """Atomically rename SRC to DST; both must be toolkit state paths."""
    s = checked(src)
    d = checked(dst)
    if not os.path.isfile(s):
        fail(4, f"no such file: {s}")
    try:
        os.makedirs(os.path.dirname(d) or ".", exist_ok=True)
    except OSError as e:
        fail(4, f"can't create {os.path.dirname(d)}: {e}")
    d = checked(dst)  # re-check: makedirs may have crossed a symlink
    try:
        os.replace(s, d)
    except OSError as e:
        fail(4, f"can't rename {s} -> {d}: {e}")


def ensure_dir(path):
    p = checked(path, allow_dir=True)
    try:
        os.makedirs(p, exist_ok=True)
    except OSError as e:
        fail(4, f"can't create {p}: {e}")
    checked(path, allow_dir=True)


def _provenance(op, path):
    """Goal/workflow state is trusted by the hooks only when this user's toolkit
    wrote it (OD-47): record (or drop) the per-user marker after every write."""
    try:
        import importlib.util
        spec = importlib.util.spec_from_file_location(
            "_arth_envfile", os.path.join(os.path.dirname(os.path.abspath(__file__)), "arth_envfile.py"))
        ef = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ef)
    except Exception:          # noqa: BLE001 - no marker means "not trusted" (fail-secure)
        return
    root = project_root()
    if op == "remove":
        ef.state_unmark(root, path)
    else:
        ef.state_mark(root, path)


def main(argv):
    one = {"file": write_file, "append": append_file, "remove": remove_file,
           "ensure-dir": ensure_dir}
    if len(argv) == 3 and argv[1] in one:
        one[argv[1]](argv[2])
        if argv[1] != "ensure-dir":
            _provenance(argv[1], argv[2])
        return 0
    if len(argv) == 4 and argv[1] == "rename":
        rename_file(argv[2], argv[3])
        _provenance("remove", argv[2])
        _provenance("file", argv[3])
        return 0
    print("usage: state-write.py file|append|remove PATH | rename SRC DST"
          " | ensure-dir DIR", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
