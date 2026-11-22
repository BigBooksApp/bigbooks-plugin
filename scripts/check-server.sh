#!/usr/bin/env bash
# Contract check of a live BigBooks MCP server: does it still meet what the directories' clients need?
#
#   scripts/check-server.sh <mcp-url> [--expect-openai-challenge] [--token-file <path>]
#
# One stdout line per check: "PASS <id> <name>", "FAIL <id> <name>: <detail>" or "SKIP <id> <name>: <reason>", then
# "<p> passed, <f> failed, <s> skipped". Exit 0 when nothing failed, 1 when a check failed, 2 on a usage error.
# Every request has a 20 s timeout. The token (--token-file) is sent to <mcp-url> only and is never printed.
# Needs bash 3.2+, curl, jq.
set -u

HERE=$(cd "$(dirname "$0")" && pwd -P)
TOOLS_FILE="$HERE/../listing/tools-referenced.txt"

usage() { echo "usage: scripts/check-server.sh <mcp-url> [--expect-openai-challenge] [--token-file <path>]" >&2; exit 2; }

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

MCP_URL=""
EXPECT_CHALLENGE=0
TOKEN_FILE=""
while [ $# -gt 0 ]; do
    case "$1" in
    --expect-openai-challenge) EXPECT_CHALLENGE=1 ;;
    --token-file)
        [ $# -ge 2 ] || usage
        TOKEN_FILE=$2
        shift
        ;;
    -*) usage ;;
    *)
        [ -z "$MCP_URL" ] || usage
        MCP_URL=$1
        ;;
    esac
    shift
done
[ -n "$MCP_URL" ] || usage
web_url "$MCP_URL" || { echo "check-server.sh: <mcp-url> must be https:// (http:// only for localhost or 127.0.0.1)" >&2; exit 2; }
if [ -n "$TOKEN_FILE" ]; then
    [ -f "$TOKEN_FILE" ] && [ -r "$TOKEN_FILE" ] || { echo "check-server.sh: cannot read the token file" >&2; exit 2; }
fi
for tool in curl jq; do
    command -v "$tool" >/dev/null 2>&1 || { echo "check-server.sh: $tool not found" >&2; exit 2; }
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/bigbooks-check.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
SKIPPED=0
pass() { echo "PASS $1 $2"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1 $2: $3"; FAILED=$((FAILED + 1)); }
skip() { echo "SKIP $1 $2: $3"; SKIPPED=$((SKIPPED + 1)); }
dep() { fail "$1" "$2" "not reachable: depends on $3"; }

CODE=000
HDRS="$WORK/headers"
BODY="$WORK/body"

# request METHOD URL [CURL ARGS...]: sets CODE (000 when the request failed or timed out), $HDRS and $BODY.
request() {
    local method=$1 url=$2
    shift 2
    : >"$HDRS"
    : >"$BODY"
    CODE=$(curl -sS --connect-timeout 20 --max-time 20 -X "$method" -D "$HDRS" -o "$BODY" -w '%{http_code}' "$@" "$url" 2>"$WORK/curl.err") || CODE=000
    [ -n "$CODE" ] || CODE=000
}

jsonrpc_post() { # URL JSON-BODY [extra curl args]
    local url=$1 body=$2
    shift 2
    request POST "$url" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' --data "$body" "$@"
}

# message_json: the JSON-RPC message in $BODY, whether it came as application/json or as an SSE stream (last data: line).
message_json() {
    if grep -qi '^content-type:[[:space:]]*text/event-stream' "$HDRS"; then
        grep '^data:' "$BODY" | tail -n 1 | sed -e 's/^data:[[:space:]]*//' -e 's/[[:space:]]*$//'
    else
        cat "$BODY"
    fi
}

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"bigbooks-contract-check","version":"1.0.0"}}}'

# ---- C1, C2 -----------------------------------------------------------------------------------------------
C1_OK=0
jsonrpc_post "$MCP_URL" "$INIT"
case "$CODE" in
401) pass C1 unauthenticated-401; C1_OK=1 ;;
000) fail C1 unauthenticated-401 "not reachable: $(tr '\n' ' ' <"$WORK/curl.err" | head -c 160)" ;;
*) fail C1 unauthenticated-401 "expected 401, got $CODE" ;;
esac

RM_URL=""
if [ "$C1_OK" = 1 ]; then
    CHALLENGE=$(tr -d '\r' <"$HDRS" | grep -i '^www-authenticate:' | head -n 1)
    RM_URL=$(printf '%s' "$CHALLENGE" | sed -n 's/.*resource_metadata="\([^"]*\)".*/\1/p')
    if ! printf '%s' "$CHALLENGE" | grep -Eqi '^www-authenticate:[[:space:]]*Bearer([[:space:]]|$)'; then
        fail C2 resource-metadata-header "the 401 has no Bearer WWW-Authenticate challenge"
        RM_URL=""
    elif [ -z "$RM_URL" ]; then
        fail C2 resource-metadata-header "the Bearer challenge has no resource_metadata parameter"
    elif ! web_url "$RM_URL"; then
        fail C2 resource-metadata-header "resource_metadata is not an https:// URL"
        RM_URL=""
    else
        pass C2 resource-metadata-header
    fi
else
    dep C2 resource-metadata-header C1
fi

# ---- C3 to C5: the protected-resource document ------------------------------------------------------------
DOC_OK=0
DOC="$WORK/prm.json"
if [ -n "$RM_URL" ]; then
    request GET "$RM_URL" -H 'Accept: application/json'
    if [ "$CODE" = 200 ] && jq -e 'type == "object"' "$BODY" >/dev/null 2>&1; then
        cp "$BODY" "$DOC"
        DOC_OK=1
        if jq -e --arg u "$MCP_URL" '.resource == $u' "$DOC" >/dev/null; then
            pass C3 resource-matches
        else
            fail C3 resource-matches "resource is $(jq -c '.resource' "$DOC") but the server URL is $MCP_URL"
        fi
    elif [ "$CODE" = 000 ]; then
        fail C3 resource-matches "not reachable: GET of the resource_metadata URL failed or timed out"
    else
        fail C3 resource-matches "GET of the resource_metadata URL returned $CODE or a body that is not a JSON object"
    fi
else
    dep C3 resource-matches C2
fi

AS_URL=""
if [ "$DOC_OK" = 1 ]; then
    if jq -e '(.authorization_servers | type) == "array" and (.authorization_servers | length) > 0 and (.authorization_servers | all(type == "string"))' "$DOC" >/dev/null; then
        bad=0
        for s in $(jq -r '.authorization_servers[]' "$DOC"); do web_url "$s" || bad=1; done
        if [ "$bad" = 1 ]; then
            fail C4 authorization-servers "an authorization server is not an https:// URL"
        else
            pass C4 authorization-servers
            AS_URL=$(jq -r '.authorization_servers[0]' "$DOC")
        fi
    else
        fail C4 authorization-servers "authorization_servers is absent or not a non-empty array of strings"
    fi
    if jq -e '(.scopes_supported | type) == "array" and (.scopes_supported | length) > 0' "$DOC" >/dev/null; then
        pass C5 scopes-supported
    else
        fail C5 scopes-supported "scopes_supported is absent or empty"
    fi
else
    dep C4 authorization-servers C3
    dep C5 scopes-supported C3
fi

# ---- C6 to C11: the authorization server's metadata -------------------------------------------------------
AS_DOC_OK=0
AS_DOC="$WORK/as.json"
if [ -n "$AS_URL" ]; then
    request GET "${AS_URL%/}/.well-known/oauth-authorization-server" -H 'Accept: application/json'
    if [ "$CODE" = 200 ] && jq -e 'type == "object"' "$BODY" >/dev/null 2>&1; then
        cp "$BODY" "$AS_DOC"
        AS_DOC_OK=1
        if jq -e --arg a "$AS_URL" '.issuer == $a' "$AS_DOC" >/dev/null; then
            pass C6 as-metadata
        else
            fail C6 as-metadata "issuer is $(jq -c '.issuer' "$AS_DOC") but the authorization server is $AS_URL"
        fi
    else
        fail C6 as-metadata "not reachable: GET of the metadata returned $CODE or a body that is not a JSON object"
    fi
else
    dep C6 as-metadata C4
fi

# as_check ID NAME FILTER DETAIL
as_check() {
    if [ "$AS_DOC_OK" != 1 ]; then
        dep "$1" "$2" C6
    elif jq -e "$3" "$AS_DOC" >/dev/null 2>&1; then
        pass "$1" "$2"
    else
        fail "$1" "$2" "$4"
    fi
}
as_check C7 as-pkce-s256 '(.code_challenge_methods_supported // []) | index("S256") != null' "code_challenge_methods_supported lacks S256"
as_check C8 as-public-clients '(.token_endpoint_auth_methods_supported // []) | index("none") != null' "token_endpoint_auth_methods_supported lacks none"
as_check C9 as-cimd '.client_id_metadata_document_supported == true' "client_id_metadata_document_supported is not true"
as_check C10 as-iss-parameter '.authorization_response_iss_parameter_supported == true' "authorization_response_iss_parameter_supported is not true"
as_check C11 as-no-mtls-binding '(.tls_client_certificate_bound_access_tokens // false) == false' "tls_client_certificate_bound_access_tokens is true"

# ---- C12: OpenAI domain-verification challenge ------------------------------------------------------------
if [ "$EXPECT_CHALLENGE" = 1 ]; then
    if [ -z "$RM_URL" ]; then
        dep C12 openai-challenge C2
    else
        request GET "${RM_URL%%/.well-known/*}/.well-known/openai-apps-challenge"
        if [ "$CODE" = 200 ] && [ -n "$(tr -d '[:space:]' <"$BODY")" ]; then
            pass C12 openai-challenge
        else
            fail C12 openai-challenge "GET <prefix>/.well-known/openai-apps-challenge returned $CODE with $(wc -c <"$BODY" | tr -d ' ') body bytes"
        fi
    fi
else
    skip C12 openai-challenge "run with --expect-openai-challenge"
fi

# ---- C13: an authenticated session lists every tool the plugin names -------------------------------------
if [ -n "$TOKEN_FILE" ]; then
    printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' <"$TOKEN_FILE")" >"$WORK/auth-header"
    C13=""
    jsonrpc_post "$MCP_URL" "$INIT" -H "@$WORK/auth-header"
    if [ "$CODE" != 200 ]; then
        C13="initialize returned $CODE"
    else
        SESSION=$(tr -d '\r' <"$HDRS" | grep -i '^mcp-session-id:' | head -n 1 | sed 's/^[^:]*:[[:space:]]*//')
        set --
        set -- -H "MCP-Protocol-Version: 2025-06-18"
        [ -n "$SESSION" ] && set -- "$@" -H "Mcp-Session-Id: $SESSION"
        jsonrpc_post "$MCP_URL" '{"jsonrpc":"2.0","method":"notifications/initialized"}' -H "@$WORK/auth-header" "$@"
        NAMES="$WORK/names"
        : >"$NAMES"
        CURSOR=""
        PAGES=0
        while [ -z "$C13" ]; do
            PAGES=$((PAGES + 1))
            if [ -n "$CURSOR" ]; then
                REQ=$(jq -cn --arg c "$CURSOR" --argjson id $((PAGES + 1)) '{jsonrpc: "2.0", id: $id, method: "tools/list", params: {cursor: $c}}')
            else
                REQ='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
            fi
            jsonrpc_post "$MCP_URL" "$REQ" -H "@$WORK/auth-header" "$@"
            if [ "$CODE" != 200 ]; then
                C13="tools/list returned $CODE"
                break
            fi
            message_json >"$WORK/page.json"
            if ! jq -e '.result.tools | type == "array"' "$WORK/page.json" >/dev/null 2>&1; then
                C13="tools/list returned no result.tools"
                break
            fi
            jq -r '.result.tools[].name' "$WORK/page.json" >>"$NAMES"
            CURSOR=$(jq -r '.result.nextCursor // empty' "$WORK/page.json")
            [ -n "$CURSOR" ] || break
            [ "$PAGES" -lt 100 ] || { C13="tools/list did not end after 100 pages"; break; }
        done
        if [ -z "$C13" ]; then
            MISSING=""
            while IFS= read -r name || [ -n "$name" ]; do
                [ -n "$name" ] || continue
                grep -qxF -- "$name" "$NAMES" || MISSING="$MISSING $name"
            done <"$TOOLS_FILE"
            [ -z "$MISSING" ] || C13="the server does not list:$MISSING"
        fi
    fi
    if [ -z "$C13" ]; then pass C13 tools-referenced; else fail C13 tools-referenced "$C13"; fi
else
    skip C13 tools-referenced "run with --token-file"
fi

echo "$PASSED passed, $FAILED failed, $SKIPPED skipped"
[ "$FAILED" = 0 ]
