---
name: red-team-security-review
description: "Red-team security review — map attack surface (entry points, auth boundaries, trust edges, data flows), generate STRIDE threat hypotheses, cheaply validate them against the code, sonnet verdict with exploitability and fix hint. Usage: /red-team-security-review <scope> <--base ref> <--non-interactive>"
user-invocable: true
arguments: "<scope> <--base ref> <--non-interactive>"
priority: 55
verifier-hints: '{"input":["code"],"output":["threat-model"],"checks":["manual"]}'
trigger: "red.team|threat model|stride|attack surface|penetration test|adversarial security|security red team"
---

# /red-team-security-review — Red-Team Security Review

Thinks like an attacker with a cheap model budget:

```
map attack surface (deterministic)         entry points, auth boundaries, trust edges, data flows
   → STRIDE hypotheses (haiku, parallel)   6 categories, each proposes concrete threats
   → hypothesis validation (haiku, parallel) confirm/refute each against the code
   → sonnet verdict (code-reviewer)        exploitability + severity + fix hint per surviving scenario
```

**Read-only, always.** Never edits code, never commits, never executes
repository code, never posts to GitHub.

**vs `/security-review`**: that skill starts from deterministic pattern hits and
classifies them (CWE/OWASP, CVSS-like severity). This one starts from the
system's **architecture** — who can reach what — and derives threats that no
regex would find (missing authorization on a route, a trust boundary crossed by
a callback, a data flow that leaks across tenants).

## Writing state under `.claude/` (required for unattended runs)

`claude -p` denies every direct write under `.claude/`: the Write/Edit tools AND
Bash commands that write there (`>`, `>>`, `mkdir`, `rm`, `mv`, `cp`, `sed -i`) are
refused as sensitive-file edits (#778). Every write of a project `.claude/` path in
this skill goes through the toolkit helper; it works interactively too. Never use
the Write/Edit tools for these paths.

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
LIB="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/state-write.py"
python3 -I "$LIB" file "$ROOT/.claude/findings/red-team-security-review.json" <<'__ARTH_STATE_EOF__'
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
| `/red-team-security-review` | Whole repository (`git ls-files`) |
| `/red-team-security-review src/api` | Only files under that path |
| `/red-team-security-review --base origin/main` | Only files changed vs that ref |
| `/red-team-security-review --non-interactive` | Never prompt; needs-input ends the run |

## Non-Interactive Mode

Active when `--non-interactive` is passed, OR env `CLAUDE_AUTOPILOT=1`, OR `CI=true`.

- Never call `AskUserQuestion`.
- No required input: with no args it maps the whole repository.
- If a step needs input it cannot derive (e.g. an unresolvable `--base` ref), print
  the exact error and **end the run non-zero** — do not guess, do not prompt.
- The report is written and printed either way; zero surviving scenarios exits 0.

## Model Policy (Single Source of Truth)

Read `model-policy.yml` once — resolve from the first that exists:
`$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/model-policy.yml`
(the one toolkit root, OD-60), then `.claude/model-policy.yml` (project copy). Build:

```
POLICY[agent_key] = { "model": ..., "effort": ..., "fallback": ... }
```

| Step | Agent | Model from policy | Why |
|------|-------|-------------------|-----|
| 1. Attack surface | — (Bash) + one `explore-light` | `POLICY['explore-light']['model']` (haiku) | mechanical grep + cheap map |
| 2. STRIDE hypotheses | `explore-light` ×6 | haiku | many cheap hypotheses |
| 3. Hypothesis validation | `explore-light` ×batches | haiku | cheap evidence check |
| 4. Verdict + exploitability | `code-reviewer` | `POLICY['code-reviewer']['model']` (sonnet) | one strong verdict |

If `model-policy.yml` is missing or unparseable, use `haiku` for Steps 1-3 and
`sonnet` for Step 4 (zero regression). On a deprecation error retry once with
`POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.


### Composition Loading (registry lookup)

Before spawning any agent, load `.claude/registry.json` when it exists and apply
`AGENT_SUBSTITUTIONS` (a calibrated custom agent replaces the default
`subagent_type`) and `AGENT_AUGMENTS` — the same registry lookup `/review-pr`
does in Step 1d. A missing registry means the defaults above; never fail on it.

## Execution Steps

### Step 1: Map the attack surface (deterministic + one cheap map)

Run the greps below over the in-scope files (same scope rules as `/security-review`:
`git ls-files`, or `git diff --name-only <base>...HEAD`, optional path filter; skip
`node_modules/`, `vendor/`, `dist/`, `build/`, `.git/`, lockfiles, `*.min.js`).
Record every hit as one JSON line with `kind`, `file`, `line`, `excerpt`:

| Kind | Grep signals |
|------|--------------|
| `entry.http` | `app\.(get\|post\|put\|patch\|delete\|use)\(`, `@app\.(get\|post\|route)`, `@(Get\|Post\|Put\|Patch\|Delete)Mapping`, `router\.(get\|post\|put\|patch\|delete)`, `http\.HandleFunc`, `export async function (GET\|POST\|PUT\|PATCH\|DELETE)` |
| `entry.cli` | `cobra\.Command`, `click\.command`, `argparse\.ArgumentParser`, `yargs`, `commander\.` |
| `entry.queue` | `consumer`, `subscribe\(`, `on\(['"]message`, `sqs`, `kafka`, `rabbit` |
| `entry.webhook` | `webhook`, `callback`, `hook` route/handler lines |
| `auth.guard` | `authenticate`, `requireAuth`, `authorize`, `jwt`, `session`, `permission`, `isAdmin`, `@PreAuthorize`, `middleware.*auth` |
| `trust.external` | `fetch\(`, `axios\.`, `requests\.(get\|post)`, `http\.Client`, `urllib`, `curl ` |
| `data.store` | `INSERT`, `UPDATE`, `DELETE`, `SELECT`, `.find\(`, `\.save\(`, `fs\.write`, `writeFile`, `upload` |
| `secret.read` | `process\.env`, `os\.environ`, `os\.getenv`, `getenv\(`, `SecretStr`, `vault`, `kms` |

Write the surface map to `.claude/findings/red-team-security-surface.jsonl` through
the helper (clear the file first with `python3 -I "$LIB" remove …`).

Then spawn one `explore-light` agent (haiku) with the surface map + the repo
tree + `CLAUDE.md`/`.claude/project-profile.md` (if present) to produce a
one-paragraph **system summary**: what the system is, its trust boundaries
(public → edge → service → data), who the actors are (anonymous user,
authenticated user, admin, internal service, webhook sender), and the 3-6 most
important data flows between them. Its output is `SYSTEM_SUMMARY`.

### Step 2: STRIDE threat hypotheses (haiku, parallel)

Spawn 6 `explore-light` agents in ONE message (parallel), one per STRIDE category.
Each gets `SYSTEM_SUMMARY`, the surface map, and the in-scope file list:

| Agent | Category | Asks |
|-------|----------|------|
| `stride-spoofing` | Spoofing | can an actor pretend to be another (missing/weak auth, token confusion, session fixation, webhook signature) |
| `stride-tampering` | Tampering | can data be changed in transit or at rest without authorization (mass assignment, missing ownership checks, unsigned payloads) |
| `stride-repudiation` | Repudiation | can an action be denied or hidden (missing audit log, log injection, no user attribution) |
| `stride-info-disclosure` | Information disclosure | can data leak (IDOR, over-broad responses, error details, logs with secrets, tenant crossing) |
| `stride-dos` | Denial of service | can one actor exhaust resources (unbounded input, regex, fan-out, expensive auth path, missing rate limit) |
| `stride-elevation` | Elevation of privilege | can a lower-privileged actor gain rights (role checks missing, path from user to admin function, deserialization, template injection) |

Each agent prompt:

```
You are a threat modeler for the {CATEGORY} category. Use the system summary and
attack surface map; read the concrete files and handlers they point at.
Propose up to 5 concrete threat hypotheses. Each must name a real entry point and
the code path it reaches. Output exactly one JSON line per hypothesis:
{"category":"{CATEGORY}","title":"<short>","entry":"<file:line of the entry point>","path":"<file:line → file:line>","threat":"<what the attacker does>","impact":"<what they gain>","confidence":0.0-1.0}
No generic advice ("validate inputs"), no hypothesis without a file:line.
Read-only: never edit a file.
```

### Step 3: Hypothesis validation (haiku, parallel, batched)

If there are 0 hypotheses, skip to Step 4 with an empty scenario list.

Split the hypotheses into batches of ≤ 12. For each batch spawn one `explore-light`
agent (parallel) with the batch and the in-scope files:

```
For each hypothesis, read the named entry point and every file on its path and
decide: valid or refuted. A hypothesis is valid only if the code path it names
really exists and really lacks the control the threat assumes (show the line(s)).
Refute it if a guard, middleware, validation, type constraint or caller contract
already blocks it — name that guard.
Output exactly one JSON line per hypothesis:
{"title":"<same title>","verdict":"valid|refuted","evidence":"<file:line — why>","preconditions":"<what the attacker needs first>"}
Read-only: never edit a file.
```

Keep `valid` hypotheses as **surviving scenarios**.

### Step 4: Sonnet verdict (read-only)

If there are 0 surviving scenarios, skip to Step 5 with an empty findings list.

Spawn one `code-reviewer` agent (apply `AGENT_SUBSTITUTIONS['code-reviewer']` if a
calibrated substitute exists) with the surviving scenarios, their evidence, the
surface map and the system summary:

```
subagent_type: "{AGENT_SUBSTITUTIONS['code-reviewer'] or 'code-reviewer'}"
model: "{POLICY['code-reviewer']['model'] or 'sonnet'}"
name: "red-team-verdict"
```

Instructions:

- **Read-only. Never edit a file. Never run repository code.**
- Re-check each surviving scenario against the code yourself; drop any that do
  not hold. Assign for each confirmed scenario exactly this JSON object:
  `{"id":"RT-{N}","category":"Spoofing|Tampering|Repudiation|Information disclosure|Denial of service|Elevation of privilege","severity":"CRITICAL|HIGH|MEDIUM|LOW","title":"…","entry":"file:line","attack_path":"file:line → … → file:line","trigger":"exact input/state/sequence","impact":"…","exploitability":"easy|moderate|hard","preconditions":"…","fix":"one-sentence remediation"}`
- `exploitability`:
  - `easy` — no authentication, no special state; a single request or input
  - `moderate` — needs an authenticated account, a valid token, or specific state
  - `hard` — needs a privileged account, race, or chain of several conditions
- Severity: `CRITICAL` unauthenticated full compromise; `HIGH` realistic
  preconditions + serious impact; `MEDIUM` unusual preconditions or limited
  impact; `LOW` hardening / negligible impact.
- Sort CRITICAL → LOW and renumber `RT-1..N`.
- End with exactly one machine line:
  `REDTEAM-SUMMARY: confirmed=N refuted=M critical=N high=N medium=N low=N`

### Step 5: Write the report and print the summary

Write two artifacts through the helper (paths are allowlisted):

1. `.claude/findings/red-team-security-review.json`:

```json
{
  "kind": "red-team-security-review",
  "scope": {"type": "repo|diff|path", "base": "<ref or null>", "path": "<path or null>", "files": 42},
  "scanned_at": "<ISO-8601 UTC>",
  "system_summary": "<SYSTEM_SUMMARY>",
  "counts": {"surface": 87, "hypotheses": 18, "surviving": 7, "confirmed": 4, "critical": 0, "high": 2, "medium": 1, "low": 1},
  "findings": [ /* confirmed scenario objects from Step 4 */ ],
  "refuted": [ {"title": "…", "reason": "…"} ]
}
```

2. `.claude/findings/red-team-security-review.md`:

```markdown
# Red-Team Security Review — {repo}

## Attack surface
{entry points by kind, auth guards found, trust boundaries from SYSTEM_SUMMARY}

## Scenarios

### RT-1 [HIGH] {title} ({category})
- **Entry:** `{entry}`
- **Attack path:** {attack_path}
- **Trigger:** {trigger}
- **Impact:** {impact}
- **Exploitability:** {exploitability} — {preconditions}
- **Fix:** {fix}
```

Print to the console: the counts table, one line per confirmed scenario
(`RT-N [SEVERITY] title (category) — entry`), and the report path. With zero
confirmed scenarios print `No red-team scenarios confirmed.` plus the hypothesis
and refuted counts.

## Output & Artifacts

| Path | Content |
|------|---------|
| `.claude/findings/red-team-security-review.json` | system summary, counts, confirmed scenarios, refuted hypotheses |
| `.claude/findings/red-team-security-review.md` | attack surface + RT-n report |
| `.claude/findings/red-team-security-surface.jsonl` | raw attack-surface map (audit trail) |

Nothing is posted to GitHub, no branch is created, no file outside
`.claude/findings/` is written.

## Rules

- **Read-only.** No Edit/Write on project files, no git commit/push, no PR review
  posting, no repository code execution.
- **Hypotheses must cite code.** No hypothesis without a `file:line` entry point;
  no reported scenario without the sonnet verdict confirming it.
- **Cheapest tier per step.** Surface map, STRIDE hypotheses and validation run
  on `explore-light` (haiku); only the verdict runs on `code-reviewer` (sonnet).
  No opus spawn.
- **No heuristic branch.** The pipeline has no mode/depth/tier choice — every
  step always runs in the same order with the same tier, so no Arth Decisions
  gate applies. Severity and exploitability are the verdict model's
  evidence-based output.
- **Deprecation fallback.** On a model deprecation error, retry once with
  `POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.

## Cost

~14-24 units per invocation: Step 1 is free greps + 1 Haiku spawn (1u); Step 2 is
6 Haiku spawns (6u, parallel); Step 3 is 1-2 Haiku spawns (1-2u); Step 4 is one
Sonnet spawn (~7u). A repo with no hypotheses skips Steps 3-4 (~7u).

## Related

- `/security-review` — deterministic-first security findings (CWE/OWASP, CVSS-like)
- `/adversarial-pr-review` — diff-scoped failure scenarios (correctness, not STRIDE)
- `/review-pr` — checklist-based PR review
