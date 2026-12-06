#!/usr/bin/env bash
# Check that the public URLs in the listing are live: each must answer 200 to one anonymous GET, with no redirect.
#
#   scripts/check-listing.sh [--listing <path>]      (default listing/listing.json)
#
# One stdout line per check, L1 to L5: "PASS <id> <name>" or "FAIL <id> <name>: <detail>", then "<p> passed, <f> failed".
# Exit 0 when nothing failed, 1 when a check failed, 2 on a usage error (including a listing that is not a JSON object). Redirects are not followed, every request has a
# 20 s timeout and carries no Authorization header and no cookies; a URL's #fragment is not sent.
# Needs bash 3.2+, curl, jq.
set -u

HERE=$(cd "$(dirname "$0")" && pwd -P)

usage() { echo "usage: scripts/check-listing.sh [--listing <path>]" >&2; exit 2; }

# loopback_http URL: true for http://localhost or http://127.0.0.1 (any port, any path).
loopback_http() {
    local h=${1#http://}
    case "$1" in http://*) ;; *) return 1 ;; esac
    h=${h%%/*}
    case "$h" in *@*) return 1 ;; esac
    h=${h%%:*}
    [ "$h" = "localhost" ] || [ "$h" = "127.0.0.1" ]
}

# web_url URL: https://..., or http:// to a loopback host only.
web_url() {
    case "$1" in https://?*) return 0 ;; esac
    loopback_http "$1"
}

LISTING="$HERE/../listing/listing.json"
while [ $# -gt 0 ]; do
    case "$1" in
    --listing)
        [ $# -ge 2 ] || usage
        LISTING=$2
        shift
        ;;
    *) usage ;;
    esac
    shift
done
for tool in curl jq; do
    command -v "$tool" >/dev/null 2>&1 || { echo "check-listing.sh: $tool not found" >&2; exit 2; }
done
[ -f "$LISTING" ] && [ -r "$LISTING" ] || { echo "check-listing.sh: cannot read the listing file $LISTING" >&2; exit 2; }
jq -e 'type == "object"' "$LISTING" >/dev/null 2>&1 || { echo "check-listing.sh: $LISTING is not a JSON object" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/check-listing.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { echo "PASS $1 $2"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1 $2: $3"; FAILED=$((FAILED + 1)); }

# check ID NAME: one GET of the listing's URL for NAME.
check() {
    local id=$1 name=$2 url code location
    url=$(jq -r --arg k "$name" '.[$k] | if type == "string" then . else "" end' "$LISTING")
    if ! web_url "$url"; then
        fail "$id" "$name" "not an https:// URL"
        return
    fi
    url=${url%%#*}
    : >"$WORK/headers"
    code=$(curl -q -sS --connect-timeout 20 --max-time 20 -X GET -D "$WORK/headers" -o /dev/null -w '%{http_code}' "$url" 2>/dev/null) || code=000
    [ -n "$code" ] || code=000
    if [ "$code" = "000" ]; then
        fail "$id" "$name" "not reachable"
    elif [ "$code" = "200" ]; then
        pass "$id" "$name"
    else
        location=$(tr -d '\r' <"$WORK/headers" | sed -n 's/^[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//p' | tail -n 1)
        if [ -n "$location" ]; then
            fail "$id" "$name" "expected 200, got $code (Location: $location)"
        else
            fail "$id" "$name" "expected 200, got $code"
        fi
    fi
}

check L1 websiteUrl
check L2 supportUrl
check L3 privacyPolicyUrl
check L4 termsOfServiceUrl
check L5 documentationUrl

echo "$PASSED passed, $FAILED failed"
[ "$FAILED" = 0 ]
