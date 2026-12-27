# Changelog

All notable changes to this project are listed here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Contributions ported from a public pull request credit the author and link the
pull request.

## [Unreleased]

## [1.0.5] - 2026-12-27

### Added

- Three read-only review skills:
  - `/security-review` — deterministic scan (secrets, injection sinks, dangerous APIs, lockfile CVE check) → cheap triage → confirmed findings report with CWE, OWASP and severity.
  - `/adversarial-pr-review` — pull-request diff → parallel attackers (input, state, error paths, contract) → verified `ATTACK-n` findings.
  - `/red-team-security-review` — attack-surface map → STRIDE threat hypotheses → validated scenarios with exploitability and a fix hint.

  All three never execute repository code, never post to GitHub, and write their reports to `.claude/findings/`.
- `--non-interactive` for `/implement`, `/fix`, `/review-pr` and `/qa`: never prompts; documented defaults apply, and a checkpoint with no safe default ends the run with a clear error and non-zero exit.

### Security

- Toolkit hooks, scripts and skills never run, source, follow, or send credentials to anything a cloned repository controls. Toolkit code resolves from the install rather than the project; Python runs isolated and never with the project on `sys.path`; every project-file read or write goes through one path rule that refuses links, `..` components and the project root; `HOME`, `PATH` and `CLAUDE_PROJECT_DIR` are normalised before use.

## [1.0.4] - 2026-12-12

### Changed

- The copyright holder in `LICENSE` notices and `NOTICE` is Arth AI LLC.

### Fixed

- Unattended runs (`claude -p`, CI, autopilot) now get through the core flow:
  `/calibrate`, `/planning`, `/implementation-plan` and `/fix`. Claude Code
  refuses direct writes under a project's `.claude/` in those runs, so the
  skills write their state through a small helper that accepts only toolkit
  state files. The helper never writes Claude Code settings, hooks, `.git`,
  `CLAUDE.md`, `.mcp.json`, the toolkit's own code, or any file a hook runs
  as shell.
- `/calibrate` scores the toolkit's agents and skills in a plugin install
  (it only looked in a git-clone install before).
- An unattended `/calibrate` no longer stops to ask for `/otel-setup` or for
  install choices. It writes the profile, knowledge base and knowledge graph,
  installs nothing, and says how to install the recommendations.
- `/planning`, `/implementation-plan`, `/fix` and `/implement` run every step
  at any task size, including the agents, the design spec, the scope lock and
  the knowledge-base write-back. The plan's debate record lists only the
  agents that actually ran.
- The session-end telemetry hook no longer reports "Hook cancelled": it
  records the session and hands the upload to a background worker.
- `/calibrate`'s installer finds the plugin's own command-line tool, so it no
  longer skips categories in a plugin install.
- `/otel-setup` decides which install owns a running telemetry stack from
  Docker's labels, and never attaches to another install's stack.

### Known issues

- `/arth-setup`, `/decisions-setup`, `/otel-setup`, `/welcome` and the
  `/extensions-*` skills still ask for approval when they write under
  `.claude/`. Run them in an interactive session.
- `/otel-setup` may not name a telemetry stack that another install on the
  same machine already runs before asking its questions. It still refuses to
  start a second stack.
- An unattended `/calibrate` installs no categories, MCP servers or hooks.
  Re-run it interactively, or set `ARTH_INSTALL_CHOICE=all`.
- Without the optional memory CLI, `/calibrate` reports that it skipped the
  knowledge export.
- `/calibrate` leaves the `CLAUDE.md` placeholder sections for `/scan` to fill.
- After `/plugin uninstall`, Claude Code keeps its plugin cache under
  `~/.claude/plugins/cache/`.

## [1.0.0]

First public release of Arth Sarathi under the Apache License 2.0.

### Added

- The plugin marketplace (`.claude-plugin/marketplace.json`) with twelve open
  plugins: `atlas`, `canvas`, `compass`, `cruise`, `forge`, `prime`, `prism`,
  `router`, `scalpel`, `sentinel`, `shield` and `spark`. Add it with
  `/plugin marketplace add ArthTech-AI/sarathi`, then install a plugin, for
  example `/plugin install prime@sarathi`.
- The source of the agents, skills and hooks the plugins are compiled from.
- Documentation (`docs/`): install and first fix, what runs on your machine,
  Arth Decisions and privacy, troubleshooting, upgrade and uninstall.
- `LICENSE`, `NOTICE` (third-party components and their licences), `REUSE.toml`,
  `CONTRIBUTING.md` (DCO sign-off), `CODE_OF_CONDUCT.md`, `SECURITY.md` and
  `GOVERNANCE.md`.

[Unreleased]: https://github.com/ArthTech-AI/sarathi/compare/v1.0.4...HEAD
[1.0.4]: https://github.com/ArthTech-AI/sarathi/compare/v1.0.3...v1.0.4
[1.0.0]: https://github.com/ArthTech-AI/sarathi/releases/tag/v1.0.0
