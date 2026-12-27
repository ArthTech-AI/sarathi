---
name: adversarial-pr-review
description: "Adversarial PR review — parallel cheap attackers propose concrete failure scenarios against the diff, a sonnet verifier confirms them against the code and assigns severity. Usage: /adversarial-pr-review <#N|branch> <--base ref> <--attackers N> <--non-interactive>"
user-invocable: true
arguments: "<#N|branch> <--base ref> <--attackers N> <--non-interactive>"
priority: 55
verifier-hints: '{"input":["PR"],"output":["adversarial-findings"],"checks":["manual"]}'
trigger: "adversarial review|attack.*pr|red.team.*pr|break this pr|try to break|attack the diff"
---

# /adversarial-pr-review — Adversarial PR Review

Red-teams a pull request **before merge** with the same challenge format
`/implement`'s red team uses — cheap parallel attack generation, then a strong
verifier:

```
diff → N parallel haiku attackers (explore-light)      each proposes concrete failure scenarios
     → sonnet verifier (code-reviewer, read-only)      confirms/refutes each against the code,
                                                        drops false positives, assigns severity
     → ATTACK-1..N [SEVERITY] findings
```

**Read-only, always.** Never edits code, never commits, never posts to GitHub.

**vs `/review-pr`**: `/review-pr` checks the PR against a type-specific
checklist (scope compliance, regression tests, behavior contract). This skill
tries to **break** the change — it asks "what input, state or sequence makes
this wrong?" and reports only scenarios it could confirm in the code.

**vs `/implement`'s red team**: that one runs inside the implementation loop
and sends findings to the builder team. This one runs on any PR or branch,
standalone, and produces a report.

## Writing state under `.claude/` (required for unattended runs)

`claude -p` denies every direct write under `.claude/`: the Write/Edit tools AND
Bash commands that write there (`>`, `>>`, `mkdir`, `rm`, `mv`, `cp`, `sed -i`) are
refused as sensitive-file edits (#778). Every write of a project `.claude/` path in
this skill goes through the toolkit helper; it works interactively too. Never use
the Write/Edit tools for these paths.

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
LIB="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/state-write.py"
python3 -I "$LIB" file "$ROOT/.claude/findings/adversarial-pr-review.json" <<'__ARTH_STATE_EOF__'
<file content>
__ARTH_STATE_EOF__
```

- Content goes in a QUOTED heredoc with the UNIQUE delimiter `__ARTH_STATE_EOF__`
  (a content line equal to the delimiter would end the heredoc and run the rest as
  shell — never let content contain it).
- `cd "$ROOT"` first: the Bash cwd persists between tool calls. Reading needs no helper.
- Only exact allowlisted names are writable; anything else is refused (exit 3) —
  report it, do not work around it.

## Argument Parsing

| Input | Action |
|-------|--------|
| `/adversarial-pr-review` | Diff of the current branch vs `origin/main` (fallback `main`) |
| `/adversarial-pr-review #88` | Diff of PR #88 (`gh pr diff 88`) |
| `/adversarial-pr-review feature/auth` | Diff of that branch vs the base ref |
| `/adversarial-pr-review --base develop` | Explicit base ref |
| `/adversarial-pr-review --attackers 3` | Number of parallel attackers (default 4, max 6) |
| `/adversarial-pr-review --non-interactive` | Never prompt; needs-input ends the run |

## Non-Interactive Mode

Active when `--non-interactive` is passed, OR env `CLAUDE_AUTOPILOT=1`, OR `CI=true`.

- Never call `AskUserQuestion`.
- If the diff cannot be resolved (bad PR number, unknown branch, unresolvable
  base), print the exact error and **end the run non-zero**.
- An empty diff is not an error: write an empty report, print
  `No changes to review.`, exit 0.
- The report is written and printed either way.

## Model Policy (Single Source of Truth)

Read `model-policy.yml` once — resolve from the first that exists:
`$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/model-policy.yml`
(the one toolkit root, OD-60), then `.claude/model-policy.yml` (project copy). Build:

```
POLICY[agent_key] = { "model": ..., "effort": ..., "fallback": ... }
```

| Step | Agent | Model from policy | Why |
|------|-------|-------------------|-----|
| 1. Load diff | — (Bash) | no LLM | deterministic |
| 2. Attack generation (parallel) | `explore-light` | `POLICY['explore-light']['model']` (haiku) | many cheap attempts |
| 3. Verification + severity | `code-reviewer` | `POLICY['code-reviewer']['model']` (sonnet) | one strong check |

If `model-policy.yml` is missing or unparseable, use `haiku` for attackers and
`sonnet` for verification (zero regression). On a deprecation error retry once
with `POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.


### Composition Loading (registry lookup)

Before spawning any agent, load `.claude/registry.json` when it exists and apply
`AGENT_SUBSTITUTIONS` (a calibrated custom agent replaces the default
`subagent_type`) and `AGENT_AUGMENTS` — the same registry lookup `/review-pr`
does in Step 1d. A missing registry means the defaults above; never fail on it.

## Execution Steps

### Step 1: Load the diff (deterministic)

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
# Base ref: --base > origin/main > main
BASE="${BASE_REF:-$(git rev-parse --verify -q origin/main >/dev/null && echo origin/main || echo main)}"
# PR number → gh pr diff; branch → git diff; default → current branch vs base
# (exact command chosen from the arguments table)
git diff --stat "$BASE"...HEAD          # changed files, insertions/deletions
git diff "$BASE"...HEAD > /tmp/adversarial-pr.diff
```

If the diff is empty, write the empty report (Step 4) and exit 0.

Collect:
- the diff itself (for the attackers),
- the changed file list and the full text of every changed file that is small
  enough to read (attackers read full files to see callers and state),
- the PR title/body when a PR number was given (`gh pr view N --json title,body`).

### Step 2: Parallel attack generation (haiku, read-only)

Spawn `N` `explore-light` agents in ONE message (parallel), each with a different
attack lens and the same diff + changed files:

| Lens | Attacker name | Asks |
|------|---------------|------|
| Input & parsing | `attacker-input` | malformed, empty, oversized, unicode, null, negative, off-by-one, type confusion |
| State & ordering | `attacker-state` | concurrency, races, retries, partial failure, idempotency, ordering, rollback |
| Error paths | `attacker-error` | swallowed errors, wrong error type, timeout, missing cleanup, fallback behavior |
| Contract & compat | `attacker-contract` | API shape, callers not updated, back-compat, schema/migration, config defaults |

When `--attackers` is lower than 4, keep the first N lenses; when higher, add
`attacker-security` (trust boundary / injection misuse) and `attacker-perf`
(quadratic work, unbounded memory) for the extra spawns.

Each attacker prompt contains: the diff, the changed file list, the PR title/body
(if any), and:

```
You are an adversary trying to break this change before it reaches production.
Read the changed files in full (and their callers) — do not guess.
Propose up to 5 concrete failure scenarios. For each, output exactly one JSON line:
{"lens":"<lens>","title":"<short>","trigger":"<exact input, state, or sequence>","impact":"<what breaks>","location":"<file>:<line>","confidence":0.0-1.0}
Only scenarios that are specific enough to reproduce. No style comments, no
"could be improved" notes, no severity (the verifier assigns it).
Read-only: never edit a file.
```

Collect all candidate lines. Merge duplicates by `(location, title)` keeping the
highest confidence.

### Step 3: Verification + severity (sonnet, read-only)

Spawn one `code-reviewer` agent (apply `AGENT_SUBSTITUTIONS['code-reviewer']` if a
calibrated substitute exists):

```
subagent_type: "{AGENT_SUBSTITUTIONS['code-reviewer'] or 'code-reviewer'}"
model: "{POLICY['code-reviewer']['model'] or 'sonnet'}"
name: "adversarial-verifier"
```

Prompt with the merged candidates, the diff, and the changed files. Instructions:

- **Read-only. Never edit a file.**
- For each candidate: read the code path it names and decide **confirmed** or
  **false positive**. A candidate is confirmed only if the trigger really reaches
  the changed code and really breaks it (show the line(s) that prove it). Drop
  anything speculative or already handled elsewhere (guards, validation, tests).
- Assign severity on the same scale `/implement`'s red team uses:
  - `CRITICAL` — data loss, auth bypass, security breach, production outage
  - `HIGH` — wrong behavior under realistic conditions, data corruption, broken contract
  - `MEDIUM` — edge case failures, degraded UX, performance issue
  - `LOW` — cosmetic, unlikely edge case, minor inconsistency
- Output confirmed findings in this exact format, numbered `ATTACK-1..N` ordered
  CRITICAL → LOW:

```
ATTACK-{N} [{SEVERITY}]: {title}
Trigger: {exact scenario}
Impact: {what breaks}
Location: {file}:{line}
Evidence: {the code line(s) that prove it}
Fix hint: {one sentence}
```

- End with exactly one machine line: `ADVERSARIAL-SUMMARY: confirmed=N dropped=M critical=N high=N medium=N low=N`

### Step 4: Write the report and print the summary

Write two artifacts through the helper (paths are allowlisted):

1. `.claude/findings/adversarial-pr-review.json`:

```json
{
  "kind": "adversarial-pr-review",
  "scope": {"type": "pr|branch|diff", "ref": "#88|feature/auth|origin/main", "base": "<base ref>", "files": 7},
  "scanned_at": "<ISO-8601 UTC>",
  "counts": {"candidates": 14, "confirmed": 3, "dropped": 11, "critical": 0, "high": 1, "medium": 2, "low": 0},
  "findings": [
    {"id": "ATTACK-1", "severity": "HIGH", "title": "…", "trigger": "…", "impact": "…", "location": "file:line", "evidence": "…", "fix": "…", "lens": "…"}
  ],
  "dropped": [ {"title": "…", "location": "…", "reason": "…"} ]
}
```

2. `.claude/findings/adversarial-pr-review.md` — the confirmed findings in the
   `ATTACK-{N} [{SEVERITY}]` format above, preceded by a counts table
   (candidates → confirmed → dropped, by severity).

Print to the console: the counts table, one line per confirmed finding
(`ATTACK-N [SEVERITY] title — location`), and the report path. With zero
confirmed findings print `No adversarial findings confirmed.` plus the candidate
and dropped counts.

## Output & Artifacts

| Path | Content |
|------|---------|
| `.claude/findings/adversarial-pr-review.json` | structured findings, counts, dropped candidates |
| `.claude/findings/adversarial-pr-review.md` | human-readable ATTACK-n report |

Nothing is posted to GitHub, no branch is created, no file outside
`.claude/findings/` is written.

## Rules

- **Read-only.** No Edit/Write on project files, no git commit/push, no PR review
  posting.
- **Attackers are cheap and parallel; the verifier is the gate.** Attackers only
  propose; every reported finding is confirmed by the sonnet verifier against the
  code. Never report an unconfirmed candidate.
- **Same format as `/implement`'s red team** (`ATTACK-{N} [{SEVERITY}]: title`,
  Trigger / Impact / Location).
- **No heuristic branch.** The pipeline has no mode/depth/tier choice — every
  step always runs in the same order with the same tier, so no Arth Decisions
  gate applies. Severity is the verifier's evidence-based output.
- **Deprecation fallback.** On a model deprecation error, retry once with
  `POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.

## Cost

~10-16 units per invocation: Step 1 is free; Step 2 is 4 Haiku `explore-light`
spawns (1u each, parallel); Step 3 is one Sonnet `code-reviewer` spawn (~7u). An
empty diff costs ~0.2u.

## Related

- `/security-review` — deterministic-first security classification (CWE/OWASP,
  CVSS-like severity)
- `/red-team-security-review` — attack-surface + STRIDE threat model with
  exploitability verdicts
- `/review-pr` — checklist-based PR review (scope compliance, regression tests,
  behavior contract)
- `/implement` — its red team uses the same ATTACK-n format inside the build loop
