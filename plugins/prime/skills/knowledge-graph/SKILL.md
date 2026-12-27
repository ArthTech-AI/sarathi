---
name: knowledge-graph
description: "Infrastructure skill: indexes KB markdown files into a queryable node graph. Provides kg-ingest.sh, kg-query.sh, and kg-write.sh for skills to use."
user-invocable: false
---

# Knowledge Graph — KB Indexing Infrastructure

This is NOT a slash command. It is a set of shell scripts that other skills call
to query the shared knowledge base without loading every KB file in full.

## Scripts

| Script | Purpose | Usage |
|--------|---------|-------|
| `kg-ingest.sh` | Build/rebuild graph from KB files | `kg-ingest.sh [--rebuild]` |
| `kg-query.sh` | Query graph by keyword overlap | `kg-query.sh "<context>" [--top N] [--threshold F] [--type TYPE] [--debug]` |
| `kg-write.sh` | Append or reinforce a node | `kg-write.sh <type> "<summary>" "<source>"` |

## Integration Pattern for Skills

Add this block BEFORE reading KB files directly:

```bash
# Supplemental KB context via knowledge graph.
# The ONE resolved toolkit root (OD-60): the plugin path Claude Code writes in,
# else the git-clone install; a copy inside the project never runs.
KG_SCRIPT="$(bash "$(echo '${CLAUDE_PLUGIN_ROOT}' | sed "s|^[$].*|$HOME/.claude-agents|")/hooks/lib/arth-toolkit.sh" root '${CLAUDE_PLUGIN_ROOT}')/skills/knowledge-graph/kg-query.sh"   # toolkit root from the one resolver (OD-60)
if [ -f "$KG_SCRIPT" ]; then
    kg_result=$("$KG_SCRIPT" "<task keywords>" 2>/dev/null)
    kg_exit=$?
    # Exit 0 + non-empty: prepend as supplemental context
    # Exit 3 (stale) or exit 1 (error) or empty: skip graph, use full file reads
fi
# ALWAYS proceed with existing KB reads regardless of graph output
```

## Exit Codes (kg-query.sh)

| Code | Meaning | Action |
|------|---------|--------|
| 0 | Success, fresh graph | Use output if non-empty |
| 1 | Fatal error | Skip graph, proceed normally |
| 3 | Stale graph | Skip graph, proceed normally |

## graph.jsonl Schema (v1)

Line 1 (header):
```json
{"_schema":1,"_ingested":"ISO-DATE","_source_count":N,"_node_count":N}
```
Node lines:
```json
{"id":"conv-001","type":"convention","source":"conventions.md","parent_section":"...","heading":"...","body":"...","keywords":["bash","script"],"weight":1.2,"hash":"SHA256","last_seen":"ISO-DATE"}
```

Node types and weights: `convention`/`pattern` = 1.2, `domain`/`decision` = 1.0, `vocabulary` = 0.8, `otel` = 0.5

## Maintenance

- Run `kg-ingest.sh --rebuild` after updating any `.claude/knowledge/shared/*.md` file
- The graph directory `.claude/knowledge/graph/` is gitignored (generated from KB files)
- Write-back via `kg-write.sh` reinforces frequently matched nodes (+0.1 weight per call)

## Cost

Zero — not user-facing. Infrastructure for other skills. When called: kg-query.sh ~1-2 units (grep + JSON parse); kg-write.sh negligible (append + reinforce).
