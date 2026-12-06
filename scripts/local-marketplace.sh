#!/usr/bin/env bash
# Write a marketplace with a copy of the plugin to <out-dir>, pointed at another MCP server (for example staging), under the marketplace
# name bigbooks-local so it can sit beside a real install. The tracked files are not modified.
#
#   scripts/local-marketplace.sh <mcp-url> <out-dir>
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
[ $# -eq 2 ] || { echo "usage: scripts/local-marketplace.sh <mcp-url> <out-dir>" >&2; exit 2; }
URL=$1
OUT=$2
case "$URL" in http://?* | https://?*) ;; *) echo "local-marketplace.sh: <mcp-url> must be http(s)://" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "local-marketplace.sh: jq not found" >&2; exit 2; }
if [ -e "$OUT" ]; then
    { [ -d "$OUT" ] && [ -z "$(ls -A "$OUT")" ]; } || { echo "local-marketplace.sh: $OUT exists and is not an empty directory" >&2; exit 2; }
fi

SRC="$ROOT/plugins/bigbooks"
DST="$OUT/plugins/bigbooks"
mkdir -p "$OUT/.claude-plugin" "$DST/.claude-plugin" "$DST/skills" "$DST/assets" || exit 2
jq '.name = "bigbooks-local"' "$ROOT/.claude-plugin/marketplace.json" >"$OUT/.claude-plugin/marketplace.json" || exit 1
cp "$SRC/.claude-plugin/plugin.json" "$DST/.claude-plugin/plugin.json"
jq --arg u "$URL" '.mcpServers.bigbooks.url = $u' "$SRC/.mcp.json" >"$DST/.mcp.json" || exit 1
cp "$SRC/README.md" "$SRC/LICENSE" "$DST/"
cp -R "$SRC/skills/." "$DST/skills/"
cp -R "$SRC/assets/." "$DST/assets/"

echo "Wrote $OUT (MCP URL $URL). Next:"
echo "  claude plugin marketplace add $OUT"
echo "  claude plugin install bigbooks@bigbooks-local"
