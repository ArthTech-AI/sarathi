---
name: qa-incident
description: "Manually create a QA incident from a known issue. Usage: /qa-incident <description>"
user-invocable: true
arguments: "<description>"
priority: 55
trigger: "qa incident|log incident|create incident|record incident|known issue"
---

# Create QA Incident

Manually log a production incident or known issue to the QA knowledge base, so the next `/qa` run generates a regression test for it.

## Writing state under `.claude/` (required for unattended runs)

`claude -p` denies every direct write under `.claude/`: the Write/Edit tools AND
Bash commands that write there (`>`, `>>`, `mkdir`, `rm`, `mv`, `cp`, `sed -i`) are
refused as sensitive-file edits (#778). Every write, append, delete and rename of a
project `.claude/` path in this skill goes through the toolkit helper (skill (incident files and `bug-patterns.md`)); it works
interactively too. Never use the Write/Edit tools for these paths.

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
LIB="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/state-write.py"
python3 -I "$LIB" file "$ROOT/.claude/<path>" <<'__ARTH_STATE_EOF__'
<file content>
__ARTH_STATE_EOF__
printf '%s\n' "$LINE" | python3 -I "$LIB" append "$ROOT/.claude/<path>"   # append
python3 -I "$LIB" remove "$ROOT/.claude/<path>"                            # rm -f
```

- Content goes in a QUOTED heredoc with the UNIQUE delimiter `__ARTH_STATE_EOF__`
  (a content line equal to the delimiter would end the heredoc and run the rest as
  shell — never let content contain it). To edit a file, read it, transform it in a
  pipe and write it back through `file`.
- `cd "$ROOT"` first: the Bash cwd persists between tool calls. Reading needs no helper.
- Only exact allowlisted names are writable; anything else is refused (exit 3) —
  report it, do not work around it.

## Process

1. **Parse the description** from the argument.

2. **Ask clarifying questions** (use AskUserQuestion):
   - Severity: high / medium / low
   - Affected files (if known)
   - Root cause (if known)

3. **Create incident file** at `.claude/qa-knowledge/incidents/{date}-{slug}.md` (`python3 -I "$LIB" file …` with a `<<'__ARTH_STATE_EOF__'` heredoc):

```markdown
---
date: {today YYYY-MM-DD}
severity: {from user}
status: uncovered
affected_files:
  - {from user, or "unknown"}
---
# {Title from description}

## Root Cause
{From user, or "To be investigated"}

## How QA Missed It
{Infer from context, or "Unknown -- needs investigation"}

## Regression Test Recommendation
{Suggest based on description and affected files}
```

4. **Confirm to user**: "Incident logged. Next `/qa` run will generate a regression test targeting this issue."

## Auto-Logging from Escalation (Circuit Breaker Resolution)

When an agent resolves a stuck situation (circuit breaker was tripped, then the issue was fixed),
the resolution should be logged automatically. This enables future agents to find the fix
without repeating the same debugging journey.

**Trigger:** Any workflow that resolves an error after the escalation guard tripped (3+ consecutive failures).

**Auto-log format** — create `.claude/qa-knowledge/incidents/{date}-escalation-{slug}.md` (via the state helper):

```markdown
---
date: {today YYYY-MM-DD}
severity: medium
status: covered
type: escalation-resolution
error_signature: {from .claude/.escalation-state.json}
affected_files:
  - {files that were modified to fix the issue}
---
# Escalation: {brief description of what was stuck}

## Error
{exact error message that triggered the circuit breaker}

## What Was Tried (failed)
1. {attempt 1 from escalation state} → {result}
2. {attempt 2} → {result}
3. {attempt 3} → {result}

## Root Cause
{what was actually wrong}

## Fix Applied
{what change resolved the issue}

## How to Prevent
{if applicable — what convention or check would catch this earlier}

## Search Keywords
{error message fragments, file names, command patterns — for future KB searches}
```

**Also update** `.claude/qa-knowledge/bug-patterns.md` (`python3 -I "$LIB" append …`) if this represents a new pattern:
```
## {Pattern name}
- **Signature:** {error message or command pattern}
- **Root cause:** {common reason}
- **Fix:** {standard resolution}
- **First seen:** {date}
```

This closes the learning loop: stuck → escalate → fix → log → future agents find it instantly.

## If No Description Provided

Ask: "Describe the issue you want to log (e.g., 'admin page crashes when user has no sessions')"

## If Knowledge Base Doesn't Exist

Create the directory structure first:
```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
LIB="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/state-write.py"
python3 -I "$LIB" ensure-dir "$ROOT/.claude/qa-knowledge/incidents"
```

## Cost

Negligible — inline tools only (file I/O, markdown templating, AskUserQuestion). No agent spawns.
