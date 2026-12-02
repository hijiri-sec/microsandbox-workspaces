#!/usr/bin/env bash
# Generate recipes/microsandbox.json from src/microsandbox-workspace.sh.
#
# Orca runs a plugin recipe's commands from the project's repository with
# `/bin/sh -c`, and does not tell them where the plugin is installed. So each
# command carries the whole script: `/bin/bash -c '<script>' <name> <phase>`.
# What the user approves on install is then exactly the code that runs.
#
#   scripts/build-recipe.sh          write the recipe
#   scripts/build-recipe.sh --check  fail if the committed recipe is stale (CI)
set -euo pipefail
cd "$(dirname "$0")/.."

src=src/microsandbox-workspace.sh
out=recipes/microsandbox.json
max=$((32 * 1024))   # Orca's limit per lifecycle command

# Drop full-line comments (not the shebang, not heredoc bodies) and blank lines.
body="$(awk '
    NR == 1 { next }
    inhd { print; if ($0 ~ "^" term "$") inhd = 0; next }
    /<<'\''[A-Z]+'\''/ { match($0, /<<'\''[A-Z]+'\''/); term = substr($0, RSTART + 3, RLENGTH - 4); inhd = 1 }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { print }
' "$src")"
quoted="'$(printf '%s' "$body" | sed "s/'/'\\\\''/g")'"

cmd() { printf '/bin/bash -c %s microsandbox-workspace %s' "$quoted" "$1"; }
for phase in create suspend resume destroy; do
    n=$(cmd "$phase" | wc -c | tr -d ' ')
    [ "$n" -le "$max" ] || { echo "build-recipe: $phase command is $n bytes (limit $max)" >&2; exit 1; }
done

json="$(jq -n --arg c "$(cmd create)" --arg s "$(cmd suspend)" --arg r "$(cmd resume)" --arg d "$(cmd destroy)" '{
  schemaVersion: 1,
  id: "microsandbox",
  name: "microsandbox (microVM)",
  description: "Each workspace runs in its own microsandbox microVM: own kernel, own Docker Engine, deny-by-default network, and a Claude token that never enters the VM.",
  checkoutMode: "provisioned-root",
  create: $c, suspend: $s, resume: $r, destroy: $d
}')"

if [ "${1:-}" = --check ]; then
    [ "$json" = "$(cat "$out" 2>/dev/null)" ] || { echo "build-recipe: $out is stale -- run scripts/build-recipe.sh" >&2; exit 1; }
    echo "build-recipe: $out is up to date"
else
    mkdir -p "$(dirname "$out")"
    printf '%s\n' "$json" > "$out"
    echo "build-recipe: wrote $out ($(wc -c < "$out" | tr -d ' ') bytes, $(cmd create | wc -c | tr -d ' ') per command)"
fi
