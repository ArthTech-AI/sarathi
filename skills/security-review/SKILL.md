---
name: security-review
description: "Read-only security review — deterministic scan first (secrets, injection sinks, dangerous APIs, lockfile CVE check), then cheap-tier triage and confirmation with severity, CWE/OWASP mapping. Usage: /security-review <scope> <--base ref> <--non-interactive>"
user-invocable: true
arguments: "<scope> <--base ref> <--non-interactive>"
priority: 55
verifier-hints: '{"input":["code"],"output":["security-findings"],"checks":["manual"]}'
trigger: "security review|security audit|vulnerability scan|owasp|security check|find vulnerabilities"
---

# /security-review — Read-Only Security Review

Finds security defects in a repository or a diff with a cheap-model pipeline:
**deterministic checks first, LLM reasoning only over their hits.**

```
deterministic pass (regex rules + lockfile CVE check)   ~0 tokens
   → haiku triage   (explore-light, parallel)           maps hits → OWASP / CWE, drops obvious noise
   → sonnet confirm (code-reviewer, read-only)          verifies each candidate against the code,
                                                        assigns severity (CVSS-like) + trigger + fix
```

**Read-only, always.** The skill never edits project files, never commits, never
posts, and **never executes repository code** — no `npm test`, no `make`, no
project scripts. Only `git`, `rg`/`grep`, `cat`/`head`, `ls`, and the
metadata-only scanners named in Step 1 run.

**vs the built-in `/security-review`**: the built-in reviews pending branch
changes with Claude's own security reasoning. This skill is project-aware
(knowledge base + conventions), works on a whole repo or a diff, runs
deterministic rules before any LLM tokens, uses explicit cheap tiers per step,
and writes a structured findings artifact (`.claude/findings/security-review.json`)
that other tools — including the cloud-run findings view — can read.

## Writing state under `.claude/` (required for unattended runs)

`claude -p` denies every direct write under `.claude/`: the Write/Edit tools AND
Bash commands that write there (`>`, `>>`, `mkdir`, `rm`, `mv`, `cp`, `sed -i`) are
refused as sensitive-file edits (#778). Every write of a project `.claude/` path in
this skill goes through the toolkit helper; it works interactively too. Never use
the Write/Edit tools for these paths.

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
LIB="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/_lib/state-write.py"
python3 -I "$LIB" file "$ROOT/.claude/findings/security-review.json" <<'__ARTH_STATE_EOF__'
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
| `/security-review` | Scan the whole repository (`git ls-files`) |
| `/security-review src/api` | Scan only files under that path |
| `/security-review --base origin/main` | Scan only files changed vs `origin/main` (`git diff --name-only <ref>...HEAD`) |
| `/security-review --base origin/main src/` | Changed files, further filtered to the path |
| `/security-review --non-interactive` | Never prompt; needs-input ends the run (see below) |

`--base <ref>` and a positional `<scope>` combine (diff first, then path filter).
Default base when omitted: whole repository — this is a full review, not a diff
review (use `/adversarial-pr-review` for diff-only reasoning).

## Non-Interactive Mode

Active when `--non-interactive` is passed, OR env `CLAUDE_AUTOPILOT=1`, OR `CI=true`.

- Never call `AskUserQuestion`.
- The skill has no required input: with no args it scans the whole repository.
- If a step needs input it cannot derive (e.g. an unresolvable `--base` ref), print
  the exact error and **end the run non-zero** — do not guess, do not prompt.
- The report is written and printed either way; a run with zero findings exits 0.

## Model Policy (Single Source of Truth)

Read `model-policy.yml` once — resolve from the first that exists:
`$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/model-policy.yml`
(the one toolkit root, OD-60), then `.claude/model-policy.yml` (project copy). Build:

```
POLICY[agent_key] = { "model": ..., "effort": ..., "fallback": ... }
```

| Step | Agent | Model from policy | Why |
|------|-------|-------------------|-----|
| 1. Deterministic scan | — (Bash) | no LLM | pattern matching is free and exact |
| 2. Triage | `explore-light` | `POLICY['explore-light']['model']` (haiku) | classification over hits |
| 3. Confirm + severity | `code-reviewer` | `POLICY['code-reviewer']['model']` (sonnet) | evidence-based verdict |

If `model-policy.yml` is missing or unparseable, use `haiku` for triage and
`sonnet` for confirmation (zero regression). On a deprecation error retry once
with `POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.


### Composition Loading (registry lookup)

Before spawning any agent, load `.claude/registry.json` when it exists and apply
`AGENT_SUBSTITUTIONS` (a calibrated custom agent replaces the default
`subagent_type`) and `AGENT_AUGMENTS` — the same registry lookup `/review-pr`
does in Step 1d. A missing registry means the defaults above; never fail on it.

## Execution Steps

### Step 0: Resolve scope (deterministic)

```bash
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd -P)}"; cd "$ROOT" || exit 1
# Whole repo, or changed files vs a base ref, optionally narrowed to a path
if [ -n "${BASE_REF:-}" ]; then
  git diff --name-only "${BASE_REF}...HEAD" > /tmp/scope.raw || { echo "✗ cannot resolve --base ${BASE_REF}"; exit 1; }
else
  git ls-files > /tmp/scope.raw
fi
# Drop deleted files; apply optional path filter; keep text-ish files only
while IFS= read -r f; do
  [ -f "$f" ] || continue
  [ -n "${SCOPE_PATH:-}" ] && case "$f" in "$SCOPE_PATH"*) ;; *) continue ;; esac
  printf '%s\n' "$f"
done < /tmp/scope.raw > /tmp/scope.files
wc -l < /tmp/scope.files
```

If the list is empty, print `No files in scope — nothing to review.` and exit 0.

Skip binary files, lockfiles, and vendored/third-party trees for the regex pass
(`node_modules/`, `vendor/`, `dist/`, `build/`, `.git/`, `*.min.js`, `*.lock`,
`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `poetry.lock`,
`Cargo.lock`). Lockfiles are read only by the dependency check in Step 1c.

### Step 1: Deterministic pass (no LLM, no repo execution)

Collect **hits** — never final findings. Every hit is a candidate the triage step
will judge. Run the three checks below and record each hit as one JSON line:

```json
{"rule":"<rule-id>","file":"<path>","line":12,"excerpt":"<trimmed line>","cwe":"CWE-798"}
```

Write the hits to `.claude/findings/security-review-hits.jsonl` through the helper
(`printf '%s\n' "$LINE" | python3 -I "$LIB" append "$ROOT/.claude/findings/security-review-hits.jsonl"`),
clearing the file first (`python3 -I "$LIB" remove "$ROOT/.claude/findings/security-review-hits.jsonl"`).

Use `rg` when available, else `grep -rEn`. Keep excerpts ≤ 200 chars and redact
the middle of any suspected secret value (`AKIA…XXXX` — never write a live secret
into the findings artifact).

**1a. Secrets** (rule prefix `secret.`):

| Rule | Pattern |
|------|---------|
| `secret.aws-key` | `AKIA[0-9A-Z]{16}` |
| `secret.private-key` | `-----BEGIN (RSA \|EC \|OPENSSH \|DSA )?PRIVATE KEY-----` |
| `secret.github-token` | `gh[pousr]_[A-Za-z0-9]{36,}` |
| `secret.slack-token` | `xox[baprs]-[A-Za-z0-9-]{10,}` |
| `secret.google-api-key` | `AIza[0-9A-Za-z_-]{35}` |
| `secret.generic-assignment` | `(?i)(password\|passwd\|secret\|api[_-]?key\|access[_-]?token)\s*[:=]\s*['"][^'"]{8,}['"]` |
| `secret.jwt` | `eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.` |

**1b. Injection sinks and dangerous APIs** (rule prefix `sink.`):

| Rule | Pattern (per language) | CWE |
|------|------------------------|-----|
| `sink.dynamic-eval` | JS/TS `eval(`, `new Function(`; Python `eval(`, `exec(` | CWE-95 |
| `sink.shell-exec` | Python `shell\s*=\s*True`, `os\.system(`; JS `execSync(`, `child_process.*exec(` | CWE-78 |
| `sink.sql-concat` | a line with `SELECT\|INSERT\|UPDATE\|DELETE` and `+` / `${` / `%s` / `f"` / `f'` building the query | CWE-89 |
| `sink.html-injection` | JS/TS `innerHTML\s*=`, `dangerouslySetInnerHTML`, `document.write(` | CWE-79 |
| `sink.unsafe-deserialize` | Python `pickle\.loads?\(`, `yaml\.load\(` (no `SafeLoader` on the line); JS `node-serialize`, `serialize-javascript` | CWE-502 |
| `sink.tls-disabled` | `verify\s*=\s*False`, `rejectUnauthorized\s*:\s*false`, `InsecureSkipVerify\s*:\s*true`, `curl .*--insecure` | CWE-295 |
| `sink.path-from-input` | `os\.path\.join\(` / `path\.join\(` / `filepath\.Join\(` with `req\.`, `request.`, `input`, `user`, `params`, `query` on the line | CWE-22 |
| `sink.curl-pipe-sh` | `curl .*\| *(ba)?sh`, `wget .*\| *(ba)?sh` | CWE-78 |

**1c. Dependency / CVE check** — only if a lockfile is present at the repo root.
Use the first metadata-only scanner available (none of these run project code):

| Lockfile | Scanner |
|----------|---------|
| `package-lock.json` / `pnpm-lock.yaml` / `yarn.lock` | `osv-scanner --lockfile=<file> --format=json` or `npm audit --json --package-lock-only` |
| `requirements.txt` / `poetry.lock` / `uv.lock` | `osv-scanner --lockfile=<file> --format=json` or `pip-audit -r <file> -f json` |
| `go.sum` | `govulncheck -json ./...` (metadata only) |
| `Cargo.lock` | `cargo audit --json` |

- Run with a 120 s timeout; a scanner that is not installed or fails (offline,
  no network) is **skipped with a logged note** — never a hard failure:
  `dependency-cve: skipped (no scanner available or offline)`.
- Emit one hit per advisory: `{"rule":"dep.cve","file":"<lockfile>","line":0,"excerpt":"<pkg> <version> <advisory-id>","cwe":"CWE-1104"}`.
- Never run `npm install`, `pip install`, or any lifecycle script.

**1d. Route + auth surface list** (cheap, feeds triage): grep the in-scope files
for route/handler declarations (`app\.(get|post|put|patch|delete|use)\(`,
`@app\.(get|post|route)`, `@(Get|Post|Put|Patch|Delete)Mapping`, `router\.(get|post|put|patch|delete)`,
`http\.HandleFunc`, `export async function (GET|POST|PUT|PATCH|DELETE)`) and
middleware/auth guards (`auth`, `authenticate`, `requireAuth`, `authorize`,
`jwt`, `session`, `permission`, `isAdmin`). Record the count in the run summary —
triage uses it to judge whether a sink is reachable from an unauthenticated entry.

### Step 2: Haiku triage (parallel, cheap)

Read the hits file. If it has 0 hits, skip to Step 4 with an empty findings list.

Split the hits into batches of ≤ 40 (one batch per agent). For each batch spawn an
`explore-light` agent in ONE message (parallel):

```
subagent_type: "explore-light"
model: "{POLICY['explore-light']['model'] or 'haiku'}"
name: "triage-{batch}"
```

Prompt each with:
- the batch's hits (rule, file, line, excerpt — secrets already redacted),
- the route/auth surface count from Step 1d,
- the instruction: **read-only**. For each hit, open the file around the line
  (and the function it is in) and answer with one line per hit:
  `{"rule","file","line","verdict":"candidate|dismiss","reason":"…","cwe":"CWE-…","owasp":"A0X:2021 – …","confidence":0.0-1.0}`
  - `dismiss` when the hit is clearly benign: a test fixture with a fake value, a
    placeholder (`changeme`, `example`, `<your-key>`), a comment/docstring, a
    constant that never reaches a dangerous sink, a lockfile entry with no
    advisory.
  - `candidate` when the hit may be real — say what makes it reachable or
    exploitable in one sentence.
  - Map to the closest OWASP Top 10 2021 category and CWE id.
  - Never assign severity — that is Step 3's job.
- Return the JSON lines only (no prose).

Collect all triage lines; keep `candidate` rows as **candidates**.

### Step 3: Sonnet confirmation + severity (read-only)

If there are 0 candidates, skip to Step 4.

Spawn one `code-reviewer` agent (apply `AGENT_SUBSTITUTIONS['code-reviewer']` if a
calibrated substitute exists) with:

```
subagent_type: "{AGENT_SUBSTITUTIONS['code-reviewer'] or 'code-reviewer'}"
model: "{POLICY['code-reviewer']['model'] or 'sonnet'}"
name: "security-confirm"
```

Prompt it with the candidate list, the in-scope file list, and the project's
`.claude/project-profile.md` + `.claude/knowledge/shared/conventions.md` (if they
exist). Instructions:

- **Read-only. Never edit a file. Never run repository code.**
- For each candidate, read the full function and its callers and decide: real
  finding or false positive. Drop false positives with a one-line reason.
- For each confirmed finding produce exactly this JSON object:
  `{"id":"SEC-{N}","severity":"CRITICAL|HIGH|MEDIUM|LOW","title":"…","cwe":"CWE-…","owasp":"A0X:2021 – …","cvss":"CVSS:3.1/AV:…/AC:…/PR:…/UI:…/S:…/C:…/I:…/A:…","score":0.0-10.0,"file":"path","line":N,"trigger":"exact input/state/sequence that exploits it","evidence":"the code line(s) that prove it","fix":"one-sentence remediation"}`
- Severity rubric (same scale every toolkit skill uses):
  - `CRITICAL` — unauthenticated RCE / auth bypass / secret leak that grants
    access / SQLi with direct data access (CVSS ≥ 9.0)
  - `HIGH` — exploitable with realistic preconditions: injection behind auth,
    stored XSS, path traversal, unsafe deserialization, disabled TLS verification
    on a real connection, hardcoded production credential (7.0–8.9)
  - `MEDIUM` — needs unusual preconditions, defense-in-depth gaps, risky pattern
    that is not directly reachable (4.0–6.9)
  - `LOW` — hardening, info leak with negligible impact, suspicious but not
    exploitable (0.1–3.9)
- Sort output by severity (CRITICAL → LOW), renumber `SEC-1..N` in that order.
- End with exactly one machine line: `SECURITY-SUMMARY: critical=N high=N medium=N low=N`

### Step 4: Write the report and print the summary

Write two artifacts through the helper (paths are allowlisted):

1. `.claude/findings/security-review.json` — machine-readable:

```json
{
  "kind": "security-review",
  "scope": {"type": "repo|diff|path", "base": "<ref or null>", "path": "<path or null>", "files": 42},
  "scanned_at": "<ISO-8601 UTC>",
  "deterministic": {"hits": 12, "rules": {"secret.aws-key": 1}, "dependency_cve": "ok|skipped|none"},
  "counts": {"critical": 0, "high": 1, "medium": 2, "low": 0},
  "findings": [ /* the confirmed objects from Step 3 */ ],
  "dismissed": [ {"rule": "…", "file": "…", "line": 0, "reason": "…"} ]
}
```

2. `.claude/findings/security-review.md` — human report:

```markdown
# Security Review — {repo} ({scope description})

Scanned {N} files · {H} deterministic hits → {C} candidates → {F} confirmed findings

| Severity | Count |
|---|---|
| CRITICAL | … | HIGH | … | MEDIUM | … | LOW | … |

## Findings

### SEC-1 [HIGH] {title}
- **Where:** `{file}:{line}`
- **Class:** {CWE} · {OWASP} · CVSS {score} ({vector})
- **Trigger:** {trigger}
- **Evidence:** {evidence}
- **Fix:** {fix}
```

Print to the console: the counts table, one line per finding
(`SEC-N [SEVERITY] title — file:line`), and the report path. If there are zero
confirmed findings, print `No security findings confirmed.` and list the hit /
candidate counts so the empty result is auditable.

## Output & Artifacts

| Path | Content |
|------|---------|
| `.claude/findings/security-review.json` | structured findings + counts + dismissed hits |
| `.claude/findings/security-review.md` | human-readable report |
| `.claude/findings/security-review-hits.jsonl` | raw deterministic hits (audit trail) |

Nothing is posted to GitHub, no branch is created, no file outside
`.claude/findings/` is written.

## Rules

- **Read-only.** No Edit/Write on project files, no git commit/push, no PR review
  posting, no repository code execution.
- **Deterministic first.** No LLM call before Step 1 has produced its hits; LLM
  tokens are spent only on triage and confirmation of those hits.
- **Cheapest tier that can do the step.** Triage on `explore-light` (haiku);
  confirmation on `code-reviewer` (sonnet). No opus spawn.
- **No secrets in artifacts.** Redact suspected secret values in hits, evidence
  and excerpts (show at most the first 4 and last 2 characters).
- **No heuristic branch.** The pipeline has no depth/mode/tier choice to make —
  every step always runs in the same order with the same tier, so no Arth
  Decisions gate applies. Severity is the confirming model's evidence-based
  output, not a keyword rule.
- **Deprecation fallback.** On a model deprecation error, retry once with
  `POLICY[key]['fallback']`; if that also fails, hard-fail naming the key.

## Cost

~6-12 units per invocation on a typical repo: Step 1 is free (regex + optional
local scanner), Step 2 is 1-4 Haiku `explore-light` spawns (1u each), Step 3 is
one Sonnet `code-reviewer` spawn (~7u). A repo with no hits skips Steps 2-3
entirely (~0.2u). The dependency check is local metadata only; no network cost
unless a scanner fetches its advisory database.

## Related

- `/adversarial-pr-review` — diff-scoped failure-scenario review (correctness,
  not security classification)
- `/red-team-security-review` — attack-surface + STRIDE threat modeling with
  exploitability verdicts
- `/review-pr` — general PR review (scope compliance, tests, behavior contract)
