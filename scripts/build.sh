#!/usr/bin/env bash
# Validate the plugin sources, then assemble dist/bigbooks-openai-<version>.zip (the ChatGPT directory upload).
#
#   scripts/build.sh [--allow-missing-demo]
#
# Exit 0 and a last stdout line "BUILT dist/bigbooks-openai-<version>.zip" on success. On any rule failure: exit 1,
# no ZIP, and one stderr line "ERROR <RULE-ID>: <detail>" per failed rule (every rule is evaluated). Missing
# jq or zip: exit 2. Needs bash 3.2+, jq, zip, git (optional: falls back to find), od.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$ROOT" || exit 2

ALLOW_MISSING_DEMO=0
for arg in "$@"; do
    case "$arg" in
    --allow-missing-demo) ALLOW_MISSING_DEMO=1 ;;
    *) echo "usage: scripts/build.sh [--allow-missing-demo]" >&2; exit 2 ;;
    esac
done

for tool in jq zip; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR TOOLING: $tool not found" >&2; exit 2; }
done

PLUGIN_DIR=plugins/bigbooks
PLUGIN=$PLUGIN_DIR/.claude-plugin/plugin.json
MARKET=.claude-plugin/marketplace.json
MCP=$PLUGIN_DIR/.mcp.json
LISTING=listing/listing.json
REVIEW=listing/openai-review.json
TOOLS=listing/tools-referenced.txt
TERMS=listing/forbidden-terms.txt
SKILL=$PLUGIN_DIR/skills/bigbooks/SKILL.md
ICON=$PLUGIN_DIR/assets/icon.png
README=README.md
PLUGIN_README=$PLUGIN_DIR/README.md
PROD_URL="https://api.bigbooks.app/v1/mcp/message"

FAILED=0
err() { echo "ERROR $1: $2" >&2; FAILED=1; }

# ok FILE: the file exists and parses as JSON.
ok() { [ -f "$1" ] && jq -e . "$1" >/dev/null 2>&1; }

# A stale ZIP for the current version must not survive a failed build.
VERSION=$(jq -r '.version // empty' "$PLUGIN" 2>/dev/null)
[ -n "$VERSION" ] && rm -f "dist/bigbooks-openai-$VERSION.zip"

# File lists are NUL-separated, so git never C-quotes a name (it does for a double quote, a backslash, a tab, a
# newline or, without core.quotePath=false, any byte above 0x7F) and a name holding a newline stays one name.
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    json_files() { git ls-files -z -co --exclude-standard -- '*.json'; }
    folder_files() { git ls-files -z -co --exclude-standard -- "$PLUGIN_DIR"; }
else
    json_files() { find . -name '*.json' -not -path './dist/*' -not -path './.git/*' -print0; }
    folder_files() { find "$PLUGIN_DIR" ! -type d -print0 2>/dev/null; }
fi

# shown NAME: the name on one line (a tab or newline in it printed as "?").
shown() { printf '%s' "$1" | tr '\n\t' '??'; }

# ---- JSON: every tracked .json file parses ----------------------------------------------------------------
while IFS= read -r -d '' f; do
    f=${f#./}
    [ -f "$f" ] || continue
    jq -e . "$f" >/dev/null 2>&1 || err JSON "$(shown "$f") does not parse"
done < <(json_files)

# ---- plugin folder ----------------------------------------------------------------------------------------
# PLUGIN-FILES: plugins/bigbooks holds exactly the six files an install may ship, each a regular file. Every path
# under it is compared as a whole name: anything else there (a file, a symlink to anything, a submodule) is an extra,
# and the only path passed over is a tracked one that is gone from the disk, which then counts as missing.
SEEN=" "
while IFS= read -r -d '' f; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case "${f#"$PLUGIN_DIR"/}" in
    .claude-plugin/plugin.json | .mcp.json | LICENSE | README.md | assets/icon.png | skills/bigbooks/SKILL.md)
        SEEN="$SEEN${f#"$PLUGIN_DIR"/} "
        { [ -f "$f" ] && [ ! -L "$f" ]; } || err PLUGIN-FILES "$f is not a regular file"
        ;;
    *) err PLUGIN-FILES "$(shown "$f") is not one of the six files $PLUGIN_DIR may hold" ;;
    esac
done < <(folder_files)
for rel in .claude-plugin/plugin.json .mcp.json LICENSE README.md assets/icon.png skills/bigbooks/SKILL.md; do
    case "$SEEN" in *" $rel "*) ;; *) err PLUGIN-FILES "$PLUGIN_DIR/$rel is missing" ;; esac
done

# README-SYNC: the plugin README is the root README up to its "## For maintainers" line, trailing blank lines trimmed.
# README-WORDS: at least 40 words outside fenced code blocks.
if [ -f "$README" ] && grep -Eq '^## For maintainers[[:space:]]*$' "$README"; then
    if [ -f "$PLUGIN_README" ]; then
        awk '/^## For maintainers[ \t\r]*$/ { exit } /^[ \t\r]*$/ { blank++; next } { for (; blank > 0; blank--) print ""; blank = 0; print }' "$README" |
            cmp -s - "$PLUGIN_README" || err README-SYNC "$PLUGIN_README differs from $README above its '## For maintainers' line"
    fi
else
    err README-SYNC "$README has no '## For maintainers' line"
fi
if [ -f "$PLUGIN_README" ]; then
    WORDS=$(awk '/^[[:space:]]*```/ { fenced = !fenced; next } !fenced { n += NF } END { print n + 0 }' "$PLUGIN_README")
    [ "$WORDS" -ge 40 ] || err README-WORDS "$PLUGIN_README has $WORDS words outside code blocks, the directory needs at least 40"
fi
# LICENSE-SYNC: the plugin folder carries its own copy of the license.
{ [ -f "$PLUGIN_DIR/LICENSE" ] && cmp -s LICENSE "$PLUGIN_DIR/LICENSE"; } || err LICENSE-SYNC "$PLUGIN_DIR/LICENSE is missing or differs from LICENSE"

# ---- listing.json -----------------------------------------------------------------------------------------
LISTING_PROGRAM='
def str($k): (.[$k] | type) == "string";
def strfield($k; $max):
  if (.[$k] | type) != "string" then "LISTING-REQUIRED\t\($k) is missing or not a string"
  elif (.[$k] | length) < 1 or (.[$k] | length) > $max then "LISTING-LENGTH\t\($k) is \(.[$k] | length) characters, limit 1 to \($max)"
  else empty end;
def listfield($k; $maxn; $maxlen):
  if (.[$k] | type) != "array" then "LISTING-REQUIRED\t\($k) is missing or not an array"
  elif (.[$k] | length) < 1 or (.[$k] | length) > $maxn then "LISTING-LENGTH\t\($k) has \(.[$k] | length) entries, limit 1 to \($maxn)"
  else (.[$k][] | if type != "string" then "LISTING-REQUIRED\t\($k) has an entry that is not a string"
        elif (length < 1 or length > $maxlen) then "LISTING-LENGTH\t\($k) has an entry of \(length) characters, limit 1 to \($maxlen)"
        else empty end) end;
def urlfield($k):
  if (.[$k] | type) != "string" then "LISTING-REQUIRED\t\($k) is missing or not a string"
  elif ((.[$k] | startswith("https://")) | not) or (.[$k] | length) > 1024 then "LISTING-URL\t\($k) must start with https:// and be at most 1024 characters"
  else empty end;
( if (.slug | type) != "string" then "LISTING-REQUIRED\tslug is missing or not a string"
  elif .slug != "bigbooks" then "LISTING-SLUG\tslug is \"\(.slug)\", must be bigbooks" else empty end ),
strfield("displayName"; 30), strfield("developerName"; 80), strfield("shortDescription"; 30),
strfield("tagline"; 200), strfield("longDescription"; 2000),
( if (.openaiCategory | type) != "string" or (.openaiCategory | length) < 1 then "LISTING-REQUIRED\topenaiCategory is missing or empty" else empty end ),
listfield("categories"; 5; 100000), listfield("capabilities"; 20; 120), listfield("defaultPrompts"; 3; 128),
urlfield("websiteUrl"), urlfield("supportUrl"), urlfield("privacyPolicyUrl"), urlfield("termsOfServiceUrl"), urlfield("documentationUrl"),
( if (.supportEmail | type) != "string" then "LISTING-REQUIRED\tsupportEmail is missing or not a string"
  elif (.supportEmail | test("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$")) | not then "LISTING-EMAIL\tsupportEmail is not an email address" else empty end ),
( if (.brandColor | type) != "string" then "LISTING-REQUIRED\tbrandColor is missing or not a string"
  elif (.brandColor | test("^#[0-9A-Fa-f]{6}$")) | not then "LISTING-COLOR\tbrandColor must look like #RRGGBB" else empty end )
'
LISTING_OK=0
if ok "$LISTING"; then
    LISTING_OK=1
    LISTING_ERRORS=$(jq -r "$LISTING_PROGRAM" "$LISTING")
    while IFS="$(printf '\t')" read -r rule detail; do
        [ -n "$rule" ] && err "$rule" "$detail"
    done <<EOF
$LISTING_ERRORS
EOF
elif [ ! -f "$LISTING" ]; then
    err LISTING-REQUIRED "$LISTING is missing"
fi

# ---- copy rules -------------------------------------------------------------------------------------------
# contains FILE TERM: the file has TERM, case-insensitively as a plain substring (SKILL.md: lines with "never" skipped).
contains() {
    if [ "$1" = "$SKILL" ]; then
        grep -vi -- 'never' "$1" | grep -iqF -- "$2"
    else
        grep -iqF -- "$2" "$1"
    fi
}
if [ ! -f "$TERMS" ] || ! grep -q '[^[:space:]]' "$TERMS"; then
    err COPY-FORBIDDEN "$TERMS is missing or has no terms, so the copy rules cannot be checked"
else
    for f in "$LISTING" "$REVIEW" "$SKILL" "$README" "$PLUGIN_README" "$PLUGIN" "$MARKET"; do
        [ -f "$f" ] || continue
        while IFS= read -r term || [ -n "$term" ]; do
            [ -n "$term" ] || continue
            contains "$f" "$term" && err COPY-FORBIDDEN "$f contains '$term'"
        done <"$TERMS"
    done
fi
if [ "$LISTING_OK" = 1 ]; then
    for field in displayName shortDescription tagline; do
        value=$(jq -r --arg k "$field" '.[$k] // "" | if type == "string" then . else "" end' "$LISTING")
        for term in mcp plugin connector free pricing "per month" '$'; do
            case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in
            *"$term"*) err COPY-FORBIDDEN "$LISTING $field contains '$term'" ;;
            esac
        done
    done
fi

# ---- openai-review.json -----------------------------------------------------------------------------------
REVIEW_OK=0
if ok "$REVIEW"; then
    REVIEW_OK=1
    REVIEW_ERRORS=$(jq -r '
      def blank: (type != "string") or (gsub("\\s"; "") == "");
      ( if ((.test_cases.positive | type) == "array" and (.test_cases.positive | length) == 5
            and (.test_cases.negative | type) == "array" and (.test_cases.negative | length) == 3) then empty
        else "REVIEW-COUNT\texpected exactly 5 positive and 3 negative test cases, found \((.test_cases.positive // []) | length) and \((.test_cases.negative // []) | length)" end ),
      ( (.test_cases.positive // [])[] | . as $c
        | ( ["description", "prompt", "expected_behavior"][] | select(($c[.] // null) | blank) | "REVIEW-FIELDS\ta positive case lacks a non-empty \(.)" ),
          ( if (($c.tools_triggered | type) != "array") or ($c.tools_triggered | length) == 0 or (($c.tools_triggered | map(blank) | any)) then "REVIEW-FIELDS\ta positive case lacks a non-empty tools_triggered" else empty end ) ),
      ( (.test_cases.negative // [])[] | . as $c
        | ( ["description", "prompt"][] | select(($c[.] // null) | blank) | "REVIEW-FIELDS\ta negative case lacks a non-empty \(.)" ) )
    ' "$REVIEW" 2>&1)
    while IFS="$(printf '\t')" read -r rule detail; do
        [ -n "$rule" ] && err "$rule" "$detail"
    done <<EOF
$REVIEW_ERRORS
EOF
    DEMO=$(jq -r '.demo_recording_url // "" | if type == "string" then . else "" end' "$REVIEW")
    case "$DEMO" in
    https://*) ;;
    *)
        if [ "$ALLOW_MISSING_DEMO" = 1 ]; then
            echo "WARN REVIEW-DEMO: demo_recording_url is empty or not https://; set it before the OpenAI submission" >&2
        else
            err REVIEW-DEMO "demo_recording_url is empty or not https://"
        fi
        ;;
    esac
elif [ ! -f "$REVIEW" ]; then
    err REVIEW-COUNT "$REVIEW is missing"
fi

# ---- secrets ----------------------------------------------------------------------------------------------
while IFS= read -r -d '' f; do
    f=${f#./}
    [ -f "$f" ] || continue
    jq -e . "$f" >/dev/null 2>&1 || continue
    for key in $(jq -r '[.. | objects | keys[]] | unique | map(select(ascii_downcase | . == "test_credentials" or . == "reviewer_instructions" or . == "clientsecret" or . == "password" or . == "token")) | .[]' "$f"); do
        err SECRET-KEY "$(shown "$f") has the forbidden key $key"
    done
done < <(json_files)
if ok "$MCP" && jq -e '[(.mcpServers // {})[] | (.headers // {}) | select(length > 0)] | length > 0' "$MCP" >/dev/null 2>&1; then
    err SECRET-KEY "$MCP has a non-empty headers object"
fi

# ---- tool references --------------------------------------------------------------------------------------
if [ -f "$TOOLS" ]; then
    LC_ALL=C sort -u "$TOOLS" | cmp -s - "$TOOLS" || err TOOLS-REFERENCED "$TOOLS is unsorted or has duplicates"
    REFS=""
    [ -f "$SKILL" ] && REFS=$(grep -oE '`[a-z]+(_[a-z0-9]+)+`' "$SKILL" | tr -d '`')
    [ "$REVIEW_OK" = 1 ] && REFS="$REFS
$(jq -r '[.test_cases.positive[]? | .tools_triggered[]? | strings] | .[]' "$REVIEW")"
    for name in $(printf '%s\n' "$REFS" | LC_ALL=C sort -u); do
        grep -qxF -- "$name" "$TOOLS" || err TOOLS-REFERENCED "$name is not in $TOOLS"
    done
else
    err TOOLS-REFERENCED "$TOOLS is missing"
fi

# ---- manifests --------------------------------------------------------------------------------------------
if ok "$PLUGIN"; then
    jq -e '.name == "bigbooks"' "$PLUGIN" >/dev/null || err MANIFEST-NAME "$PLUGIN name is not bigbooks"
    jq -e '(.version | type) == "string" and (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$PLUGIN" >/dev/null ||
        err MANIFEST-VERSION "$PLUGIN version must be MAJOR.MINOR.PATCH, digits only"
    if [ "$LISTING_OK" = 1 ]; then
        SYNC=$(jq -r --slurpfile l "$LISTING" '
          [ (if .description != $l[0].shortDescription then "description differs from listing shortDescription" else empty end),
            (if .homepage != $l[0].websiteUrl then "homepage differs from listing websiteUrl" else empty end),
            (if .supportUrl != $l[0].supportUrl then "supportUrl differs from the listing" else empty end),
            (if .privacyPolicyUrl != $l[0].privacyPolicyUrl then "privacyPolicyUrl differs from the listing" else empty end),
            (if .termsOfServiceUrl != $l[0].termsOfServiceUrl then "termsOfServiceUrl differs from the listing" else empty end),
            (if .documentationUrl != $l[0].documentationUrl then "documentationUrl differs from the listing" else empty end) ] | .[]' "$PLUGIN")
        while IFS= read -r line; do
            [ -n "$line" ] && err MANIFEST-SYNC "$PLUGIN: $line"
        done <<EOF
$SYNC
EOF
    fi
else
    err MANIFEST-VERSION "$PLUGIN is missing"
fi
if ok "$MARKET"; then
    jq -e '.plugins[0].name == "bigbooks"' "$MARKET" >/dev/null || err MANIFEST-NAME "$MARKET plugin entry name is not bigbooks"
    if [ "$LISTING_OK" = 1 ]; then
        jq -e --slurpfile l "$LISTING" '.plugins[0].description == $l[0].shortDescription' "$MARKET" >/dev/null ||
            err MANIFEST-SYNC "$MARKET plugin entry description differs from listing shortDescription"
    fi
else
    err MANIFEST-NAME "$MARKET is missing"
fi
if ok "$MCP"; then
    jq -e '(.mcpServers | type) == "object" and (.mcpServers | has("bigbooks"))' "$MCP" >/dev/null || err MANIFEST-NAME "$MCP server key is not bigbooks"
    jq -e --arg u "$PROD_URL" '.mcpServers.bigbooks.url == $u' "$MCP" >/dev/null || err MCP-URL "$MCP url must be exactly $PROD_URL"
else
    err MCP-URL "$MCP is missing"
fi

# ---- SKILL.md ---------------------------------------------------------------------------------------------
if [ -f "$SKILL" ]; then
    FRONT=""
    if [ "$(head -n 1 "$SKILL")" = "---" ]; then
        FRONT=$(sed -n '2,/^---$/p' "$SKILL" | sed '$d')
    fi
    DESC=$(printf '%s\n' "$FRONT" | sed -n 's/^description:[[:space:]]*//p' | head -n 1)
    # An unquoted YAML scalar cannot contain ": "; strict parsers (the OpenAI ZIP ships this file) reject it.
    case "$DESC" in
    \"* | \'* | '>'* | '|'*) ;;
    *": "*) err SKILL-FRONTMATTER "$SKILL description is unquoted and contains ': ', which is not valid YAML; quote it" ;;
    esac
    DESC_LEN=$(jq -n --arg d "$DESC" '$d | length')
    if ! printf '%s\n' "$FRONT" | grep -Eq "^name:[[:space:]]*[\"']?bigbooks[\"']?[[:space:]]*$" || [ "$DESC_LEN" -lt 1 ] || [ "$DESC_LEN" -gt 1024 ]; then
        err SKILL-FRONTMATTER "$SKILL needs front matter with name: bigbooks and a description of 1 to 1024 characters"
    fi
    HEADINGS=$(grep -E '^## ' "$SKILL" | sed -e 's/^## //' -e 's/[[:space:]]*$//')
    EXPECTED="Ground rules
What you can do
Month-end review
Budget check
Debt payoff
Compare scenarios
Reconcile an account
Clean up transactions
When a call is refused"
    [ "$HEADINGS" = "$EXPECTED" ] || err SKILL-SECTIONS "$SKILL ## headings must be, in order: Ground rules, What you can do, Month-end review, Budget check, Debt payoff, Compare scenarios, Reconcile an account, Clean up transactions, When a call is refused"
    LINES=$(wc -l <"$SKILL" | tr -d ' ')
    [ "$LINES" -le 300 ] || err SKILL-SECTIONS "$SKILL has $LINES lines, limit 300"
else
    err SKILL-FRONTMATTER "$SKILL is missing"
fi

# ---- icon -------------------------------------------------------------------------------------------------
if [ -f "$ICON" ]; then
    SIG=$(od -An -tx1 -N8 "$ICON" | tr -d ' \n')
    BYTES=$(wc -c <"$ICON" | tr -d ' ')
    if [ "$SIG" != "89504e470d0a1a0a" ]; then
        err ICON "$ICON is not a PNG"
    elif [ "$BYTES" -gt 5242880 ]; then
        err ICON "$ICON is $BYTES bytes, limit 5242880"
    else
        set -- $(od -An -tu1 -j16 -N8 "$ICON")
        W=$(($1 * 16777216 + $2 * 65536 + $3 * 256 + $4))
        H=$(($5 * 16777216 + $6 * 65536 + $7 * 256 + $8))
        if [ "$W" != "$H" ]; then
            err ICON "$ICON is ${W}x${H}, must be square"
        elif [ "$W" -lt 48 ] || [ "$W" -gt 4096 ]; then
            err ICON "$ICON is ${W}x${H}, must be between 48x48 and 4096x4096"
        fi
    fi
else
    err ICON "$ICON is missing"
fi

[ "$FAILED" = 0 ] || exit 1

# ---- assemble the ZIP -------------------------------------------------------------------------------------
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/bigbooks-build.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/skills/bigbooks" "$STAGE/assets"

jq -n --slurpfile p "$PLUGIN" --slurpfile l "$LISTING" --slurpfile r "$REVIEW" '
  $p[0] as $p | $l[0] as $l | $r[0] as $r
  | {
      "$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
      name: $p.name, version: $p.version, description: $p.description, author: $p.author,
      homepage: $p.homepage, repository: $p.repository, license: $p.license, keywords: $p.keywords,
      extensions: {
        "com.openai": {
          interface: {
            displayName: $l.displayName, shortDescription: $l.shortDescription, longDescription: $l.longDescription,
            developerName: $l.developerName, category: $l.openaiCategory, capabilities: $l.capabilities,
            websiteURL: $l.websiteUrl, supportURL: $l.supportUrl, privacyPolicyURL: $l.privacyPolicyUrl,
            termsOfServiceURL: $l.termsOfServiceUrl, defaultPrompt: $l.defaultPrompts, brandColor: $l.brandColor,
            logo: "./assets/icon.png", composerIcon: "./assets/icon.png"
          },
          review: ({test_cases: {positive: $r.test_cases.positive, negative: $r.test_cases.negative}}
                   + (if ($r.demo_recording_url // "" | type == "string" and startswith("https://")) then {demo_recording_url: $r.demo_recording_url} else {} end))
        }
      }
    }' >"$STAGE/plugin.json" || { echo "ERROR JSON: could not generate plugin.json" >&2; exit 1; }

jq -n --arg u "$PROD_URL" '{"$schema": "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json", mcpServers: {bigbooks: {type: "streamable-http", url: $u}}}' >"$STAGE/mcp.json"
cp "$SKILL" "$STAGE/skills/bigbooks/SKILL.md"
cp "$ICON" "$STAGE/assets/icon.png"

export TZ=UTC
touch -t 198001010000 "$STAGE/plugin.json" "$STAGE/mcp.json" "$STAGE/skills/bigbooks/SKILL.md" "$STAGE/assets/icon.png"
mkdir -p "$ROOT/dist"
OUT="$ROOT/dist/bigbooks-openai-$VERSION.zip"
rm -f "$OUT"
(cd "$STAGE" && zip -X -D -q "$OUT" plugin.json mcp.json skills/bigbooks/SKILL.md assets/icon.png) || { echo "ERROR TOOLING: zip failed" >&2; exit 1; }
echo "BUILT dist/bigbooks-openai-$VERSION.zip"
