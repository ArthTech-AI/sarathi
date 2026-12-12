#!/usr/bin/env bash
# toolkit-cli.sh — run the Arth toolkit CLI (bin/cli.js) from wherever /calibrate is installed.
#
# Usage: toolkit-cli.sh <cli args...>      e.g. toolkit-cli.sh setup --both --claude-categories core /proj
#
# Where this script lives decides the install type (#779):
#   - source checkout / symlink install: <toolkit>/skills/calibrate/toolkit-cli.sh,
#     next to <toolkit>/bin/cli.js and <toolkit>/install.sh  -> runs node bin/cli.js
#   - marketplace plugin: <plugin>/commands/toolkit-cli.sh next to
#     <plugin>/.claude-plugin/plugin.json. The plugin does not ship bin/cli.js or
#     install.sh: its agents, skills and hooks are already active, so there is
#     nothing to install per category. Prints "PLUGIN <name> <root>" and exits 20.
#     It never falls back to ~/.claude-agents in plugin mode: a category install
#     from a checkout would copy a second set of the plugin's skills into the project.
#
# Exit codes: the CLI's own code when it ran; 20 = plugin install (nothing to run);
#             3 = no toolkit CLI found; 4 = node is missing.
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

if [ -f "$here/../.claude-plugin/plugin.json" ]; then
    root="$(cd "$here/.." && pwd -P)"
    if [ ! -f "$root/bin/cli.js" ]; then
        name="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("name","plugin"))' \
            "$root/.claude-plugin/plugin.json" 2>/dev/null || echo plugin)"
        echo "PLUGIN $name $root"
        exit 20
    fi
elif [ -f "$here/../../bin/cli.js" ] && [ -f "$here/../../install.sh" ]; then
    root="$(cd "$here/../.." && pwd -P)"
else
    echo "NO_CLI: no bin/cli.js next to $here (not a toolkit checkout or a marketplace plugin)" >&2
    exit 3
fi

command -v node >/dev/null 2>&1 || { echo "NO_NODE: node is required to run $root/bin/cli.js" >&2; exit 4; }
exec node "$root/bin/cli.js" "$@"
