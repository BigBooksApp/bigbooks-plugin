#!/usr/bin/env bash
# Acceptance tests for the BigBooks plugin package (spec: "AI directory listing", issue #409), AC-1 to AC-38,
# plus a few A8-* checks of build.sh rules the spec's rule table defines but no AC exercises, and the second
# spec's criteria (2026-12-05, "Directory listing, pre-submission fixes") as S2-AC-<n>, and the third spec's
# (2026-12-06, "Workflow-only plugin skill and routing guidance on the server", big-books#760) AC-14 to AC-29 as
# S3-AC-<n>. Since the second spec the plugin lives in plugins/bigbooks/ and the first spec's tests read it there.
#
# Some S2 tests compare with the published root commit 30033bb, and some S3 tests with 2f9bea1, so the clone must
# have both (not shallow). The third spec moved SKILL.md off its SHA-256 pin and the suite off version 1.0.0: it
# passes at any valid plugin.json version (S3-AC-25).
#
#   tests/run.sh                  run every test
#   tests/run.sh AC-10 AC-31      run only the named tests
#
# Offline: nothing here contacts a host other than 127.0.0.1 (tests/stub_server.py). Needs bash 3.2+, jq,
# zip/unzip, git, curl (for check-server.sh), shasum or sha256sum, and python3 (stdlib only).
#
# Each test prints "ok <id> <title>" or "not ok <id> <title>" with "#" detail lines; the run exits 1 when
# any test failed, 2 when a tool the tests need is missing.
#
# "A pristine copy" (spec, Acceptance criteria) is a temporary git repository holding the plugin checkout's
# tracked files plus its untracked, non-ignored ones (so work not yet committed is tested too; on a clean
# checkout, as in CI, that is exactly the committed tree), committed once on branch main.

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd -P)
TESTS_DIR="$REPO/tests"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/bigbooks-plugin-tests.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)

PROD_MCP_URL="https://api.bigbooks.app/v1/mcp/message"
STAGING_MCP_URL="https://staging.bigbooks.app/api/v1/mcp/message"
ICON_SHA256="82c452e9b27819afad8636f579a802941b17e93adcc33f7d197463462769cf73"
LICENSE_SHA256="96187573fb306ac8dce56e9c6dedfd9fac5ee72341e66a0d8bb2e5d3a1714fb1"
# The listing's support URL (second spec, W1) and the dead one it replaced.
SUPPORT_URL="https://github.com/BigBooksApp/bigbooks-plugin/issues"
OLD_SUPPORT_URL="https://www.bigbooks.app/support"
# The tree the second spec was written against: the published 1.0.0 root commit.
BASE_COMMIT=30033bb
STUB_SESSION_ID="stub-session-5d1c"
# Split so this file never contains the literal strings AC-8 scans every tracked file for.
PEM_MARKER='-----BEG''IN'
JWT_BEARER='Bearer e''y'

# The third spec's B2 (28 names after big-books #816, LC_ALL=C order); the first spec's A.5 had 19 of them.
REFERENCED_TOOLS="autofill_budgets
check_transfer_pairs
compare_scenarios
find_duplicate_journals
find_unusual_journals
get_account_balances
get_acting_party
get_balance_sheet
get_budget_performance
get_cash_forecast
get_income_statement
get_month_end_projection
get_party_members
get_pending_entries
get_statistics
get_upcoming_bills
link_bank_transaction
list_scenarios
merge_journals
plan_debt_payoff
reconcile_bank_account
reconcile_investment_account
repair_transfer_pairs
run_scenario
save_category_budget
search_accounts
search_journals
set_acting_party"

# The plugin folder (second spec, W3): everything a Claude install ships lives under plugins/bigbooks/.
PLUGIN_DIR=plugins/bigbooks
P_PLUGIN=$PLUGIN_DIR/.claude-plugin/plugin.json
P_MCP=$PLUGIN_DIR/.mcp.json
P_SKILL=$PLUGIN_DIR/skills/bigbooks/SKILL.md
P_ICON=$PLUGIN_DIR/assets/icon.png
P_README=$PLUGIN_DIR/README.md
P_LICENSE=$PLUGIN_DIR/LICENSE

# Files every build test needs in its pristine copy.
BUILD_INPUTS="$P_PLUGIN .claude-plugin/marketplace.json $P_MCP listing/listing.json
listing/openai-review.json listing/tools-referenced.txt listing/forbidden-terms.txt $P_SKILL
$P_ICON $P_README $P_LICENSE README.md LICENSE scripts/build.sh"

for tool in jq zip unzip git python3 curl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "tests/run.sh: $tool not found" >&2; exit 2; }
done

cleanup() { rm -rf "$TMPROOT"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- assertion plumbing (each test runs in its own subshell with its own $T) ------------------------------

FAILS=0
fail() { echo "# $*"; FAILS=$((FAILS + 1)); }

sha256() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1; else sha256sum "$1" | cut -d' ' -f1; fi
}

# chars N: a string of N "a" characters (N code points).
chars() { printf "%$1s" '' | tr ' ' a; }

# has_line FILE PREFIX [SUBSTRING...]: true when a line starts with PREFIX and contains every SUBSTRING.
has_line() {
    local file=$1 prefix=$2 line s ok
    shift 2
    [ -f "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in "$prefix"*) ;; *) continue ;; esac
        ok=1
        for s in "$@"; do case "$line" in *"$s"*) ;; *) ok=0 ;; esac; done
        [ "$ok" = 1 ] && return 0
    done <"$file"
    return 1
}

count_prefix() { grep -c "^$2" "$1" 2>/dev/null || true; }

snippet() { [ -f "$1" ] && head -c 600 "$1" | tr '\n' '|'; }

# jqe FILE FILTER [JQ ARGS...]: edit a JSON file in place.
jqe() {
    local f=$1 flt=$2
    shift 2
    if jq "$@" "$flt" "$f" >"$f.tmp" 2>"$T/jq.err"; then
        mv "$f.tmp" "$f"
    else
        rm -f "$f.tmp"
        fail "setup: jq edit of ${f#$T/} failed: $(snippet "$T/jq.err")"
        return 1
    fi
}

# jtrue FILE FILTER [JQ ARGS...]: true when the filter yields true.
jtrue() {
    local f=$1 flt=$2
    shift 2
    [ "$(jq "$@" "$flt" "$f" 2>/dev/null)" = "true" ]
}

# expect_json FILE LABEL FILTER [JQ ARGS...]
expect_json() {
    local f=$1 label=$2 flt=$3
    shift 3
    jtrue "$f" "$flt" "$@" || fail "$label (jq: $flt; got: $(jq -c "$@" "${flt%%==*}" "$f" 2>&1 | head -c 300))"
}

require_files() {
    local d=$1 f missing=""
    shift
    for f in $*; do [ -e "$d/$f" ] || missing="$missing $f"; done
    if [ -n "$missing" ]; then
        fail "not implemented yet, missing:$missing"
        return 1
    fi
}

# make_copy NAME: a pristine copy at $T/NAME (sets COPY).
make_copy() {
    local d="$T/$1" f
    mkdir -p "$d"
    (cd "$REPO" && git ls-files -co --exclude-standard -z) >"$T/.files-$1"
    while IFS= read -r -d '' f; do
        [ -f "$REPO/$f" ] || continue
        mkdir -p "$d/$(dirname "$f")"
        cp -p "$REPO/$f" "$d/$f"
    done <"$T/.files-$1"
    (
        cd "$d" &&
            git init -q -b main &&
            git config user.name "Plugin Tests" &&
            git config user.email "tests@example.invalid" &&
            git config commit.gpgsign false &&
            git config tag.gpgSign false &&
            git add -A &&
            git commit -q -m pristine
    ) >"$T/.git-$1.log" 2>&1 || fail "setup: could not commit the pristine copy: $(snippet "$T/.git-$1.log")"
    COPY="$d"
}

# fresh NAME: a pristine copy that has every build input (sets COPY; false when the plugin is not there yet).
fresh() {
    make_copy "$1"
    require_files "$COPY" "$BUILD_INPUTS"
}

# commit_copy DIR LABEL: commit everything in the copy, so a test sees the tracked state as well as the untracked one.
commit_copy() {
    (cd "$1" && git add -A && git commit -q -m "$2") >"$1.commit.log" 2>&1 ||
        { fail "setup: could not commit $2 in the copy: $(snippet "$1.commit.log")"; return 1; }
}

# build DIR [ARGS...]: run DIR/scripts/build.sh from a directory outside the copy.
build() {
    local d=$1
    shift
    BUILD_DIR=$d
    BUILD_OUT="$d.build.out"
    BUILD_ERR="$d.build.err"
    (cd "$T" && "$d/scripts/build.sh" "$@") >"$BUILD_OUT" 2>"$BUILD_ERR"
    BUILD_RC=$?
}

# The checkout's own version: the first release is 1.0.0, later commits and releases move it.
VERSION=$(jq -r '.version // empty' "$REPO/$P_PLUGIN" 2>/dev/null)

zip_of() { echo "$1/dist/bigbooks-openai-$2.zip"; }

# blank_demo DIR: the copy's demo_recording_url emptied (the state before the owner records the video).
blank_demo() { jqe "$1/listing/openai-review.json" '.demo_recording_url = ""'; }

expect_no_zip() {
    local z
    for z in "$1"/dist/*.zip; do
        [ -e "$z" ] && fail "$2: expected no ZIP in dist/, found ${z#$1/}"
    done
}

expect_build_ok() {
    [ "$BUILD_RC" = 0 ] || fail "$1: expected exit 0, got $BUILD_RC (stderr: $(snippet "$BUILD_ERR"))"
}

# expect_build_error LABEL RULE [SUBSTRING...]: exit 1, an "ERROR RULE:" line naming each substring, no ZIP.
expect_build_error() {
    local label=$1 rule=$2
    shift 2
    [ "$BUILD_RC" = 1 ] || fail "$label: expected exit 1, got $BUILD_RC"
    has_line "$BUILD_ERR" "ERROR $rule:" "$@" ||
        fail "$label: no stderr line starting 'ERROR $rule:' containing [$*] (stderr: $(snippet "$BUILD_ERR"))"
    expect_no_zip "$BUILD_DIR" "$label"
}

# set_short DIR TEXT: shortDescription and the manifests' description, kept in sync.
set_short() {
    jqe "$1/listing/listing.json" '.shortDescription = $s' --arg s "$2"
    jqe "$1/$P_PLUGIN" '.description = $s' --arg s "$2"
    jqe "$1/.claude-plugin/marketplace.json" '.plugins[0].description = $s' --arg s "$2"
}

# ---- stub server and check-server.sh -----------------------------------------------------------------

STUB_PID=""
STUB_N=0

start_stub() {
    STUB_N=$((STUB_N + 1))
    STUB_DIR="$T/stub$STUB_N"
    mkdir -p "$STUB_DIR"
    STUB_LOG="$STUB_DIR/requests.jsonl"
    python3 "$TESTS_DIR/stub_server.py" --mode "$1" --port-file "$STUB_DIR/port" --log "$STUB_LOG" \
        >"$STUB_DIR/stub.out" 2>&1 &
    STUB_PID=$!
    local i=0
    while [ ! -s "$STUB_DIR/port" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    STUB_PORT=$(cat "$STUB_DIR/port" 2>/dev/null)
    if [ -z "$STUB_PORT" ]; then
        fail "setup: stub did not start: $(snippet "$STUB_DIR/stub.out")"
        return 1
    fi
    STUB_BASE="http://127.0.0.1:$STUB_PORT"
    STUB_URL="$STUB_BASE/v1/mcp/message"
}

stop_stub() {
    if [ -n "$STUB_PID" ]; then
        kill "$STUB_PID" 2>/dev/null
        wait "$STUB_PID" 2>/dev/null
        STUB_PID=""
    fi
}

stub_requests() { if [ -s "$STUB_LOG" ]; then wc -l <"$STUB_LOG" | tr -d ' '; else echo 0; fi; }

# with_timeout SECONDS CMD...: run CMD, killing it after SECONDS (macOS has no timeout(1)).
with_timeout() {
    local secs=$1 pid w rc
    shift
    "$@" &
    pid=$!
    (sleep "$secs" && kill -9 "$pid") >/dev/null 2>&1 &
    w=$!
    wait "$pid"
    rc=$?
    kill "$w" 2>/dev/null
    wait "$w" 2>/dev/null
    return $rc
}

# check_server ARGS...: run the repo's scripts/check-server.sh (or $CHECK_SCRIPT, a copy's). Any non-loopback
# plain-http request is sent to the stub as a proxy, so it is recorded (and never leaves the machine).
check_server() {
    CHECK_OUT="$T/check.out"
    CHECK_ERR="$T/check.err"
    local start proxy="http://127.0.0.1:${STUB_PORT:-9}"
    start=$(date +%s)
    http_proxy=$proxy HTTP_PROXY=$proxy https_proxy=$proxy HTTPS_PROXY=$proxy no_proxy=127.0.0.1,localhost \
        NO_PROXY=127.0.0.1,localhost with_timeout 60 "${CHECK_SCRIPT:-$REPO/scripts/check-server.sh}" "$@" >"$CHECK_OUT" 2>"$CHECK_ERR"
    CHECK_RC=$?
    CHECK_SECS=$(($(date +%s) - start))
}

check_name() {
    case "$1" in
    C1) echo unauthenticated-401 ;; C2) echo resource-metadata-header ;; C3) echo resource-matches ;;
    C4) echo authorization-servers ;; C5) echo scopes-supported ;; C6) echo as-metadata ;;
    C7) echo as-pkce-s256 ;; C8) echo as-public-clients ;; C9) echo as-cimd ;; C10) echo as-iss-parameter ;;
    C11) echo as-no-mtls-binding ;; C12) echo openai-challenge ;; C13) echo tools-referenced ;;
    esac
}

status_lines_for() { grep -E "^(PASS|FAIL|SKIP) $1( |:|\$)" "$CHECK_OUT" 2>/dev/null; }

# expect_status ID STATUS [SUBSTRING]: exactly one line for ID, of the given status, naming the check.
expect_status() {
    local id=$1 want=$2 lines n name
    lines=$(status_lines_for "$id")
    n=$(printf '%s' "$lines" | grep -c . || true)
    if [ "$n" != 1 ]; then
        fail "expected one status line for $id, found $n (stdout: $(snippet "$CHECK_OUT") stderr: $(snippet "$CHECK_ERR"))"
        return
    fi
    name=$(check_name "$id")
    case "$want" in
    PASS) [ "$lines" = "PASS $id $name" ] || fail "expected 'PASS $id $name', got: $lines" ;;
    *) case "$lines" in "$want $id $name: "*) ;; *) fail "expected '$want $id $name: <detail>', got: $lines" ;; esac ;;
    esac
    if [ $# -ge 3 ]; then
        case "$lines" in *"$3"*) ;; *) fail "expected the $id line to contain '$3', got: $lines" ;; esac
    fi
}

expect_check_rc() {
    [ "$CHECK_RC" = "$1" ] || fail "$2: expected exit $1, got $CHECK_RC (stdout: $(snippet "$CHECK_OUT") stderr: $(snippet "$CHECK_ERR"))"
}

last_check_line() { tail -n 1 "$CHECK_OUT" 2>/dev/null; }

expect_last_line() {
    [ "$(last_check_line)" = "$1" ] || fail "$2: expected last line '$1', got '$(last_check_line)'"
}

expect_last_line_ends() {
    case "$(last_check_line)" in *"$1") ;; *) fail "$2: expected last line ending '$1', got '$(last_check_line)'" ;; esac
}

expect_no_token_printed() {
    if grep -q "tok-123" "$CHECK_OUT" "$CHECK_ERR" 2>/dev/null; then fail "$1: the token appears in the script's output"; fi
}

need_check_server() {
    [ -x "$REPO/scripts/check-server.sh" ] || { fail "not implemented yet, missing: scripts/check-server.sh (executable)"; return 1; }
}

# ---- AC-1 to AC-9: static content --------------------------------------------------------------------

ac_1() {
    local f="$REPO/$P_PLUGIN"
    require_files "$REPO" "$P_PLUGIN" || return
    jq -e . "$f" >/dev/null 2>&1 || { fail "plugin.json does not parse"; return; }
    expect_json "$f" "name" '.name == "bigbooks"'
    expect_json "$f" "displayName" '.displayName == "BigBooks"'
    expect_json "$f" "version is MAJOR.MINOR.PATCH" '(.version | type) == "string" and (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))'
    expect_json "$f" "icon" '.icon == "./assets/icon.png"'
    expect_json "$f" "privacyPolicyUrl" '.privacyPolicyUrl == "https://www.bigbooks.app/privacy"'
    expect_json "$f" "termsOfServiceUrl" '.termsOfServiceUrl == "https://www.bigbooks.app/terms"'
    expect_json "$f" "supportUrl (second spec W1)" '.supportUrl == $u' --arg u "$SUPPORT_URL"
    expect_json "$f" "repository" '.repository == "https://github.com/BigBooksApp/bigbooks-plugin"'
}

ac_2() {
    local f="$REPO/.claude-plugin/marketplace.json" k
    require_files "$REPO" .claude-plugin/marketplace.json || return
    jq -e . "$f" >/dev/null 2>&1 || { fail "marketplace.json does not parse"; return; }
    expect_json "$f" "name" '.name == "bigbooks"'
    expect_json "$f" "owner.name non-empty" '(.owner.name | type) == "string" and (.owner.name | length) > 0'
    expect_json "$f" "exactly one plugin entry" '(.plugins | type) == "array" and (.plugins | length) == 1'
    expect_json "$f" "entry name" '.plugins[0].name == "bigbooks"'
    expect_json "$f" "entry source (second spec W3)" '.plugins[0].source == "./plugins/bigbooks"'
    for k in version icon documentationUrl supportUrl privacyPolicyUrl termsOfServiceUrl; do
        jtrue "$f" '.plugins[0] | has($k) | not' --arg k "$k" || fail "the marketplace entry must not have '$k'"
    done
}

ac_3() {
    local f="$REPO/$P_MCP"
    require_files "$REPO" "$P_MCP" || return
    jtrue "$f" '. == {"mcpServers":{"bigbooks":{"type":"http","url":$u}}}' --arg u "$PROD_MCP_URL" ||
        fail ".mcp.json is $(jq -c . "$f" 2>&1 | head -c 300)"
}

ac_4() {
    require_files "$REPO" "$P_ICON" || return
    [ "$(sha256 "$REPO/$P_ICON")" = "$ICON_SHA256" ] || fail "assets/icon.png SHA-256 is $(sha256 "$REPO/$P_ICON")"
}

ac_5() {
    require_files "$REPO" listing/tools-referenced.txt || return
    printf '%s\n' "$REFERENCED_TOOLS" >"$T/expected.txt"
    cmp -s "$T/expected.txt" "$REPO/listing/tools-referenced.txt" ||
        fail "listing/tools-referenced.txt differs from A.5: $(diff "$T/expected.txt" "$REPO/listing/tools-referenced.txt" | head -c 400 | tr '\n' '|')"
}

ac_6() {
    local f="$REPO/$P_SKILL" headings expected name
    require_files "$REPO" "$P_SKILL" || return
    [ "$(head -n 1 "$f")" = "---" ] || fail "SKILL.md does not start with YAML front matter (---)"
    sed -n '2,/^---$/p' "$f" | grep -Eq "^name:[[:space:]]*[\"']?bigbooks[\"']?[[:space:]]*$" ||
        fail "front matter lacks 'name: bigbooks'"
    headings=$(grep -E '^## ' "$f" | sed -e 's/^## //' -e 's/[[:space:]]*$//')
    # The third spec's B1: nine sections, three of them new.
    expected="Ground rules
Month-end review
Budget check
Build a budget
Debt payoff
Compare scenarios
Reconcile an account
Clean up duplicates
When a call is refused"
    [ "$headings" = "$expected" ] || fail "## headings are: $(printf '%s' "$headings" | tr '\n' '|')"
    for name in get_acting_party set_acting_party get_party_members get_month_end_projection get_budget_performance \
        plan_debt_payoff compare_scenarios; do
        grep -qF "\`$name\`" "$f" || fail "SKILL.md lacks \`$name\`"
    done
}

# Files in the checkout (tracked plus untracked, non-ignored), one per line.
repo_files() { (cd "$REPO" && git -c core.quotePath=false ls-files -co --exclude-standard); }

shipped_files_present() {
    local files=$1 f missing=""
    for f in "$P_PLUGIN" listing/listing.json "$P_SKILL" "$P_README" README.md; do
        printf '%s\n' "$files" | grep -qx "$f" || missing="$missing $f"
    done
    [ -z "$missing" ] || { fail "not implemented yet, the checkout lacks:$missing"; return 1; }
}

ac_7() {
    local files f
    files=$(repo_files)
    shipped_files_present "$files" || return
    while IFS= read -r f; do
        case "$f" in listing/forbidden-terms.txt | tests/*) continue ;; esac
        [ -f "$REPO/$f" ] || continue
        if grep -Iqi -E 'alias|pseudonym|anonymiz' "$REPO/$f"; then
            fail "$f contains a forbidden term: $(grep -Ini -E 'alias|pseudonym|anonymiz' "$REPO/$f" | head -n 3 | tr '\n' '|')"
        fi
    done <<EOF
$files
EOF
}

ac_8() {
    local files f
    files=$(repo_files)
    shipped_files_present "$files" || return
    while IFS= read -r f; do
        [ -f "$REPO/$f" ] || continue
        grep -Iq -F -e "$PEM_MARKER" -e "$JWT_BEARER" "$REPO/$f" && fail "$f contains a PEM block or a bearer JWT"
        grep -Iqi -E '"(password|secret)"[[:space:]]*:[[:space:]]*"[^"]' "$REPO/$f" && fail "$f has a password/secret key with a value"
    done <<EOF
$files
EOF
}

ac_9() {
    local f="$REPO/listing/listing.json"
    require_files "$REPO" listing/listing.json || return
    jq -e . "$f" >/dev/null 2>&1 || { fail "listing.json does not parse"; return; }
    expect_json "$f" "slug" '.slug == "bigbooks"'
    expect_json "$f" "displayName" '.displayName == "BigBooks"'
    expect_json "$f" "shortDescription of 1 to 30 code points" '(.shortDescription | type) == "string" and (.shortDescription | length) <= 30'
    expect_json "$f" "privacyPolicyUrl" '.privacyPolicyUrl == "https://www.bigbooks.app/privacy"'
    expect_json "$f" "termsOfServiceUrl" '.termsOfServiceUrl == "https://www.bigbooks.app/terms"'
    expect_json "$f" "supportUrl (second spec W1)" '.supportUrl == $u' --arg u "$SUPPORT_URL"
    expect_json "$f" "websiteUrl" '.websiteUrl == "https://www.bigbooks.app"'
    # Not in AC-9's text: the owner's decision at approval (updated 2026-11-22) fixes the support email.
    expect_json "$f" "supportEmail (Decisions at approval)" '.supportEmail == "bigbooks@bigbooks.app"'
}

# ---- AC-10 to AC-30: build.sh ------------------------------------------------------------------------

ac_10() {
    local zip entries
    fresh p || return
    blank_demo "$COPY"
    build "$COPY" --allow-missing-demo
    expect_build_ok "pristine build"
    [ "$(tail -n 1 "$BUILD_OUT")" = "BUILT dist/bigbooks-openai-$VERSION.zip" ] ||
        fail "last stdout line is '$(tail -n 1 "$BUILD_OUT")'"
    [ "$(count_prefix "$BUILD_ERR" 'WARN REVIEW-DEMO:')" = 1 ] ||
        fail "expected exactly one 'WARN REVIEW-DEMO:' stderr line (stderr: $(snippet "$BUILD_ERR"))"
    [ "$(count_prefix "$BUILD_ERR" 'ERROR')" = 0 ] || fail "stderr has ERROR lines: $(snippet "$BUILD_ERR")"
    zip=$(zip_of "$COPY" "$VERSION")
    [ -f "$zip" ] || { fail "no $zip"; return; }
    entries=$(unzip -Z1 "$zip" | LC_ALL=C sort | tr '\n' ' ')
    [ "$entries" = "assets/icon.png mcp.json plugin.json skills/bigbooks/SKILL.md " ] ||
        fail "ZIP entries are: $entries"
}

ac_11() {
    local zip p="$T/zip-plugin.json" k
    fresh p || return
    blank_demo "$COPY"
    build "$COPY" --allow-missing-demo
    expect_build_ok "pristine build"
    zip=$(zip_of "$COPY" "$VERSION")
    unzip -p "$zip" plugin.json >"$p" 2>/dev/null && jq -e . "$p" >/dev/null 2>&1 || { fail "no parseable plugin.json in the ZIP"; return; }
    expect_json "$p" '$schema' '."$schema" == "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"'
    expect_json "$p" "name" '.name == "bigbooks"'
    expect_json "$p" "version" '.version == $v' --arg v "$VERSION"
    expect_json "$p" "interface.displayName" '.extensions["com.openai"].interface.displayName == "BigBooks"'
    expect_json "$p" "interface.privacyPolicyURL" '.extensions["com.openai"].interface.privacyPolicyURL == "https://www.bigbooks.app/privacy"'
    expect_json "$p" "interface.logo" '.extensions["com.openai"].interface.logo == "./assets/icon.png"'
    expect_json "$p" "interface.defaultPrompt equals listing defaultPrompts" \
        '.extensions["com.openai"].interface.defaultPrompt == $l[0].defaultPrompts' --slurpfile l "$COPY/listing/listing.json"
    expect_json "$p" "5 positive test cases" '(.extensions["com.openai"].review.test_cases.positive | length) == 5'
    expect_json "$p" "3 negative test cases" '(.extensions["com.openai"].review.test_cases.negative | length) == 3'
    jtrue "$p" '.extensions["com.openai"].review | has("demo_recording_url") | not' ||
        fail "review.demo_recording_url must be omitted when empty under --allow-missing-demo"
    for k in icon documentationUrl supportUrl privacyPolicyUrl termsOfServiceUrl; do
        jtrue "$p" 'has($k) | not' --arg k "$k" || fail "the ZIP's plugin.json must not have top-level '$k'"
    done
}

ac_12() {
    local zip
    fresh p || return
    build "$COPY" --allow-missing-demo
    expect_build_ok "pristine build"
    zip=$(zip_of "$COPY" "$VERSION")
    unzip -p "$zip" mcp.json >"$T/zip-mcp.json" 2>/dev/null
    jtrue "$T/zip-mcp.json" '. == {"$schema":"https://agent-plugins.org/schemas/1.0.0/mcp.schema.json","mcpServers":{"bigbooks":{"type":"streamable-http","url":$u}}}' --arg u "$PROD_MCP_URL" ||
        fail "the ZIP's mcp.json is $(jq -c . "$T/zip-mcp.json" 2>&1 | head -c 300)"
    unzip -p "$zip" skills/bigbooks/SKILL.md >"$T/zip-skill.md" 2>/dev/null
    cmp -s "$T/zip-skill.md" "$COPY/$P_SKILL" || fail "the ZIP's SKILL.md differs from the tracked file"
    unzip -p "$zip" assets/icon.png >"$T/zip-icon.png" 2>/dev/null
    cmp -s "$T/zip-icon.png" "$COPY/$P_ICON" || fail "the ZIP's icon.png differs from the tracked file"
}

ac_13() {
    local zip e a b
    fresh p || return
    build "$COPY" --allow-missing-demo
    expect_build_ok "first build"
    zip=$(zip_of "$COPY" "$VERSION")
    [ -f "$zip" ] || { fail "first build wrote no ZIP"; return; }
    cp "$zip" "$T/first.zip"
    sleep 1
    build "$COPY" --allow-missing-demo
    expect_build_ok "second build"
    for e in plugin.json mcp.json skills/bigbooks/SKILL.md assets/icon.png; do
        unzip -p "$T/first.zip" "$e" >"$T/a" 2>/dev/null
        unzip -p "$zip" "$e" >"$T/b" 2>/dev/null
        a=$(sha256 "$T/a")
        b=$(sha256 "$T/b")
        [ -s "$T/a" ] && [ "$a" = "$b" ] || fail "$e differs between two builds (or is missing)"
    done
}

ac_14() {
    fresh p || return
    set_short "$COPY" "$(chars 31)"
    build "$COPY" --allow-missing-demo
    expect_build_error "31-char shortDescription" LISTING-LENGTH shortDescription 31 30
}

ac_15() {
    fresh p || return
    set_short "$COPY" "$(chars 30)"
    build "$COPY" --allow-missing-demo
    expect_build_ok "30-char shortDescription"
}

ac_16() {
    fresh over || return
    jqe "$COPY/listing/listing.json" '.longDescription = $s' --arg s "$(chars 2001)"
    build "$COPY" --allow-missing-demo
    expect_build_error "2001-char longDescription" LISTING-LENGTH longDescription
    fresh at || return
    jqe "$COPY/listing/listing.json" '.longDescription = $s' --arg s "$(chars 2000)"
    build "$COPY" --allow-missing-demo
    expect_build_ok "2000-char longDescription"
}

ac_17() {
    fresh four || return
    jqe "$COPY/listing/listing.json" '.defaultPrompts = ["Show my balances.", "What did I spend?", "Any bills due?", "How is my budget?"]'
    build "$COPY" --allow-missing-demo
    expect_build_error "four defaultPrompts" LISTING-LENGTH defaultPrompts
    fresh long || return
    jqe "$COPY/listing/listing.json" '.defaultPrompts = [$s]' --arg s "$(chars 129)"
    build "$COPY" --allow-missing-demo
    expect_build_error "a 129-char defaultPrompt" LISTING-LENGTH defaultPrompts
    fresh none || return
    jqe "$COPY/listing/listing.json" '.defaultPrompts = []'
    build "$COPY" --allow-missing-demo
    expect_build_error "empty defaultPrompts" LISTING-LENGTH defaultPrompts
}

ac_18() {
    fresh cats || return
    jqe "$COPY/listing/listing.json" '.categories = ["Finance", "Productivity", "Business", "Education", "Lifestyle", "Utilities"]'
    build "$COPY" --allow-missing-demo
    expect_build_error "six categories" LISTING-LENGTH categories
    fresh tag || return
    jqe "$COPY/listing/listing.json" '.tagline = $s' --arg s "$(chars 201)"
    build "$COPY" --allow-missing-demo
    expect_build_error "201-char tagline" LISTING-LENGTH tagline
    fresh name || return
    jqe "$COPY/listing/listing.json" '.displayName = ""'
    build "$COPY" --allow-missing-demo
    expect_build_error "empty displayName" LISTING-LENGTH displayName
}

ac_19() {
    fresh p || return
    jqe "$COPY/listing/listing.json" '.privacyPolicyUrl = "http://www.bigbooks.app/privacy"'
    jqe "$COPY/$P_PLUGIN" '.privacyPolicyUrl = "http://www.bigbooks.app/privacy"'
    build "$COPY" --allow-missing-demo
    expect_build_error "http privacyPolicyUrl" LISTING-URL privacyPolicyUrl
}

ac_20() {
    fresh slug || return
    jqe "$COPY/listing/listing.json" '.slug = "big-books"'
    build "$COPY" --allow-missing-demo
    expect_build_error "slug big-books" LISTING-SLUG
    fresh notag || return
    jqe "$COPY/listing/listing.json" 'del(.tagline)'
    build "$COPY" --allow-missing-demo
    expect_build_error "tagline deleted" LISTING-REQUIRED tagline
}

ac_21() {
    fresh email || return
    jqe "$COPY/listing/listing.json" '.supportEmail = "support"'
    build "$COPY" --allow-missing-demo
    expect_build_error "supportEmail 'support'" LISTING-EMAIL
    fresh color || return
    jqe "$COPY/listing/listing.json" '.brandColor = "blue"'
    build "$COPY" --allow-missing-demo
    expect_build_error "brandColor 'blue'" LISTING-COLOR
}

ac_22() {
    fresh long || return
    jqe "$COPY/listing/listing.json" '.longDescription += " Also aliases."'
    build "$COPY" --allow-missing-demo
    expect_build_error "forbidden term in longDescription" COPY-FORBIDDEN listing/listing.json alias
    fresh tag || return
    jqe "$COPY/listing/listing.json" '.tagline = "BigBooks MCP for your books"'
    build "$COPY" --allow-missing-demo
    expect_build_error "'MCP' in tagline" COPY-FORBIDDEN mcp
    fresh skill || return
    printf '\nTransfer money between accounts\n' >>"$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_error "'Transfer money' in SKILL.md" COPY-FORBIDDEN skills/bigbooks/SKILL.md
    fresh never || return
    printf '\nBigBooks never moves money or pays bills.\n' >>"$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_ok "a 'never moves money' line in SKILL.md"
}

ac_23() {
    fresh four || return
    jqe "$COPY/listing/openai-review.json" 'del(.test_cases.positive[0])'
    build "$COPY" --allow-missing-demo
    expect_build_error "4 positive cases" REVIEW-COUNT
    fresh neg || return
    jqe "$COPY/listing/openai-review.json" '.test_cases.negative += [{"description": "Unrelated request", "prompt": "Write me a poem about the sea."}]'
    build "$COPY" --allow-missing-demo
    expect_build_error "4 negative cases" REVIEW-COUNT
    fresh tools || return
    jqe "$COPY/listing/openai-review.json" '.test_cases.positive[0].tools_triggered = []'
    build "$COPY" --allow-missing-demo
    expect_build_error "empty tools_triggered" REVIEW-FIELDS
}

ac_24() {
    local p="$T/zip-plugin.json"
    fresh strict || return
    blank_demo "$COPY"
    build "$COPY"
    [ "$BUILD_RC" = 1 ] || fail "no flag, empty demo_recording_url: expected exit 1, got $BUILD_RC"
    has_line "$BUILD_ERR" "ERROR REVIEW-DEMO:" || fail "no 'ERROR REVIEW-DEMO:' line (stderr: $(snippet "$BUILD_ERR"))"
    expect_no_zip "$COPY" "no flag, empty demo_recording_url"
    fresh demo || return
    jqe "$COPY/listing/openai-review.json" '.demo_recording_url = "https://example.com/demo.mp4"'
    build "$COPY"
    expect_build_ok "no flag, demo_recording_url set"
    unzip -p "$(zip_of "$COPY" "$VERSION")" plugin.json >"$p" 2>/dev/null
    expect_json "$p" "review.demo_recording_url in the ZIP" \
        '.extensions["com.openai"].review.demo_recording_url == "https://example.com/demo.mp4"'
}

ac_25() {
    fresh creds || return
    jqe "$COPY/listing/openai-review.json" '. + {"test_credentials": {"user": "x"}}'
    build "$COPY" --allow-missing-demo
    expect_build_error "test_credentials in openai-review.json" SECRET-KEY test_credentials
    fresh headers || return
    jqe "$COPY/$P_MCP" '.mcpServers.bigbooks.headers = {"Authorization": "x"}'
    build "$COPY" --allow-missing-demo
    expect_build_error "non-empty headers in .mcp.json" SECRET-KEY
}

ac_26() {
    local f
    fresh skill || return
    printf '\nUse `get_net_worth` for a total.\n' >>"$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_error "unlisted tool in SKILL.md" TOOLS-REFERENCED get_net_worth
    fresh review || return
    jqe "$COPY/listing/openai-review.json" '.test_cases.positive[0].tools_triggered = ["delete_everything"]'
    build "$COPY" --allow-missing-demo
    expect_build_error "unlisted tool in tools_triggered" TOOLS-REFERENCED delete_everything
    fresh unsorted || return
    f="$COPY/listing/tools-referenced.txt"
    { sed -n 2p "$f"; sed -n 1p "$f"; sed 1,2d "$f"; } >"$f.tmp" && mv "$f.tmp" "$f"
    build "$COPY" --allow-missing-demo
    expect_build_error "unsorted tools-referenced.txt" TOOLS-REFERENCED
}

ac_27() {
    fresh version || return
    jqe "$COPY/$P_PLUGIN" '.version = "1.0"'
    build "$COPY" --allow-missing-demo
    expect_build_error "version 1.0" MANIFEST-VERSION
    fresh desc || return
    jqe "$COPY/$P_PLUGIN" '.description = "Something else entirely"'
    build "$COPY" --allow-missing-demo
    expect_build_error "manifest description out of sync" MANIFEST-SYNC
    fresh name || return
    jqe "$COPY/.claude-plugin/marketplace.json" '.plugins[0].name = "big-books"'
    build "$COPY" --allow-missing-demo
    expect_build_error "marketplace entry name big-books" MANIFEST-NAME
}

ac_28() {
    fresh p || return
    jqe "$COPY/$P_MCP" '.mcpServers.bigbooks.url = $u' --arg u "$STAGING_MCP_URL"
    build "$COPY" --allow-missing-demo
    expect_build_error "staging URL in .mcp.json" MCP-URL
}

ac_29() {
    fresh small || return
    python3 "$TESTS_DIR/fixtures/make_png.py" 32 32 "$COPY/$P_ICON"
    build "$COPY" --allow-missing-demo
    expect_build_error "32x32 icon" ICON
    fresh oblong || return
    python3 "$TESTS_DIR/fixtures/make_png.py" 512 256 "$COPY/$P_ICON"
    build "$COPY" --allow-missing-demo
    expect_build_error "512x256 icon" ICON
    fresh text || return
    printf 'not a png\n' >"$COPY/$P_ICON"
    build "$COPY" --allow-missing-demo
    expect_build_error "text file as icon" ICON
}

ac_30() {
    fresh p || return
    jqe "$COPY/listing/listing.json" '.slug = "x" | .brandColor = "blue"'
    build "$COPY" --allow-missing-demo
    expect_build_error "slug x" LISTING-SLUG
    expect_build_error "brandColor blue" LISTING-COLOR
}

# ---- A8-*: build.sh rules of the spec's table that no AC exercises -----------------------------------

a8_json() {
    fresh p || return
    printf '{\n' >>"$COPY/listing/listing.json"
    build "$COPY" --allow-missing-demo
    expect_build_error "listing.json does not parse" JSON
}

a8_skill_frontmatter() {
    fresh p || return
    sed 's/^name:[[:space:]]*bigbooks[[:space:]]*$/name: other/' "$COPY/$P_SKILL" >"$T/skill" &&
        mv "$T/skill" "$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_error "front matter name: other" SKILL-FRONTMATTER
}

a8_skill_sections() {
    fresh p || return
    grep -v '^## Budget check' "$COPY/$P_SKILL" >"$T/skill" && mv "$T/skill" "$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_error "'## Budget check' removed" SKILL-SECTIONS
}

a8_skill_yaml() {
    fresh p || return
    sed 's/^description: "\(.*\)"$/description: \1/' "$COPY/$P_SKILL" >"$T/skill" &&
        mv "$T/skill" "$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_error "unquoted description containing ': '" SKILL-FRONTMATTER
}

a8_terms_missing() {
    fresh p || return
    rm "$COPY/listing/forbidden-terms.txt"
    build "$COPY" --allow-missing-demo
    expect_build_error "forbidden-terms.txt missing" COPY-FORBIDDEN forbidden-terms.txt
}

a8_capabilities() {
    fresh p || return
    jqe "$COPY/listing/listing.json" '.capabilities = [range(21) | "Capability \(.)"]'
    build "$COPY" --allow-missing-demo
    expect_build_error "21 capabilities" LISTING-LENGTH capabilities
}

a8_stale_zip() {
    fresh p || return
    build "$COPY" --allow-missing-demo
    expect_build_ok "pristine build"
    [ -f "$(zip_of "$COPY" "$VERSION")" ] || { fail "pristine build wrote no ZIP"; return; }
    jqe "$COPY/listing/listing.json" '.brandColor = "blue"'
    build "$COPY" --allow-missing-demo
    expect_build_error "a failing build after a good one deletes that version's ZIP" LISTING-COLOR
}

# ---- AC-31 to AC-35: check-server.sh against the stub ------------------------------------------------

ac_31() {
    local id ids
    need_check_server || return
    start_stub "" || return
    check_server "$STUB_URL"
    expect_check_rc 0 "default stub"
    for id in C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11; do expect_status "$id" PASS; done
    expect_status C12 SKIP
    expect_status C13 SKIP
    ids=$(grep -oE '^(PASS|FAIL|SKIP) C[0-9]+' "$CHECK_OUT" | cut -d' ' -f2 | tr '\n' ' ')
    [ "$ids" = "C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11 C12 C13 " ] || fail "check lines are not in id order: $ids"
    expect_last_line "11 passed, 0 failed, 2 skipped" "default stub"
}

# ac32_case LABEL MODE "PASS ids" "FAIL ids" "FAIL-depends ids"
ac32_case() {
    local label=$1 mode=$2 id
    start_stub "$mode" || return
    check_server "$STUB_URL"
    expect_check_rc 1 "($label) $mode"
    for id in $3; do expect_status "$id" PASS; done
    for id in $4; do expect_status "$id" FAIL; done
    for id in $5; do expect_status "$id" FAIL "depends on"; done
    expect_status C12 SKIP
    expect_status C13 SKIP
    expect_last_line_ends "failed, 2 skipped" "($label) $mode"
    stop_stub
}

ac_32() {
    need_check_server || return
    ac32_case a post-200 "" "C1" "C2 C3 C4 C5 C6 C7 C8 C9 C10 C11"
    ac32_case b no-www-auth "C1" "C2" "C3 C4 C5 C6 C7 C8 C9 C10 C11"
    ac32_case c resource-no-path "C1 C2 C4 C5 C6 C7 C8 C9 C10 C11" "C3" ""
    ac32_case d as-empty "C1 C2 C3 C5" "C4" "C6 C7 C8 C9 C10 C11"
    ac32_case e no-scopes "C1 C2 C3 C4 C6 C7 C8 C9 C10 C11" "C5" ""
    ac32_case f pkce-plain "C1 C2 C3 C4 C5 C6 C8 C9 C10 C11" "C7" ""
    ac32_case g secret-basic "C1 C2 C3 C4 C5 C6 C7 C9 C10 C11" "C8" ""
    ac32_case h no-cimd "C1 C2 C3 C4 C5 C6 C7 C8 C10 C11" "C9" ""
    ac32_case i iss-false "C1 C2 C3 C4 C5 C6 C7 C8 C9 C11" "C10" ""
    ac32_case j mtls-true "C1 C2 C3 C4 C5 C6 C7 C8 C9 C10" "C11" ""
    # (k) names only FAIL C6; whether C7 to C11 then pass or depend on C6 is not stated, so they are not asserted.
    ac32_case k issuer-mismatch "C1 C2 C3 C4 C5" "C6" ""
}

ac_33() {
    need_check_server || return
    start_stub challenge-200 || return
    check_server "$STUB_URL" --expect-openai-challenge
    expect_check_rc 0 "challenge 200 abc123"
    expect_status C12 PASS
    expect_last_line "12 passed, 0 failed, 1 skipped" "challenge 200 abc123"
    stop_stub

    start_stub "" || return
    check_server "$STUB_URL" --expect-openai-challenge
    expect_check_rc 1 "challenge 404"
    expect_status C12 FAIL
    stop_stub

    start_stub challenge-empty || return
    check_server "$STUB_URL" --expect-openai-challenge
    expect_check_rc 1 "challenge 200 empty body"
    expect_status C12 FAIL
    stop_stub

    start_stub challenge-200 || return
    check_server "$STUB_BASE/api/v1/mcp/message" --expect-openai-challenge
    jtrue "$STUB_LOG" '[.[] | select(.method == "GET" and .path == "/api/.well-known/oauth-protected-resource/v1/mcp/message")] | length > 0' --slurp ||
        fail "prefixed: the resource document was not fetched from the resource_metadata URL"
    jtrue "$STUB_LOG" '[.[] | select(.method == "GET" and .path == "/api/.well-known/openai-apps-challenge")] | length > 0' --slurp ||
        fail "prefixed: no GET /api/.well-known/openai-apps-challenge recorded (paths: $(jq -r .path "$STUB_LOG" 2>/dev/null | tr '\n' ' '))"
    expect_status C12 PASS
    stop_stub
}

ac_34() {
    local tokens="$T/token"
    need_check_server || return
    printf 'tok-123\n' >"$tokens"

    start_stub "" || return
    check_server "$STUB_URL" --token-file "$tokens"
    expect_check_rc 0 "two pages"
    expect_status C13 PASS
    expect_last_line "12 passed, 0 failed, 1 skipped" "two pages"
    jtrue "$STUB_LOG" '[.[] | select(.method == "POST" and (.body | fromjson? | .method) == "initialize" and .headers.authorization == "Bearer tok-123")] | length > 0' --slurp ||
        fail "two pages: no initialize carrying 'Authorization: Bearer tok-123'"
    jtrue "$STUB_LOG" '[.[] | select(.method == "POST" and (.body | fromjson? | .method) == "tools/list" and .headers["mcp-session-id"] == $s)] | length > 0' --slurp --arg s "$STUB_SESSION_ID" ||
        fail "two pages: no tools/list carrying the issued Mcp-Session-Id"
    jtrue "$STUB_LOG" '[.[] | select(.method == "POST" and (.body | fromjson? | .params.cursor) == "page-2")] | length > 0' --slurp ||
        fail "two pages: nextCursor was not followed"
    expect_no_token_printed "two pages"
    stop_stub

    start_stub tools-missing || return
    check_server "$STUB_URL" --token-file "$tokens"
    expect_check_rc 1 "plan_debt_payoff missing"
    expect_status C13 FAIL plan_debt_payoff
    expect_no_token_printed "plan_debt_payoff missing"
    stop_stub

    start_stub tools-sse || return
    check_server "$STUB_URL" --token-file "$tokens"
    expect_status C13 PASS
    expect_no_token_printed "SSE tools/list"
    stop_stub
}

ac_35() {
    local args label
    need_check_server || return
    start_stub "" || return
    for label in none ftp bogus token-file plain-http; do
        case "$label" in
        none) check_server ;;
        ftp) check_server "ftp://x/y" ;;
        bogus) check_server "$STUB_URL" --bogus ;;
        token-file) check_server "$STUB_URL" --token-file /nonexistent ;;
        plain-http) check_server "http://example.com/v1/mcp/message" ;;
        esac
        expect_check_rc 2 "usage error ($label)"
        [ "$(stub_requests)" = 0 ] || fail "usage error ($label): the stub recorded $(stub_requests) request(s)"
    done
    stop_stub

    start_stub hang || return
    check_server "$STUB_URL"
    expect_check_rc 1 "a server that never answers"
    expect_status C1 FAIL
    [ "$CHECK_SECS" -le 25 ] || fail "a server that never answers: the script took ${CHECK_SECS}s (limit 25s)"
    stop_stub
}

# ---- AC-36, AC-37: local-marketplace.sh and release.sh -----------------------------------------------

ac_36() {
    local out="$T/out" busy="$T/busy" before after
    fresh p || return
    require_files "$COPY" scripts/local-marketplace.sh || return
    mkdir -p "$out"
    (cd "$T" && "$COPY/scripts/local-marketplace.sh" "$STAGING_MCP_URL" "$out") >"$T/lm.out" 2>"$T/lm.err"
    [ $? = 0 ] || fail "empty out-dir: expected exit 0 (stderr: $(snippet "$T/lm.err"))"
    jtrue "$out/$P_MCP" '.mcpServers.bigbooks.url == $u' --arg u "$STAGING_MCP_URL" || fail ".mcp.json URL is not the staging URL"
    jtrue "$out/$P_MCP" '. == ($t[0] | .mcpServers.bigbooks.url = $u)' --slurpfile t "$COPY/$P_MCP" --arg u "$STAGING_MCP_URL" ||
        fail ".mcp.json differs from the tracked one beyond its URL"
    jtrue "$out/.claude-plugin/marketplace.json" '.name == "bigbooks-local"' || fail "marketplace name is not bigbooks-local"
    jtrue "$out/.claude-plugin/marketplace.json" 'del(.name) == ($t[0] | del(.name))' --slurpfile t "$COPY/.claude-plugin/marketplace.json" ||
        fail "marketplace.json differs from the tracked one beyond its name"
    jtrue "$out/$P_PLUGIN" '. == $t[0]' --slurpfile t "$COPY/$P_PLUGIN" ||
        fail "plugin.json differs from the tracked one"
    cmp -s "$out/$P_SKILL" "$COPY/$P_SKILL" || fail "SKILL.md is not byte-identical"
    cmp -s "$out/$P_ICON" "$COPY/$P_ICON" || fail "icon.png is not byte-identical"
    grep -qF "claude plugin marketplace add" "$T/lm.out" || fail "stdout lacks 'claude plugin marketplace add <out-dir>'"
    grep -qF "claude plugin install bigbooks@bigbooks-local" "$T/lm.out" || fail "stdout lacks 'claude plugin install bigbooks@bigbooks-local'"
    [ -z "$(git -C "$COPY" status --porcelain)" ] || fail "the repo is dirty afterwards: $(git -C "$COPY" status --porcelain | tr '\n' '|')"

    mkdir -p "$busy"
    printf 'keep me\n' >"$busy/keep.txt"
    before=$(cd "$busy" && ls -A && cat keep.txt)
    (cd "$T" && "$COPY/scripts/local-marketplace.sh" "$STAGING_MCP_URL" "$busy") >"$T/lm2.out" 2>"$T/lm2.err"
    [ $? = 2 ] || fail "non-empty out-dir: expected exit 2"
    after=$(cd "$busy" && ls -A && cat keep.txt)
    [ "$before" = "$after" ] || fail "non-empty out-dir was changed"
}

# release_repo NAME VERSION DEMO_URL: a pristine copy at VERSION with DEMO_URL committed, pushed to a bare
# origin (sets RR and ORIGIN).
release_repo() {
    fresh "$1" || return 1
    require_files "$COPY" scripts/release.sh || return 1
    RR=$COPY
    ORIGIN="$T/$1.origin.git"
    jqe "$RR/listing/openai-review.json" '.demo_recording_url = $u' --arg u "$3" || return 1
    jtrue "$RR/$P_PLUGIN" '.version == $v' --arg v "$2" || jqe "$RR/$P_PLUGIN" '.version = $v' --arg v "$2" || return 1
    (
        cd "$RR" && git commit -q -am "fixture: version $2, demo $3" --allow-empty &&
            git init -q --bare "$ORIGIN" && git remote add origin "$ORIGIN" && git push -q origin main
    ) >"$T/$1.setup.log" 2>&1 || { fail "setup: $(snippet "$T/$1.setup.log")"; return 1; }
}

release() { (cd "$RR" && "$RR/scripts/release.sh" "$@") >"$T/release.out" 2>"$T/release.err"; RELEASE_RC=$?; }

version_of() { jq -r .version "$RR/$P_PLUGIN" 2>/dev/null; }

# expect_unchanged LABEL HEAD: no new commit, no tag, version 1.0.0, plugin.json as committed.
expect_unchanged() {
    [ "$(git -C "$RR" rev-parse HEAD)" = "$2" ] || fail "$1: a commit was made"
    [ -z "$(git -C "$RR" tag -l)" ] || fail "$1: a tag was made: $(git -C "$RR" tag -l | tr '\n' ' ')"
    [ "$(version_of)" = "1.0.0" ] || fail "$1: plugin.json version is $(version_of)"
    git -C "$RR" diff --quiet -- "$P_PLUGIN" || fail "$1: plugin.json was left modified"
}

ac_37() {
    local head origin_head v
    release_repo bump 1.0.0 "https://example.com/demo.mp4" || return
    head=$(git -C "$RR" rev-parse HEAD)
    release 1.0.1
    [ "$RELEASE_RC" = 0 ] || fail "release.sh 1.0.1: expected exit 0, got $RELEASE_RC (stderr: $(snippet "$T/release.err"))"
    [ "$(version_of)" = "1.0.1" ] || fail "release.sh 1.0.1: plugin.json version is $(version_of)"
    [ "$(git -C "$RR" log -1 --format=%s)" = "Release 1.0.1" ] || fail "HEAD subject is '$(git -C "$RR" log -1 --format=%s)'"
    [ "$(git -C "$RR" rev-parse -q --verify 'v1.0.1^{commit}')" = "$(git -C "$RR" rev-parse HEAD)" ] || fail "tag v1.0.1 missing or not at HEAD"
    [ "$(git -C "$RR" cat-file -t v1.0.1 2>/dev/null)" = "tag" ] || fail "v1.0.1 is not an annotated tag"
    [ "$(git -C "$RR" rev-parse HEAD~1 2>/dev/null)" = "$head" ] || fail "the release is not one commit on top of the previous HEAD"
    grep -qF "Not pushed. Run: git push origin main v1.0.1" "$T/release.out" || fail "stdout lacks the not-pushed hint: $(snippet "$T/release.out")"
    [ "$(git --git-dir="$ORIGIN" rev-parse main)" = "$head" ] || fail "origin main moved without --push"
    [ -z "$(git --git-dir="$ORIGIN" tag -l)" ] || fail "origin got a tag without --push"

    release_repo refuse 1.0.0 "https://example.com/demo.mp4" || return
    head=$(git -C "$RR" rev-parse HEAD)
    for v in 1.0.0 0.9.9 1.1; do
        release "$v"
        [ "$RELEASE_RC" = 2 ] || fail "release.sh $v: expected exit 2, got $RELEASE_RC"
        expect_unchanged "release.sh $v" "$head"
    done
    printf '\n' >>"$RR/$P_SKILL"
    release 1.0.1
    [ "$RELEASE_RC" = 2 ] || fail "uncommitted change: expected exit 2, got $RELEASE_RC"
    expect_unchanged "uncommitted change" "$head"
    git -C "$RR" checkout -q -- .
    git -C "$RR" checkout -q -b not-main
    release 1.0.1
    [ "$RELEASE_RC" = 2 ] || fail "branch not main (A.11): expected exit 2, got $RELEASE_RC"
    expect_unchanged "branch not main" "$head"
    git -C "$RR" checkout -q main

    release_repo nodemo 1.0.0 "" || return
    head=$(git -C "$RR" rev-parse HEAD)
    release 1.0.1
    [ "$RELEASE_RC" = 1 ] || fail "empty demo_recording_url: expected exit 1, got $RELEASE_RC"
    expect_unchanged "empty demo_recording_url" "$head"

    release_repo numeric 1.0.9 "https://example.com/demo.mp4" || return
    release 1.0.10
    [ "$RELEASE_RC" = 0 ] || fail "release.sh 1.0.10 from 1.0.9: expected exit 0, got $RELEASE_RC (stderr: $(snippet "$T/release.err"))"
    [ "$(version_of)" = "1.0.10" ] || fail "release.sh 1.0.10: plugin.json version is $(version_of)"

    release_repo push 1.0.0 "https://example.com/demo.mp4" || return
    release 1.0.1 --push
    [ "$RELEASE_RC" = 0 ] || fail "release.sh 1.0.1 --push: expected exit 0, got $RELEASE_RC (stderr: $(snippet "$T/release.err"))"
    origin_head=$(git --git-dir="$ORIGIN" rev-parse main 2>/dev/null)
    [ "$origin_head" = "$(git -C "$RR" rev-parse HEAD)" ] || fail "--push: origin main is not the release commit"
    [ -n "$(git --git-dir="$ORIGIN" rev-parse -q --verify refs/tags/v1.0.1)" ] || fail "--push: origin lacks tag v1.0.1"
}

# ---- AC-38: workflows (static) ---------------------------------------------------------------------

YAML_CHECK='
import sys
path = sys.argv[1]
text = open(path).read()
try:
    import yaml
except ImportError:
    yaml = None
if yaml is not None:
    doc = yaml.safe_load(text)
    ok = isinstance(doc, dict) and "jobs" in doc and ("on" in doc or True in doc)
    sys.exit(0 if ok else 1)
# No YAML parser in the standard library: a structural sanity check instead.
if "\t" in text:
    sys.exit("tab character")
top = [l.split(":", 1)[0].strip("\"'"'"'") for l in text.splitlines() if l and not l[0].isspace() and not l.startswith("#") and ":" in l]
if "on" not in top or "jobs" not in top:
    sys.exit("missing a top-level on: or jobs: key (found %s)" % top)
'

ac_38() {
    local ci="$REPO/.github/workflows/ci.yml" contract="$REPO/.github/workflows/contract.yml" f s ref
    require_files "$REPO" .github/workflows/ci.yml .github/workflows/contract.yml || return
    for f in "$ci" "$contract"; do
        python3 -c "$YAML_CHECK" "$f" >"$T/yaml.err" 2>&1 || fail "${f#$REPO/} does not parse: $(snippet "$T/yaml.err")"
    done
    for s in pull_request "push:" "main" "v*" "tests/run.sh" "claude plugin validate --strict ." "scripts/build.sh" \
        "scripts/build.sh --allow-missing-demo" "@anthropic-ai/claude-code" "contents: read" "contents: write"; do
        grep -qF -- "$s" "$ci" || fail "ci.yml lacks '$s'"
    done
    for s in "schedule:" "workflow_dispatch" "scripts/check-server.sh" "$PROD_MCP_URL" "$STAGING_MCP_URL" \
        "17 11 * * *" "EXPECT_OPENAI_CHALLENGE" "--expect-openai-challenge"; do
        grep -qF -- "$s" "$contract" || fail "contract.yml lacks '$s'"
    done
    for f in "$ci" "$contract"; do
        for s in $(grep -oE 'secrets\.[A-Za-z0-9_]+' "$f" | sort -u); do
            [ "$s" = "secrets.GITHUB_TOKEN" ] || fail "${f#$REPO/} references $s"
        done
        grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "$f" | sed -E 's/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*//; s/[[:space:]]+#.*$//; s/["'"'"']//g; s/[[:space:]]*$//' >"$T/uses"
        while IFS= read -r ref; do
            case "$ref" in
            actions/*) ;;
            *@*) printf '%s' "${ref##*@}" | grep -Eq '^[0-9a-f]{40}$' || fail "${f#$REPO/}: '$ref' is not pinned to a commit SHA" ;;
            *) fail "${f#$REPO/}: '$ref' is not pinned to a commit SHA" ;;
            esac
        done <"$T/uses"
    done
}

# ---- S2-*: second spec (2026-12-05, directory listing pre-submission fixes, issue #409) -------------------
#
# The second spec numbers its own criteria AC-1 to AC-34; here they are S2-AC-<n>, so the first spec's AC-1 to
# AC-38 above keep their ids (S2-AC-26 requires every one of them to still pass). S2-AC-5 (live URLs),
# S2-AC-29/30 (GitHub), S2-AC-31 (claude plugin validate) and S2-AC-32 to 34 (big-books) are not here.

# The six files of the plugin folder (C-locale order).
PLUGIN_FILES="$PLUGIN_DIR/.claude-plugin/plugin.json
$PLUGIN_DIR/.mcp.json
$PLUGIN_DIR/LICENSE
$PLUGIN_DIR/README.md
$PLUGIN_DIR/assets/icon.png
$PLUGIN_DIR/skills/bigbooks/SKILL.md"

# base_has: the base commit's objects are in this clone (a shallow clone, as actions/checkout makes by default, lacks them).
base_has() {
    git -C "$REPO" cat-file -e "$BASE_COMMIT^{commit}" 2>/dev/null ||
        { fail "setup: commit $BASE_COMMIT is not in this clone (shallow? CI needs actions/checkout with fetch-depth: 0)"; return 1; }
}

# base_file PATH OUT: PATH as committed in the base commit.
base_file() { git -C "$REPO" show "$BASE_COMMIT:$1" >"$2" 2>"$T/base-show.err" || { fail "setup: git show $BASE_COMMIT:$1 failed"; return 1; }; }

# base_tree NAME: the base commit's tree at $T/NAME, committed once on main like a pristine copy (sets BASE).
base_tree() {
    local d="$T/$1"
    base_has || return 1
    mkdir -p "$d"
    git -C "$REPO" archive "$BASE_COMMIT" | tar -x -C "$d" || { fail "setup: git archive $BASE_COMMIT failed"; return 1; }
    (
        cd "$d" &&
            git init -q -b main &&
            git config user.name "Plugin Tests" &&
            git config user.email "tests@example.invalid" &&
            git config commit.gpgsign false &&
            git add -A &&
            git commit -q -m base
    ) >"$T/.git-$1.log" 2>&1 || { fail "setup: could not commit the base tree: $(snippet "$T/.git-$1.log")"; return 1; }
    BASE=$d
}

# json_diff A B FILTER: a one-line diff of two JSON files after FILTER (for failure details).
json_diff() { diff <(jq -S "$3" "$1" 2>&1) <(jq -S "$3" "$2" 2>&1) | head -c 400 | tr '\n' '|'; }

# words_outside_fences FILE: whitespace-separated words outside ``` fenced code blocks.
words_outside_fences() { awk '/^[[:space:]]*```/ { fenced = !fenced; next } !fenced { n += NF } END { print n + 0 }' "$1"; }

# user_part ROOT_README: the root README up to, not including, its "## For maintainers" line, trailing blank lines
# trimmed to one final newline (the spec's definition of plugins/bigbooks/README.md).
user_part() {
    python3 -c '
import sys
lines = open(sys.argv[1]).read().split("\n")
cut = [i for i, l in enumerate(lines) if l.rstrip() == "## For maintainers"]
lines = lines[: cut[0]] if cut else lines
while lines and not lines[-1].strip():
    lines.pop()
sys.stdout.write("\n".join(lines) + "\n")
' "$1"
}

s2_ac_1() {
    local f
    require_files "$REPO" "$P_PLUGIN" listing/listing.json || return
    for f in "$P_PLUGIN" listing/listing.json; do
        expect_json "$REPO/$f" "$f supportUrl" '.supportUrl == $u' --arg u "$SUPPORT_URL"
    done
    base_has || return
    base_file .claude-plugin/plugin.json "$T/base-plugin.json" || return
    base_file listing/listing.json "$T/base-listing.json" || return
    # The third spec (B3.1): version is exempt, so the suite passes at any release.
    jtrue "$REPO/$P_PLUGIN" 'del(.supportUrl, .version) == ($b[0] | del(.supportUrl, .version))' --slurpfile b "$T/base-plugin.json" ||
        fail "$P_PLUGIN differs from $BASE_COMMIT's .claude-plugin/plugin.json beyond supportUrl and version: $(json_diff "$T/base-plugin.json" "$REPO/$P_PLUGIN" 'del(.supportUrl, .version)')"
    jtrue "$REPO/listing/listing.json" 'del(.supportUrl) == ($b[0] | del(.supportUrl))' --slurpfile b "$T/base-listing.json" ||
        fail "listing/listing.json differs from $BASE_COMMIT's beyond supportUrl: $(json_diff "$T/base-listing.json" "$REPO/listing/listing.json" 'del(.supportUrl)')"
    jtrue "$REPO/listing/listing.json" '.supportEmail == $b[0].supportEmail' --slurpfile b "$T/base-listing.json" ||
        fail "supportEmail changed"
}

s2_ac_2() {
    local f files
    require_files "$REPO" README.md "$P_README" || return
    for f in README.md "$P_README"; do
        grep -qxF -- "- Support: $SUPPORT_URL" "$REPO/$f" || fail "$f lacks the line '- Support: $SUPPORT_URL'"
    done
    files=$(repo_files)
    while IFS= read -r f; do
        case "$f" in tests/*) continue ;; esac
        [ -f "$REPO/$f" ] || continue
        grep -qF "bigbooks.app/support" "$REPO/$f" && fail "$f contains 'bigbooks.app/support'"
    done <<EOF
$files
EOF
}

s2_ac_3() {
    local zip bzip e p="$T/zip-plugin.json" bp="$T/base-zip-plugin.json" entries
    fresh p || return
    build "$COPY" --allow-missing-demo
    expect_build_ok "pristine build"
    # The third spec (B3.1): the checkout's version, not 1.0.0.
    [ "$(tail -n 1 "$BUILD_OUT")" = "BUILT dist/bigbooks-openai-$VERSION.zip" ] || fail "last stdout line is '$(tail -n 1 "$BUILD_OUT")'"
    zip=$(zip_of "$COPY" "$VERSION")
    [ -f "$zip" ] || { fail "no dist/bigbooks-openai-$VERSION.zip"; return; }
    entries=$(unzip -Z1 "$zip" | LC_ALL=C sort | tr '\n' ' ')
    [ "$entries" = "assets/icon.png mcp.json plugin.json skills/bigbooks/SKILL.md " ] || fail "ZIP entries are: $entries"
    unzip -p "$zip" plugin.json >"$p" 2>/dev/null
    expect_json "$p" "interface.supportURL" '.extensions["com.openai"].interface.supportURL == $u' --arg u "$SUPPORT_URL"
    base_tree base || return
    build "$BASE" --allow-missing-demo
    bzip=$(zip_of "$BASE" 1.0.0)
    [ -f "$bzip" ] || { fail "setup: the $BASE_COMMIT tree built no ZIP (exit $BUILD_RC, stderr: $(snippet "$BUILD_ERR"))"; return; }
    for e in mcp.json assets/icon.png; do
        unzip -p "$zip" "$e" >"$T/new-member" 2>/dev/null
        unzip -p "$bzip" "$e" >"$T/base-member" 2>/dev/null
        [ -s "$T/new-member" ] && cmp -s "$T/new-member" "$T/base-member" || fail "ZIP member $e is not byte-identical to the $BASE_COMMIT build's"
    done
    # The third spec (B3.1): SKILL.md is the checkout's, no longer $BASE_COMMIT's.
    unzip -p "$zip" skills/bigbooks/SKILL.md >"$T/new-member" 2>/dev/null
    [ -s "$T/new-member" ] && cmp -s "$T/new-member" "$COPY/$P_SKILL" || fail "ZIP member skills/bigbooks/SKILL.md is not byte-identical to the checkout's"
    unzip -p "$bzip" plugin.json >"$bp" 2>/dev/null
    # big-books #816 renamed get_liability_statistics to get_statistics.
    sed -i.bak 's/"get_liability_statistics"/"get_statistics"/' "$bp"
    jtrue "$p" 'del(.extensions["com.openai"].interface.supportURL, .version) == ($b[0] | del(.extensions["com.openai"].interface.supportURL, .version))' --slurpfile b "$bp" ||
        fail "the ZIP's plugin.json differs from the $BASE_COMMIT build's beyond supportURL and version: $(json_diff "$bp" "$p" 'del(.extensions["com.openai"].interface.supportURL, .version)')"
}

s2_ac_4() {
    fresh p || return
    jqe "$COPY/listing/listing.json" '.supportUrl = $u' --arg u "$OLD_SUPPORT_URL"
    build "$COPY" --allow-missing-demo
    expect_build_error "listing supportUrl set back to the old URL" MANIFEST-SYNC supportUrl
}

# ---- S2-AC-6 to S2-AC-13: check-listing.sh against the stub ---------------------------------------------

need_check_listing() {
    [ -x "$REPO/scripts/check-listing.sh" ] || { fail "not implemented yet, missing: scripts/check-listing.sh (executable)"; return 1; }
}

# listing_x NAME [JQ FILTER [JQ ARGS...]]: the committed listing with its five URL fields at the stub's /ok, then
# FILTER applied ($b is the stub's base URL) (sets LX).
listing_x() {
    local name=$1 flt=${2:-.}
    shift
    [ $# -gt 0 ] && shift
    LX="$T/listing-$name.json"
    jq --arg b "$STUB_BASE" '.websiteUrl = $b + "/ok" | .supportUrl = $b + "/ok" | .privacyPolicyUrl = $b + "/ok"
        | .termsOfServiceUrl = $b + "/ok" | .documentationUrl = $b + "/ok"' "$REPO/listing/listing.json" >"$LX.tmp" 2>"$T/jq.err" &&
        jq --arg b "$STUB_BASE" "$@" "$flt" "$LX.tmp" >"$LX" 2>>"$T/jq.err" ||
        { fail "setup: listing X ($name) could not be written: $(snippet "$T/jq.err")"; return 1; }
}

# check_listing ARGS...: run the repo's scripts/check-listing.sh like check_server (non-loopback plain http goes
# to the stub as a proxy, so it is recorded and never leaves the machine).
check_listing() {
    CHECK_OUT="$T/check.out"
    CHECK_ERR="$T/check.err"
    local start proxy="http://127.0.0.1:${STUB_PORT:-9}"
    start=$(date +%s)
    http_proxy=$proxy HTTP_PROXY=$proxy https_proxy=$proxy HTTPS_PROXY=$proxy no_proxy=127.0.0.1,localhost \
        NO_PROXY=127.0.0.1,localhost with_timeout 170 "$REPO/scripts/check-listing.sh" "$@" >"$CHECK_OUT" 2>"$CHECK_ERR"
    CHECK_RC=$?
    CHECK_SECS=$(($(date +%s) - start))
}

# expect_out_line LINE: stdout has exactly this line.
expect_out_line() {
    grep -qxF -- "$1" "$CHECK_OUT" 2>/dev/null || fail "stdout lacks the line '$1' (stdout: $(snippet "$CHECK_OUT") stderr: $(snippet "$CHECK_ERR"))"
}

s2_ac_6() {
    need_check_listing || return
    start_stub "" || return
    listing_x x || return
    check_listing --listing "$LX"
    expect_check_rc 0 "listing X"
    printf '%s\n' "PASS L1 websiteUrl" "PASS L2 supportUrl" "PASS L3 privacyPolicyUrl" "PASS L4 termsOfServiceUrl" \
        "PASS L5 documentationUrl" "5 passed, 0 failed" >"$T/expected.out"
    cmp -s "$T/expected.out" "$CHECK_OUT" || fail "stdout is not exactly the six expected lines: $(diff "$T/expected.out" "$CHECK_OUT" | head -c 500 | tr '\n' '|')"
}

s2_ac_7() {
    need_check_listing || return
    start_stub "" || return
    listing_x moved '.supportUrl = $b + "/moved"' || return
    check_listing --listing "$LX"
    expect_check_rc 1 "supportUrl at /moved"
    expect_out_line "FAIL L2 supportUrl: expected 200, got 302 (Location: /login)"
    expect_last_line "4 passed, 1 failed" "supportUrl at /moved"
    jtrue "$STUB_LOG" '[.[] | select(.path == "/login")] | length == 0' --slurp ||
        fail "the stub got a request for /login: the redirect was followed"
}

s2_ac_8() {
    need_check_listing || return
    start_stub "" || return
    listing_x gone '.privacyPolicyUrl = $b + "/gone"' || return
    check_listing --listing "$LX"
    expect_check_rc 1 "privacyPolicyUrl at /gone"
    expect_out_line "FAIL L3 privacyPolicyUrl: expected 200, got 404"
    expect_last_line "4 passed, 1 failed" "privacyPolicyUrl at /gone"
}

s2_ac_9() {
    local label
    need_check_listing || return
    for label in plain-http removed; do
        start_stub "" || return
        case "$label" in
        plain-http) listing_x "$label" '.termsOfServiceUrl = "http://example.com/terms"' || return ;;
        removed) listing_x "$label" 'del(.termsOfServiceUrl)' || return ;;
        esac
        check_listing --listing "$LX"
        expect_check_rc 1 "termsOfServiceUrl $label"
        expect_out_line "FAIL L4 termsOfServiceUrl: not an https:// URL"
        expect_last_line "4 passed, 1 failed" "termsOfServiceUrl $label"
        [ "$(stub_requests)" = 4 ] || fail "termsOfServiceUrl $label: the stub logged $(stub_requests) requests, expected 4 (paths: $(jq -r .path "$STUB_LOG" 2>/dev/null | tr '\n' ' '))"
        stop_stub
    done
}

s2_ac_10() {
    need_check_listing || return
    start_stub "" || return
    listing_x fragment '.documentationUrl = $b + "/ok#readme"' || return
    check_listing --listing "$LX"
    expect_out_line "PASS L5 documentationUrl"
    jtrue "$STUB_LOG" '[.[] | select(.path | contains("#"))] | length == 0' --slurp ||
        fail "a logged path carries the fragment: $(jq -r .path "$STUB_LOG" 2>/dev/null | tr '\n' ' ')"
    jtrue "$STUB_LOG" '[.[] | select(.path == "/ok")] | length == 5' --slurp ||
        fail "expected five requests for /ok (the documentationUrl one without its fragment), logged: $(jq -r .path "$STUB_LOG" 2>/dev/null | tr '\n' ' ')"
}

s2_ac_11() {
    local i name
    need_check_listing || return
    start_stub hang || return
    listing_x x || return
    check_listing --listing "$LX"
    expect_check_rc 1 "a stub that never answers"
    [ "$CHECK_SECS" -le 150 ] || fail "a stub that never answers: the script took ${CHECK_SECS}s (limit 150s)"
    i=0
    for name in websiteUrl supportUrl privacyPolicyUrl termsOfServiceUrl documentationUrl; do
        i=$((i + 1))
        expect_out_line "FAIL L$i $name: not reachable"
    done
    expect_last_line "0 passed, 5 failed" "a stub that never answers"
}

s2_ac_12() {
    local label
    need_check_listing || return
    start_stub "" || return
    listing_x x || return
    printf 'not json {\n' >"$T/not-json.json"
    for label in missing not-json no-value unknown-option; do
        case "$label" in
        missing) check_listing --listing "$T/nonexistent.json" ;;
        not-json) check_listing --listing "$T/not-json.json" ;;
        no-value) check_listing --listing ;;
        unknown-option) check_listing --listing "$LX" --nope ;;
        esac
        expect_check_rc 2 "usage error ($label)"
        [ -s "$CHECK_OUT" ] && fail "usage error ($label): stdout is not empty: $(snippet "$CHECK_OUT")"
        grep -qE '^(usage:|check-listing\.sh: )' "$CHECK_ERR" ||
            fail "usage error ($label): no stderr line starting 'usage:' or 'check-listing.sh: ' (stderr: $(snippet "$CHECK_ERR"))"
    done
}

s2_ac_13() {
    need_check_listing || return
    start_stub "" || return
    listing_x x || return
    check_listing --listing "$LX"
    [ "$(stub_requests)" = 5 ] || fail "the stub logged $(stub_requests) requests, expected 5"
    jtrue "$STUB_LOG" 'all(.[]; .method == "GET")' --slurp || fail "not every request is a GET: $(jq -r .method "$STUB_LOG" 2>/dev/null | tr '\n' ' ')"
    jtrue "$STUB_LOG" 'all(.[]; .headers | has("authorization") | not)' --slurp || fail "a request carries an Authorization header"
    jtrue "$STUB_LOG" 'all(.[]; .headers | has("cookie") | not)' --slurp || fail "a request carries a Cookie header"
}

# ---- S2-AC-14, S2-AC-28: workflows ----------------------------------------------------------------------

# WORKFLOW_CHECK MODE FILE: prints one problem per line. MODE contract: triggers schedule and workflow_dispatch, and
# a job outside any matrix runs scripts/check-listing.sh. MODE ci: triggers pull_request, push to main, tags v* and
# workflow_dispatch. Uses PyYAML when present, else a line-based reading of the file.
WORKFLOW_CHECK='
import re, sys
mode, path = sys.argv[1], sys.argv[2]
text = open(path).read()
problems = []
try:
    import yaml
except ImportError:
    yaml = None
if yaml is not None:
    doc = yaml.safe_load(text) or {}
    on = doc.get("on", doc.get(True)) or {}
    if isinstance(on, str):
        on = {on: None}
    elif isinstance(on, list):
        on = dict((k, None) for k in on)
    jobs = dict((name, (job, yaml.safe_dump(job))) for name, job in (doc.get("jobs") or {}).items())
    def has_matrix(job):
        return isinstance(job, dict) and isinstance(job.get("strategy"), dict) and "matrix" in job["strategy"]
    def push_has(key, value):
        push = on.get("push") or {}
        return isinstance(push, dict) and value in (push.get(key) or [])
else:
    block = re.search(r"^on:\s*\n((?:[ \t].*\n|\s*\n)*)", text, re.M)
    on_text = block.group(1) if block else ""
    on = dict((k, None) for k in re.findall(r"^  ([A-Za-z_]+):", on_text, re.M))
    jobs_text = text[text.find("\njobs:") :] if "\njobs:" in text else ""
    parts = re.split(r"^  ([A-Za-z0-9_-]+):\s*$", jobs_text, flags=re.M)
    jobs = dict((parts[i], (None, parts[i + 1])) for i in range(1, len(parts) - 1, 2))
    has_matrix = None
    def push_has(key, value):
        m = re.search(r"^    " + key + r":\s*\[?([^\n\]]*)", on_text, re.M)
        return bool(m) and value in [v.strip().strip("\"\x27") for v in m.group(1).split(",")]
want = {"contract": ["schedule", "workflow_dispatch"], "ci": ["pull_request", "push", "workflow_dispatch"]}[mode]
for t in want:
    if t not in on:
        problems.append("no %s trigger (triggers: %s)" % (t, sorted(map(str, on))))
if mode == "ci":
    if not push_has("branches", "main"):
        problems.append("push does not name branch main")
    if not push_has("tags", "v*"):
        problems.append("push does not name tags v*")
if mode == "contract":
    runners = [n for n, (job, body) in jobs.items() if "scripts/check-listing.sh" in body]
    if not runners:
        problems.append("no job runs scripts/check-listing.sh (jobs: %s)" % sorted(jobs))
    for n in runners:
        job, body = jobs[n]
        matrix = has_matrix(job) if has_matrix else ("matrix" in body)
        if matrix:
            problems.append("job %s runs scripts/check-listing.sh inside a matrix" % n)
        if "scripts/check-server.sh" in body:
            problems.append("job %s runs scripts/check-listing.sh in the server check job" % n)
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
'

# workflow_secrets FILE: the secrets.* names FILE references, one per line.
workflow_secrets() { grep -oE 'secrets\.[A-Za-z0-9_]+' "$1" | sort -u; }

s2_ac_14() {
    local f="$REPO/.github/workflows/contract.yml" s
    require_files "$REPO" .github/workflows/contract.yml || return
    python3 -c "$YAML_CHECK" "$f" >"$T/yaml.err" 2>&1 || fail "contract.yml does not parse: $(snippet "$T/yaml.err")"
    python3 -c "$WORKFLOW_CHECK" contract "$f" >"$T/wf.out" 2>&1 || fail "contract.yml: $(snippet "$T/wf.out")"
    for s in "scripts/check-server.sh" "$PROD_MCP_URL" "$STAGING_MCP_URL" "scripts/check-listing.sh"; do
        grep -qF -- "$s" "$f" || fail "contract.yml lacks '$s'"
    done
    s=$(workflow_secrets "$f" | tr '\n' ' ')
    [ -z "$s" ] || fail "contract.yml references secrets: $s"
}

s2_ac_28() {
    local f="$REPO/.github/workflows/ci.yml" s ref strict_root strict_plugin
    require_files "$REPO" .github/workflows/ci.yml || return
    python3 -c "$YAML_CHECK" "$f" >"$T/yaml.err" 2>&1 || fail "ci.yml does not parse: $(snippet "$T/yaml.err")"
    python3 -c "$WORKFLOW_CHECK" ci "$f" >"$T/wf.out" 2>&1 || fail "ci.yml: $(snippet "$T/wf.out")"
    for s in "tests/run.sh" "scripts/build.sh"; do
        grep -qF -- "$s" "$f" || fail "ci.yml lacks '$s'"
    done
    # Both validate commands, or neither (the W4 fallback, which the PR description must then state).
    strict_root=0
    strict_plugin=0
    grep -Eq 'claude plugin validate --strict \.([[:space:]]|$)' "$f" && strict_root=1
    grep -Eq 'claude plugin validate --strict \./plugins/bigbooks/?([[:space:]]|$)' "$f" && strict_plugin=1
    [ "$strict_root" = "$strict_plugin" ] ||
        fail "ci.yml runs only one of 'claude plugin validate --strict .' ($strict_root) and 'claude plugin validate --strict ./plugins/bigbooks' ($strict_plugin)"
    [ "$strict_root$strict_plugin" = 11 ] || echo "# note: neither validate command is in ci.yml (the W4 fallback); the PR description must say so"
    for s in $(workflow_secrets "$f"); do
        [ "$s" = "secrets.GITHUB_TOKEN" ] || fail "ci.yml references $s"
    done
    grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "$f" | sed -E 's/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*//; s/[[:space:]]+#.*$//; s/["'"'"']//g; s/[[:space:]]*$//' >"$T/uses"
    while IFS= read -r ref; do
        case "$ref" in
        actions/*) ;;
        *@*) printf '%s' "${ref##*@}" | grep -Eq '^[0-9a-f]{40}$' || fail "ci.yml: '$ref' is not pinned to a commit SHA" ;;
        *) fail "ci.yml: '$ref' is not pinned to a commit SHA" ;;
        esac
    done <"$T/uses"
}

# ---- S2-AC-15 to S2-AC-18, S2-AC-27: the plugin folder -------------------------------------------------

s2_ac_15() {
    local files got f
    files=$(repo_files)
    # NUL-separated, so git never quotes a name (a quoted line would not start with the folder) and a name holding a
    # newline stays one entry; printf %q leaves the six plain names as they are and escapes anything else.
    (cd "$REPO" && git ls-files -z -co --exclude-standard) >"$T/files-z" || { fail "setup: git ls-files -z failed"; return; }
    while IFS= read -r -d '' f; do
        case "$f" in "$PLUGIN_DIR"/*) printf '%q\n' "$f" ;; esac
    done <"$T/files-z" | LC_ALL=C sort >"$T/plugin-files"
    got=$(cat "$T/plugin-files")
    [ "$got" = "$PLUGIN_FILES" ] || fail "files under $PLUGIN_DIR/ are: $(printf '%s' "$got" | tr '\n' ' ') (expected: $(printf '%s' "$PLUGIN_FILES" | tr '\n' ' '))"
    for f in .claude-plugin/plugin.json .mcp.json skills/bigbooks/SKILL.md assets/icon.png; do
        printf '%s\n' "$files" | grep -qxF "$f" && fail "$f is still at the repository root"
    done
}

s2_ac_16() {
    local f
    require_files "$REPO" "$P_ICON" "$P_SKILL" LICENSE "$P_LICENSE" "$P_MCP" || return
    [ "$(sha256 "$REPO/$P_ICON")" = "$ICON_SHA256" ] || fail "$P_ICON SHA-256 is $(sha256 "$REPO/$P_ICON")"
    # The third spec (B3.5, D8) dropped the SKILL.md SHA-256 pin; S3-AC-15 to S3-AC-21 check its content.
    for f in LICENSE "$P_LICENSE"; do
        [ "$(sha256 "$REPO/$f")" = "$LICENSE_SHA256" ] || fail "$f SHA-256 is $(sha256 "$REPO/$f")"
    done
    base_has || return
    base_file .mcp.json "$T/base-mcp.json" || return
    jtrue "$REPO/$P_MCP" '. == $b[0]' --slurpfile b "$T/base-mcp.json" ||
        fail "$P_MCP differs from $BASE_COMMIT's .mcp.json: $(json_diff "$T/base-mcp.json" "$REPO/$P_MCP" .)"
}

s2_ac_17() {
    local f="$REPO/.claude-plugin/marketplace.json"
    require_files "$REPO" .claude-plugin/marketplace.json || return
    jq -e . "$f" >/dev/null 2>&1 || { fail "marketplace.json does not parse"; return; }
    expect_json "$f" "name" '.name == "bigbooks"'
    expect_json "$f" "top-level description" '(.description | type) == "string" and (.description | length) > 0'
    expect_json "$f" "exactly one plugin entry" '(.plugins | type) == "array" and (.plugins | length) == 1'
    expect_json "$f" "entry name" '.plugins[0].name == "bigbooks"'
    expect_json "$f" "entry source" '.plugins[0].source == "./plugins/bigbooks"'
}

s2_ac_18() {
    local f="$REPO/$P_README" s n
    require_files "$REPO" "$P_README" README.md || return
    for s in "## Install" "## What it does" "## Links"; do
        grep -qx -- "$s[[:space:]]*" "$f" || fail "$P_README lacks the heading '$s'"
    done
    for s in "claude plugin marketplace add BigBooksApp/bigbooks-plugin" "claude plugin install bigbooks@bigbooks"; do
        grep -qF -- "$s" "$f" || fail "$P_README lacks '$s'"
    done
    n=$(words_outside_fences "$f")
    [ "$n" -ge 40 ] || fail "$P_README has $n words outside fenced code blocks (at least 40)"
    for s in "For maintainers" "scripts/" "tests/" "listing/"; do
        grep -qF -- "$s" "$f" && fail "$P_README contains '$s'"
    done
    grep -qx -- "## For maintainers[[:space:]]*" "$REPO/README.md" || fail "README.md lacks '## For maintainers'"
    grep -qF -- "scripts/check-listing.sh" "$REPO/README.md" || fail "README.md lacks 'scripts/check-listing.sh'"
}

s2_ac_27() {
    local files
    files=$(repo_files)
    printf '%s\n' "$files" | grep -qxF "$P_README" || { fail "not implemented yet: the tree is not the new layout ($P_README is not tracked)"; return; }
    ac_7
    ac_8
}

# ---- S2-AC-19 to S2-AC-23: build.sh's new rules ---------------------------------------------------------

s2_ac_19() {
    local state n
    fresh extra || return
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/notes.txt"
    build "$COPY" --allow-missing-demo
    expect_build_error "extra plugins/bigbooks/notes.txt" PLUGIN-FILES "$PLUGIN_DIR/notes.txt"
    fresh nomcp || return
    rm "$COPY/$P_MCP"
    build "$COPY" --allow-missing-demo
    expect_build_error "plugins/bigbooks/.mcp.json deleted" PLUGIN-FILES "$P_MCP"
    fresh nonascii || return
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/nötes.txt"
    build "$COPY" --allow-missing-demo
    expect_build_error "extra non-ASCII file name" PLUGIN-FILES "$PLUGIN_DIR/nötes.txt"
    fresh spaced || return
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/LICENSE README.md"
    build "$COPY" --allow-missing-demo
    expect_build_error "extra file named like two expected ones" PLUGIN-FILES "$PLUGIN_DIR/LICENSE README.md"
    # Names git C-quotes in a plain listing (a double quote, a backslash, a tab, a newline), untracked and then committed.
    fresh quoted || return
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/quote\"d.txt"
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/back\\slash.txt"
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/tab$(printf '\t')bed.txt"
    printf 'notes\n' >"$COPY/$PLUGIN_DIR/new
line.txt"
    for state in untracked committed; do
        [ "$state" = committed ] && { commit_copy "$COPY" quoted || return; }
        build "$COPY" --allow-missing-demo
        expect_build_error "extra name with a double quote ($state)" PLUGIN-FILES "$PLUGIN_DIR/quote\"d.txt"
        expect_build_error "extra name with a backslash ($state)" PLUGIN-FILES "$PLUGIN_DIR/back\\slash.txt"
        expect_build_error "extra name with a tab ($state)" PLUGIN-FILES "$PLUGIN_DIR/tab"
        expect_build_error "extra name with a newline ($state)" PLUGIN-FILES "$PLUGIN_DIR/new"
        n=$(count_prefix "$BUILD_ERR" "ERROR PLUGIN-FILES:")
        [ "$n" = 4 ] || fail "four extra quoted names ($state): expected 4 'ERROR PLUGIN-FILES:' lines, got $n (stderr: $(snippet "$BUILD_ERR"))"
    done
    # Symlinks: to a directory, to nothing, and one of the six replaced by a symlink to an identical file.
    fresh symlinks || return
    ln -s ../../scripts "$COPY/$PLUGIN_DIR/tools"
    ln -s nowhere.txt "$COPY/$PLUGIN_DIR/dangling"
    rm "$COPY/$P_LICENSE" && ln -s ../../LICENSE "$COPY/$P_LICENSE"
    for state in untracked committed; do
        [ "$state" = committed ] && { commit_copy "$COPY" symlinks || return; }
        build "$COPY" --allow-missing-demo
        expect_build_error "symlink to a directory ($state)" PLUGIN-FILES "$PLUGIN_DIR/tools"
        expect_build_error "dangling symlink ($state)" PLUGIN-FILES "$PLUGIN_DIR/dangling"
        expect_build_error "$P_LICENSE is a symlink ($state)" PLUGIN-FILES "$P_LICENSE"
    done
}

s2_ac_20() {
    fresh word || return
    python3 -c '
import re, sys
p = sys.argv[1]
t = open(p).read()
m = re.search(r"\b[A-Za-z]{5,}\b", t)
open(p, "w").write(t[: m.start()] + "Zebra" + m.group(0) + t[m.end():])
' "$COPY/$P_README" || { fail "setup: could not change a word"; return; }
    build "$COPY" --allow-missing-demo
    expect_build_error "one word of $P_README changed" README-SYNC
    fresh nomaint || return
    grep -v '^## For maintainers' "$COPY/README.md" >"$T/readme" && mv "$T/readme" "$COPY/README.md"
    build "$COPY" --allow-missing-demo
    expect_build_error "root README without '## For maintainers'" README-SYNC
}

# readmes_with N: both READMEs' user-facing part is N plain words plus a fenced block of ten words (kept in sync).
readmes_with() {
    local i words=""
    i=0
    while [ $i -lt "$1" ]; do words="$words ledger"; i=$((i + 1)); done
    {
        printf '%s\n\n' "${words# }"
        printf '```\nalpha beta gamma delta epsilon zeta eta theta iota kappa\n```\n\n'
        printf '## For maintainers\n\nMaintainer notes.\n'
    } >"$COPY/README.md"
    user_part "$COPY/README.md" >"$COPY/$P_README"
}

s2_ac_21() {
    fresh w39 || return
    readmes_with 39
    build "$COPY" --allow-missing-demo
    expect_build_error "39 words outside code blocks" README-WORDS
    has_line "$BUILD_ERR" "ERROR README-SYNC:" && fail "39 words: README-SYNC fired, so the fixture is out of sync (stderr: $(snippet "$BUILD_ERR"))"
    fresh w40 || return
    readmes_with 40
    build "$COPY" --allow-missing-demo
    has_line "$BUILD_ERR" "ERROR README-WORDS:" && fail "40 words: a README-WORDS error (stderr: $(snippet "$BUILD_ERR"))"
    has_line "$BUILD_ERR" "ERROR README-SYNC:" && fail "40 words: README-SYNC fired, so the fixture is out of sync (stderr: $(snippet "$BUILD_ERR"))"
}

s2_ac_22() {
    fresh byte || return
    { printf 'X'; tail -c +2 "$COPY/$P_LICENSE"; } >"$T/license" && mv "$T/license" "$COPY/$P_LICENSE"
    build "$COPY" --allow-missing-demo
    expect_build_error "one byte of $P_LICENSE changed" LICENSE-SYNC
    fresh gone || return
    rm "$COPY/$P_LICENSE"
    build "$COPY" --allow-missing-demo
    expect_build_error "$P_LICENSE deleted" LICENSE-SYNC
    expect_build_error "$P_LICENSE deleted" PLUGIN-FILES "$P_LICENSE"
}

s2_ac_23() {
    fresh anon || return
    python3 -c '
import sys
p = sys.argv[1]
lines = open(p).read().split("\n")
i = [n for n, l in enumerate(lines) if l.rstrip() == "## For maintainers"][0]
lines[i:i] = ["We anonymize names.", ""]
open(p, "w").write("\n".join(lines))
' "$COPY/README.md" || { fail "setup: README.md has no '## For maintainers' line"; return; }
    user_part "$COPY/README.md" >"$COPY/$P_README"
    build "$COPY" --allow-missing-demo
    expect_build_error "'We anonymize names.' in both READMEs" COPY-FORBIDDEN "$P_README"
}

# ---- S2-AC-24, S2-AC-25: local-marketplace.sh and release.sh in the new layout -------------------------

s2_ac_24() {
    local out="$T/out" busy="$T/busy" before after f got expected
    fresh p || return
    require_files "$COPY" scripts/local-marketplace.sh || return
    mkdir -p "$out"
    (cd "$T" && "$COPY/scripts/local-marketplace.sh" "$STAGING_MCP_URL" "$out") >"$T/lm.out" 2>"$T/lm.err"
    [ $? = 0 ] || fail "empty out-dir: expected exit 0 (stderr: $(snippet "$T/lm.err"))"
    jtrue "$out/.claude-plugin/marketplace.json" '.name == "bigbooks-local"' || fail "marketplace name is not bigbooks-local"
    jtrue "$out/.claude-plugin/marketplace.json" '.plugins[0].source == "./plugins/bigbooks"' || fail "marketplace entry source is not ./plugins/bigbooks"
    jtrue "$out/$P_MCP" '.mcpServers.bigbooks.url == $u' --arg u "$STAGING_MCP_URL" || fail "$P_MCP URL is not the staging URL"
    for f in "$P_SKILL" "$P_ICON" "$P_README" "$P_LICENSE" "$P_PLUGIN"; do
        cmp -s "$out/$f" "$COPY/$f" || fail "$f is not byte-identical to the tracked one"
    done
    got=$(cd "$out" && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ')
    expected=$(printf '%s\n' .claude-plugin/marketplace.json "$PLUGIN_FILES" | LC_ALL=C sort | tr '\n' ' ')
    [ "$got" = "$expected" ] || fail "the output's files are: $got (expected: $expected)"
    [ -z "$(git -C "$COPY" status --porcelain)" ] || fail "the repo is dirty afterwards: $(git -C "$COPY" status --porcelain | tr '\n' '|')"

    mkdir -p "$busy"
    printf 'keep me\n' >"$busy/keep.txt"
    before=$(cd "$busy" && ls -A && cat keep.txt)
    (cd "$T" && "$COPY/scripts/local-marketplace.sh" "$STAGING_MCP_URL" "$busy") >"$T/lm2.out" 2>"$T/lm2.err"
    [ $? = 2 ] || fail "non-empty out-dir: expected exit 2"
    after=$(cd "$busy" && ls -A && cat keep.txt)
    [ "$before" = "$after" ] || fail "non-empty out-dir was changed"
}

s2_ac_25() {
    local head
    release_repo bump 1.0.0 "https://example.com/demo.mp4" || return
    head=$(git -C "$RR" rev-parse HEAD)
    release 1.0.1
    [ "$RELEASE_RC" = 0 ] || fail "release.sh 1.0.1: expected exit 0, got $RELEASE_RC (stderr: $(snippet "$T/release.err"))"
    [ "$(jq -r .version "$RR/$P_PLUGIN" 2>/dev/null)" = "1.0.1" ] || fail "$P_PLUGIN version is $(jq -r .version "$RR/$P_PLUGIN" 2>&1)"
    [ "$(git -C "$RR" log -1 --format=%s)" = "Release 1.0.1" ] || fail "HEAD subject is '$(git -C "$RR" log -1 --format=%s)'"
    [ "$(git -C "$RR" rev-parse -q --verify 'v1.0.1^{commit}')" = "$(git -C "$RR" rev-parse HEAD)" ] || fail "tag v1.0.1 missing or not at HEAD"
    [ "$(git --git-dir="$ORIGIN" rev-parse main)" = "$head" ] || fail "origin main moved: something was pushed"
    [ -z "$(git --git-dir="$ORIGIN" tag -l)" ] || fail "origin got a tag: something was pushed"
}

# ---- S2-AC-26: the whole suite ------------------------------------------------------------------------

# Every id the first spec's suite printed on 2026-12-05; none may disappear.
FIRST_SPEC_IDS="AC-1 AC-2 AC-3 AC-4 AC-5 AC-6 AC-7 AC-8 AC-9 AC-10 AC-11 AC-12 AC-13 AC-14 AC-15 AC-16 AC-17 AC-18 AC-19
AC-20 AC-21 AC-22 AC-23 AC-24 AC-25 AC-26 AC-27 AC-28 AC-29 AC-30 AC-31 AC-32 AC-33 AC-34 AC-35 AC-36 AC-37 AC-38
A8-JSON A8-SKILL-FRONTMATTER A8-SKILL-SECTIONS A8-SKILL-YAML A8-TERMS-MISSING A8-CAPABILITIES A8-STALE-ZIP"

s2_ac_26() {
    local ids id results="$RESULTS" all=1
    ids=$(grep -E '^run_test ' "$TESTS_DIR/run.sh" | cut -d' ' -f2 | grep -vx 'S2-AC-26')
    for id in $FIRST_SPEC_IDS; do
        printf '%s\n' "$ids" | grep -qxF "$id" || fail "tests/run.sh no longer runs $id"
    done
    for id in $ids; do grep -qE "^(ok|not ok) $id " "$results" 2>/dev/null || all=0; done
    if [ "$all" = 0 ]; then
        # Run on its own (or with a selection): run every other test in a child run.
        "$TESTS_DIR/run.sh" $ids >"$T/full.out" 2>&1
        results="$T/full.out"
        case "$(tail -n 1 "$T/full.out")" in *", 0 failed") ;; *) fail "the child run's last line is '$(tail -n 1 "$T/full.out")'" ;; esac
    else
        [ "$FAILED" = 0 ] || fail "$FAILED test(s) failed in this run:$FAILED_IDS"
    fi
    for id in $ids; do
        grep -qE "^ok $id " "$results" || fail "no 'ok $id' line"
    done
}

# ---- S3-*: third spec (2026-12-06, workflow-only skill and routing guidance on the server, big-books#760) ---
#
# The third spec's AC-14 to AC-29 are its bigbooks-plugin criteria; here they are S3-AC-<n>. Its AC-1 to AC-13 and
# AC-31 are big-books tests, and AC-30 is a manual staging probe. The SKILL.md content checks are in
# tests/fixtures/skill_checks.py.

# The bigbooks-plugin tree the third spec was written against.
S3_BASE_COMMIT=2f9bea1
SKILL_CHECKS="$TESTS_DIR/fixtures/skill_checks.py"
S3_DESCRIPTION="Use when the user wants to work through a multi-step job in their BigBooks books: a month-end review, a budget check, building a budget, debt payoff, comparing scenarios, reconciling an account with its bank or brokerage, or cleaning up duplicate transactions. Covers choosing whose books are acting, reading before writing, and what to do when a call is refused."
# The names S3-AC-17 requires SKILL.md to name (backticked).
S3_REQUIRED_TOOLS="get_acting_party set_acting_party get_party_members get_month_end_projection get_budget_performance
plan_debt_payoff compare_scenarios autofill_budgets save_category_budget search_accounts
reconcile_bank_account link_bank_transaction reconcile_investment_account
find_duplicate_journals merge_journals check_transfer_pairs repair_transfer_pairs"

s3_base_has() {
    git -C "$REPO" cat-file -e "$S3_BASE_COMMIT^{commit}" 2>/dev/null ||
        { fail "setup: commit $S3_BASE_COMMIT is not in this clone (shallow? CI needs actions/checkout with fetch-depth: 0)"; return 1; }
}

# skill_check CHECK ARGS...: run one check of skill_checks.py; each line it prints is a failure.
skill_check() {
    local m
    python3 "$SKILL_CHECKS" "$@" >"$T/skill-check.out" 2>"$T/skill-check.err" ||
        { fail "setup: skill_checks.py $1 exited non-zero: $(snippet "$T/skill-check.err")"; return; }
    while IFS= read -r m; do fail "$m"; done <"$T/skill-check.out"
}

# expect_build_rule LABEL RULE [NAME]: a non-zero exit and an "ERROR RULE:" stderr line, naming NAME as a whole word.
expect_build_rule() {
    local label=$1 rule=$2
    [ "$BUILD_RC" != 0 ] || fail "$label: expected a non-zero exit, got 0 (the build passed)"
    if [ $# -ge 3 ]; then
        grep -E "^ERROR $rule:" "$BUILD_ERR" 2>/dev/null | grep -Eq "(^|[^A-Za-z0-9_])$3([^A-Za-z0-9_]|\$)" ||
            fail "$label: no stderr line starting 'ERROR $rule:' naming $3 (stderr: $(snippet "$BUILD_ERR"))"
    else
        has_line "$BUILD_ERR" "ERROR $rule:" || fail "$label: no stderr line starting 'ERROR $rule:' (stderr: $(snippet "$BUILD_ERR"))"
    fi
}

# append_skill_line DIR LINE: LINE appended to the copy's SKILL.md as a line of its own.
append_skill_line() { printf '\n%s\n' "$2" >>"$1/$P_SKILL"; }

s3_ac_14() {
    local f="$REPO/listing/tools-referenced.txt"
    require_files "$REPO" listing/tools-referenced.txt || return
    printf '%s\n' "$REFERENCED_TOOLS" >"$T/expected.txt"
    cmp -s "$T/expected.txt" "$f" ||
        fail "listing/tools-referenced.txt is not the 28 lines of B2: $(diff "$T/expected.txt" "$f" | head -c 600 | tr '\n' '|')"
    LC_ALL=C sort -u "$f" | cmp -s - "$f" || fail "LC_ALL=C sort -u of listing/tools-referenced.txt differs from the file"
    [ "$(wc -l <"$f" | tr -d ' ')" = 28 ] || fail "listing/tools-referenced.txt has $(wc -l <"$f" | tr -d ' ') lines, expected 28"
    grep -q "$(printf '\r')" "$f" && fail "listing/tools-referenced.txt contains a carriage return"
}

s3_ac_15() {
    require_files "$REPO" "$P_SKILL" || return
    skill_check front "$REPO/$P_SKILL" "$S3_DESCRIPTION"
}

s3_ac_16() {
    require_files "$REPO" "$P_SKILL" || return
    skill_check headings "$REPO/$P_SKILL"
}

s3_ac_17() {
    require_files "$REPO" "$P_SKILL" || return
    printf '%s\n' "$REFERENCED_TOOLS" >"$T/listed.txt"
    printf '%s\n' $S3_REQUIRED_TOOLS >"$T/required.txt"
    skill_check tokens "$REPO/$P_SKILL" "$T/listed.txt" "$T/required.txt"
}

s3_ac_18() {
    require_files "$REPO" "$P_SKILL" || return
    skill_check reconcile "$REPO/$P_SKILL"
}

s3_ac_19() {
    require_files "$REPO" "$P_SKILL" || return
    skill_check duplicates "$REPO/$P_SKILL"
    # The check itself: a second BANK_REPORTED instruction, in a later list item or a paragraph, must fail it, and so
    # must a paragraph that keeps them all but counts exactly two.
    local added
    for added in "6. Merge a \`BANK_REPORTED\` group with \`merge_journals\`." \
        "Merge a \`BANK_REPORTED\` group with \`merge_journals\`." \
        "A \`BANK_REPORTED\` group holds two transactions: keep them all, and never merge or archive one."; do
        awk -v add="$added" \
            '/^Merging and re-pairing replace/ { print add; print "" } { print }' "$REPO/$P_SKILL" >"$T/mutated.md"
        cmp -s "$T/mutated.md" "$REPO/$P_SKILL" && fail "setup: the mutation changed nothing"
        python3 "$TESTS_DIR/fixtures/skill_checks.py" duplicates "$T/mutated.md" 2>&1 |
            grep -qF "$added" || fail "the duplicates check passes '$added'"
    done
}

s3_ac_20() {
    require_files "$REPO" "$P_SKILL" || return
    skill_check budget "$REPO/$P_SKILL"
}

s3_ac_21() {
    require_files "$REPO" "$P_SKILL" || return
    s3_base_has || return
    git -C "$REPO" show "$S3_BASE_COMMIT:$P_SKILL" >"$T/base-skill.md" 2>"$T/base-show.err" ||
        { fail "setup: git show $S3_BASE_COMMIT:$P_SKILL failed: $(snippet "$T/base-show.err")"; return; }
    skill_check unchanged "$REPO/$P_SKILL" "$T/base-skill.md"
}

s3_ac_22() {
    local version zip
    fresh p || return
    version=$(jq -r .version "$COPY/$P_PLUGIN")
    build "$COPY" --allow-missing-demo
    [ "$BUILD_RC" = 0 ] || fail "pristine build: expected exit 0, got $BUILD_RC (stderr: $(snippet "$BUILD_ERR"))"
    [ "$(tail -n 1 "$BUILD_OUT")" = "BUILT dist/bigbooks-openai-$version.zip" ] ||
        fail "last stdout line is '$(tail -n 1 "$BUILD_OUT")', expected 'BUILT dist/bigbooks-openai-$version.zip'"
    zip=$(zip_of "$COPY" "$version")
    [ -f "$zip" ] || { fail "no dist/bigbooks-openai-$version.zip"; return; }
    unzip -p "$zip" skills/bigbooks/SKILL.md >"$T/zip-skill.md" 2>/dev/null
    [ -s "$T/zip-skill.md" ] && cmp -s "$T/zip-skill.md" "$REPO/$P_SKILL" ||
        fail "the ZIP's skills/bigbooks/SKILL.md is not byte-identical to the checkout's"
}

s3_ac_23() {
    local name f
    # A backticked name the list does not hold fails the build, with or without an underscore; calculate is a
    # published tool, which does not exempt it.
    for name in calculate nosuchtool no_such_tool; do
        fresh "unlisted-$name" || return
        append_skill_line "$COPY" "Use \`$name\` for sums."
        build "$COPY" --allow-missing-demo
        expect_build_rule "\`$name\` appended, not listed" TOOLS-REFERENCED "$name"
    done
    fresh listed || return
    append_skill_line "$COPY" 'Use `calculate` for sums.'
    f="$COPY/listing/tools-referenced.txt"
    { cat "$f"; printf 'calculate\n'; } | LC_ALL=C sort >"$f.tmp" && mv "$f.tmp" "$f"
    build "$COPY" --allow-missing-demo
    [ "$BUILD_RC" = 0 ] || fail "\`calculate\` appended and listed: expected exit 0, got $BUILD_RC (stderr: $(snippet "$BUILD_ERR"))"
    fresh camel || return
    append_skill_line "$COPY" 'Read `likelyMatches` first, and fold a `DOUBLE_BOOKED` group.'
    build "$COPY" --allow-missing-demo
    [ "$BUILD_RC" = 0 ] || fail "\`likelyMatches\` and \`DOUBLE_BOOKED\` appended: expected exit 0, got $BUILD_RC (stderr: $(snippet "$BUILD_ERR"))"
}

# swap_headings FILE A B: the "## A" and "## B" heading lines trade places (their sections' text stays put).
swap_headings() {
    python3 -c '
import sys
p, a, b = sys.argv[1], "## " + sys.argv[2], "## " + sys.argv[3]
lines = open(p).read().split("\n")
ia = [i for i, l in enumerate(lines) if l.rstrip() == a]
ib = [i for i, l in enumerate(lines) if l.rstrip() == b]
if not ia or not ib:
    sys.exit("no heading line %r or %r" % (a, b))
lines[ia[0]], lines[ib[0]] = lines[ib[0]], lines[ia[0]]
open(p, "w").write("\n".join(lines))
' "$@"
}

s3_ac_24() {
    local pair
    fresh removed || return
    grep -q '^## Reconcile an account[[:space:]]*$' "$COPY/$P_SKILL" ||
        fail "SKILL.md has no '## Reconcile an account' heading yet, so removing it changes nothing"
    grep -v '^## Reconcile an account[[:space:]]*$' "$COPY/$P_SKILL" >"$T/skill" && mv "$T/skill" "$COPY/$P_SKILL"
    build "$COPY" --allow-missing-demo
    expect_build_rule "'## Reconcile an account' removed" SKILL-SECTIONS
    for pair in "Reconcile an account|Clean up duplicates" "Month-end review|Budget check"; do
        fresh "swap$(printf '%s' "$pair" | tr -dc 'a-z')" || return
        swap_headings "$COPY/$P_SKILL" "${pair%%|*}" "${pair#*|}" 2>"$T/swap.err" ||
            fail "setup: could not swap '${pair%%|*}' and '${pair#*|}': $(snippet "$T/swap.err")"
        build "$COPY" --allow-missing-demo
        expect_build_rule "'${pair%%|*}' and '${pair#*|}' swapped" SKILL-SECTIONS
    done
    fresh whatyoucando || return
    append_skill_line "$COPY" '## What you can do'
    build "$COPY" --allow-missing-demo
    expect_build_rule "'## What you can do' added" SKILL-SECTIONS
}

# s3_clone NAME VERSION: a git clone of the checkout (full history, so the base commits are there) whose main holds
# the checkout's files (tracked plus untracked, non-ignored; work not yet committed included) with plugin.json's
# version set to VERSION and committed (sets CLONE).
s3_clone() {
    local d="$T/$1" f
    (
        git clone -q --no-hardlinks "$REPO" "$d" &&
            cd "$d" &&
            git checkout -q -B main &&
            git config user.name "Plugin Tests" &&
            git config user.email "tests@example.invalid" &&
            git config commit.gpgsign false &&
            git config tag.gpgSign false &&
            git rm -rq --cached . && git ls-files -co --exclude-standard -z | xargs -0 rm -f
    ) >"$T/$1.clone.log" 2>&1 || { fail "setup: could not clone the checkout: $(snippet "$T/$1.clone.log")"; return 1; }
    (cd "$REPO" && git ls-files -co --exclude-standard -z) >"$T/.files-$1"
    while IFS= read -r -d '' f; do
        [ -f "$REPO/$f" ] || continue
        mkdir -p "$d/$(dirname "$f")"
        cp -p "$REPO/$f" "$d/$f"
    done <"$T/.files-$1"
    sed -E "s/^([[:space:]]*\"version\":[[:space:]]*\")[^\"]*(\")/\\1$2\\2/" "$d/$P_PLUGIN" >"$d/$P_PLUGIN.tmp" &&
        mv "$d/$P_PLUGIN.tmp" "$d/$P_PLUGIN"
    [ "$(jq -r .version "$d/$P_PLUGIN" 2>/dev/null)" = "$2" ] || { fail "setup: could not set the clone's version to $2"; return 1; }
    (cd "$d" && git add -A && git commit -q -m "fixture: the checkout at version $2") >"$T/$1.commit.log" 2>&1 ||
        { fail "setup: could not commit the clone: $(snippet "$T/$1.commit.log")"; return 1; }
    CLONE=$d
}

# suite_ids FILE: the ids FILE's runner runs, less this test and S2-AC-26 (each runs the suite itself).
suite_ids() { grep -E '^run_test ' "$1" | cut -d' ' -f2 | grep -vx -e 'S3-AC-25' -e 'S2-AC-26'; }

# expect_suite_passed LABEL RC OUT: the run exited 0 and its summary line says 0 failed.
expect_suite_passed() {
    [ "$2" = 0 ] || fail "$1: tests/run.sh exited $2 (failed:$(grep -E '^not ok ' "$3" | cut -d' ' -f3 | tr '\n' ' '))"
    grep -Eq '^[0-9]+ tests, [0-9]+ passed, 0 failed$' "$3" || fail "$1: no '<n> tests, <n> passed, 0 failed' line (last line: $(tail -n 1 "$3"))"
}

s3_ac_25() {
    local v pids="" pid id ids all=1
    # Version 1.0.1 and 2.3.4, each in its own clone, run side by side.
    for v in 1.0.1 2.3.4; do
        s3_clone "v$v" "$v" || return
        ("$CLONE/tests/run.sh" $(suite_ids "$CLONE/tests/run.sh") >"$T/run-$v.out" 2>&1; echo $? >"$T/run-$v.rc") &
        pids="$pids $!"
    done
    for pid in $pids; do wait "$pid"; done
    for v in 1.0.1 2.3.4; do
        expect_suite_passed "version $v" "$(cat "$T/run-$v.rc" 2>/dev/null)" "$T/run-$v.out"
    done
    # The unmodified checkout: this run's results when every other test ran in it, else a child run.
    ids=$(suite_ids "$TESTS_DIR/run.sh")
    for id in $ids; do grep -qE "^(ok|not ok) $id " "$RESULTS" 2>/dev/null || all=0; done
    if [ "$all" = 0 ]; then
        "$TESTS_DIR/run.sh" $ids >"$T/run-checkout.out" 2>&1
        expect_suite_passed "unmodified checkout" "$?" "$T/run-checkout.out"
    else
        for id in $ids; do grep -qE "^ok $id " "$RESULTS" || fail "unmodified checkout: $id failed in this run"; done
    fi
}

s3_ac_26() {
    release_repo s3release 1.0.0 "https://example.com/demo.mp4" || return
    release 1.0.1
    [ "$RELEASE_RC" = 0 ] || fail "release.sh 1.0.1: expected exit 0, got $RELEASE_RC (stderr: $(snippet "$T/release.err"))"
    [ "$(version_of)" = "1.0.1" ] || fail "release.sh 1.0.1: plugin.json version is $(version_of)"
    [ -n "$(git -C "$RR" rev-parse -q --verify refs/tags/v1.0.1)" ] || fail "release.sh 1.0.1: no tag v1.0.1"
    [ -f "$RR/dist/bigbooks-openai-1.0.1.zip" ] || fail "release.sh 1.0.1: no dist/bigbooks-openai-1.0.1.zip"
}

# stub_tool_names FILE: every tool name the running stub's tools/list publishes (all pages), one per line.
stub_tool_names() {
    local out=$1 cursor="" page=0 req
    : >"$out"
    curl -s --noproxy '*' -o "$T/init.json" -H 'Authorization: Bearer tok-123' -H 'Content-Type: application/json' \
        -H 'Accept: application/json, text/event-stream' \
        --data '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"tests","version":"0"}}}' \
        "$STUB_URL" || { fail "setup: initialize against the stub failed"; return 1; }
    while :; do
        page=$((page + 1))
        if [ -n "$cursor" ]; then
            req=$(jq -cn --arg c "$cursor" --argjson id $((page + 1)) '{jsonrpc: "2.0", id: $id, method: "tools/list", params: {cursor: $c}}')
        else
            req='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
        fi
        curl -s --noproxy '*' -o "$T/page.json" -H 'Authorization: Bearer tok-123' -H "Mcp-Session-Id: $STUB_SESSION_ID" \
            -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' --data "$req" "$STUB_URL" ||
            { fail "setup: tools/list against the stub failed"; return 1; }
        jq -r '.result.tools[].name' "$T/page.json" >>"$out" 2>/dev/null || { fail "setup: tools/list page $page: $(snippet "$T/page.json")"; return 1; }
        cursor=$(jq -r '.result.nextCursor // empty' "$T/page.json")
        [ -n "$cursor" ] && [ "$page" -lt 20 ] || break
    done
}

s3_ac_27() {
    local name others
    require_files "$REPO" tests/stub_server.py || return
    grep -qF "tools-referenced" "$TESTS_DIR/stub_server.py" && fail "tests/stub_server.py contains 'tools-referenced'"
    start_stub "" || return
    stub_tool_names "$T/published.txt" || return
    for name in $REFERENCED_TOOLS; do
        grep -qxF "$name" "$T/published.txt" || fail "the stub does not publish $name"
    done
    printf '%s\n' "$REFERENCED_TOOLS" >"$T/b2.txt"
    others=$(grep -vxF -f "$T/b2.txt" "$T/published.txt" | tr '\n' ' ')
    [ -n "$others" ] || fail "the stub publishes no tool outside the 28 names of B2"
    stop_stub
}

s3_ac_28() {
    local tokens="$T/token" f
    need_check_server || return
    printf 'tok-123\n' >"$tokens"
    start_stub "" || return
    check_server "$STUB_URL" --token-file "$tokens"
    expect_status C13 PASS
    fresh typo || return
    f="$COPY/listing/tools-referenced.txt"
    grep -qxF reconcile_bank_account "$f" ||
        fail "listing/tools-referenced.txt has no reconcile_bank_account line to misspell"
    sed 's/^reconcile_bank_account$/reconcile_bank_acount/' "$f" | LC_ALL=C sort >"$f.tmp" && mv "$f.tmp" "$f"
    CHECK_SCRIPT="$COPY/scripts/check-server.sh"
    check_server "$STUB_URL" --token-file "$tokens"
    CHECK_SCRIPT=""
    expect_status C13 FAIL reconcile_bank_acount
    stop_stub
}

s3_ac_29() {
    local f v
    s3_base_has || return
    for f in listing/listing.json listing/openai-review.json listing/forbidden-terms.txt README.md "$P_README" \
        "$P_ICON" LICENSE "$P_LICENSE" "$P_MCP" .claude-plugin/marketplace.json; do
        git -C "$REPO" show "$S3_BASE_COMMIT:$f" >"$T/base-file" 2>/dev/null || { fail "setup: git show $S3_BASE_COMMIT:$f failed"; continue; }
        # big-books #816 renamed get_liability_statistics to get_statistics in the one test case that triggers it.
        [ "$f" = listing/openai-review.json ] && sed -i.bak 's/"get_liability_statistics"/"get_statistics"/' "$T/base-file"
        cmp -s "$T/base-file" "$REPO/$f" || fail "$f is not byte-identical to $S3_BASE_COMMIT's"
    done
    # plugin.json: byte-identical, its version string aside (a release moves it, and S3-AC-25 has the suite pass at
    # any version; neither PR of the third spec changes it, D5).
    v=$(jq -r .version "$REPO/$P_PLUGIN" 2>/dev/null)
    git -C "$REPO" show "$S3_BASE_COMMIT:$P_PLUGIN" 2>/dev/null |
        sed -E "s/^([[:space:]]*\"version\":[[:space:]]*\")[^\"]*(\")/\\1$v\\2/" >"$T/base-plugin.json"
    cmp -s "$T/base-plugin.json" "$REPO/$P_PLUGIN" ||
        fail "$P_PLUGIN is not byte-identical to $S3_BASE_COMMIT's beyond its version: $(diff "$T/base-plugin.json" "$REPO/$P_PLUGIN" | head -c 400 | tr '\n' '|')"
    # No forbidden term where COPY-FORBIDDEN looks: a pristine build reports none.
    fresh p || return
    build "$COPY" --allow-missing-demo
    has_line "$BUILD_ERR" "ERROR COPY-FORBIDDEN:" && fail "the pristine build reports COPY-FORBIDDEN: $(grep '^ERROR COPY-FORBIDDEN:' "$BUILD_ERR" | tr '\n' '|')"
}

# ---- runner ------------------------------------------------------------------------------------------

SELECTED=" $* "
RESULTS="$TMPROOT/results"
TOTAL=0
FAILED=0
FAILED_IDS=""

run_test() {
    local id=$1 title=$2 fn=$3 log
    if [ "$SELECTED" != "  " ]; then case "$SELECTED" in *" $id "*) ;; *) return ;; esac; fi
    TOTAL=$((TOTAL + 1))
    T="$TMPROOT/$id"
    mkdir -p "$T"
    log="$TMPROOT/$id.log"
    (
        trap stop_stub EXIT
        cd "$T" || exit 1
        FAILS=0
        "$fn"
        [ "$FAILS" = 0 ]
    ) >"$log" 2>&1
    if [ $? = 0 ]; then
        echo "ok $id $title"
        echo "ok $id $title" >>"$RESULTS"
    else
        FAILED=$((FAILED + 1))
        FAILED_IDS="$FAILED_IDS $id"
        echo "not ok $id $title"
        echo "not ok $id $title" >>"$RESULTS"
        sed -e 's/^/    /' "$log"
    fi
}

run_test AC-1 "plugins/bigbooks/.claude-plugin/plugin.json" ac_1
run_test AC-2 ".claude-plugin/marketplace.json" ac_2
run_test AC-3 "plugins/bigbooks/.mcp.json names prod" ac_3
run_test AC-4 "plugins/bigbooks/assets/icon.png is big-books' icon-512.png" ac_4
run_test AC-5 "listing/tools-referenced.txt" ac_5
run_test AC-6 "SKILL.md front matter, sections, tool names" ac_6
run_test AC-7 "no forbidden copy terms in tracked files" ac_7
run_test AC-8 "no secrets in tracked files" ac_8
run_test AC-9 "listing/listing.json as committed" ac_9
run_test AC-10 "build: pristine copy" ac_10
run_test AC-11 "build: ZIP plugin.json" ac_11
run_test AC-12 "build: ZIP mcp.json, SKILL.md, icon" ac_12
run_test AC-13 "build: reproducible" ac_13
run_test AC-14 "build: shortDescription 31" ac_14
run_test AC-15 "build: shortDescription 30" ac_15
run_test AC-16 "build: longDescription 2001 / 2000" ac_16
run_test AC-17 "build: defaultPrompts limits" ac_17
run_test AC-18 "build: categories, tagline, displayName limits" ac_18
run_test AC-19 "build: http URL" ac_19
run_test AC-20 "build: slug, required field" ac_20
run_test AC-21 "build: supportEmail, brandColor" ac_21
run_test AC-22 "build: forbidden copy" ac_22
run_test AC-23 "build: review test cases" ac_23
run_test AC-24 "build: demo recording URL" ac_24
run_test AC-25 "build: secret keys" ac_25
run_test AC-26 "build: tool references" ac_26
run_test AC-27 "build: manifest version, sync, name" ac_27
run_test AC-28 "build: .mcp.json URL" ac_28
run_test AC-29 "build: icon checks" ac_29
run_test AC-30 "build: every failure reported" ac_30
run_test A8-JSON "build: unparseable JSON (rule JSON)" a8_json
run_test A8-SKILL-FRONTMATTER "build: SKILL.md name (rule SKILL-FRONTMATTER)" a8_skill_frontmatter
run_test A8-SKILL-SECTIONS "build: SKILL.md sections (rule SKILL-SECTIONS)" a8_skill_sections
run_test A8-SKILL-YAML "build: unquoted SKILL.md description (rule SKILL-FRONTMATTER)" a8_skill_yaml
run_test A8-TERMS-MISSING "build: missing forbidden-terms.txt fails closed (rule COPY-FORBIDDEN)" a8_terms_missing
run_test A8-CAPABILITIES "build: 21 capabilities (rule LISTING-LENGTH)" a8_capabilities
run_test A8-STALE-ZIP "build: a failed build deletes that version's ZIP" a8_stale_zip
run_test AC-31 "check-server: default stub" ac_31
run_test AC-32 "check-server: one behavior switched per run" ac_32
run_test AC-33 "check-server: OpenAI challenge" ac_33
run_test AC-34 "check-server: authenticated tools/list" ac_34
run_test AC-35 "check-server: usage errors and timeout" ac_35
run_test AC-36 "local-marketplace.sh" ac_36
run_test AC-37 "release.sh" ac_37
run_test AC-38 "workflows (static)" ac_38
run_test S2-AC-1 "supportUrl is the issues page; manifests otherwise as in 30033bb" s2_ac_1
run_test S2-AC-2 "Support line in both READMEs; old support URL gone" s2_ac_2
run_test S2-AC-3 "build: ZIP changes only in supportURL" s2_ac_3
run_test S2-AC-4 "build: old supportUrl in the listing only (MANIFEST-SYNC)" s2_ac_4
run_test S2-AC-6 "check-listing: all five URLs live" s2_ac_6
run_test S2-AC-7 "check-listing: redirect not followed" s2_ac_7
run_test S2-AC-8 "check-listing: 404" s2_ac_8
run_test S2-AC-9 "check-listing: not an https:// URL" s2_ac_9
run_test S2-AC-10 "check-listing: fragment not sent" s2_ac_10
run_test S2-AC-11 "check-listing: server never answers" s2_ac_11
run_test S2-AC-12 "check-listing: usage errors" s2_ac_12
run_test S2-AC-13 "check-listing: plain GETs, no credentials" s2_ac_13
run_test S2-AC-14 "contract.yml: listing job" s2_ac_14
run_test S2-AC-15 "plugins/bigbooks holds exactly six files" s2_ac_15
run_test S2-AC-16 "moved files unchanged" s2_ac_16
run_test S2-AC-17 "marketplace.json points at ./plugins/bigbooks" s2_ac_17
run_test S2-AC-18 "plugin README is user-facing; root README keeps maintainers" s2_ac_18
run_test S2-AC-19 "build: PLUGIN-FILES" s2_ac_19
run_test S2-AC-20 "build: README-SYNC" s2_ac_20
run_test S2-AC-21 "build: README-WORDS 39 / 40" s2_ac_21
run_test S2-AC-22 "build: LICENSE-SYNC" s2_ac_22
run_test S2-AC-23 "build: COPY-FORBIDDEN scans the plugin README" s2_ac_23
run_test S2-AC-24 "local-marketplace.sh writes the plugins/bigbooks layout" s2_ac_24
run_test S2-AC-25 "release.sh bumps plugins/bigbooks/.claude-plugin/plugin.json" s2_ac_25
run_test S2-AC-27 "no forbidden terms or secrets on the new tree" s2_ac_27
run_test S2-AC-28 "ci.yml: triggers, both validate commands" s2_ac_28
run_test S3-AC-14 "listing/tools-referenced.txt is the 28 names of B2" s3_ac_14
run_test S3-AC-15 "SKILL.md front matter: name, B1 description; at most 300 lines" s3_ac_15
run_test S3-AC-16 "SKILL.md: the nine headings of B1, no 'What you can do'" s3_ac_16
run_test S3-AC-17 "SKILL.md: backticked tool names within the 30, the required ones present" s3_ac_17
run_test S3-AC-18 "SKILL.md: Reconcile an account, bank and brokerage apart" s3_ac_18
run_test S3-AC-19 "SKILL.md: Clean up duplicates, the four kinds" s3_ac_19
run_test S3-AC-20 "SKILL.md: Build a budget" s3_ac_20
run_test S3-AC-21 "SKILL.md: unchanged sections as in 2f9bea1" s3_ac_21
run_test S3-AC-22 "build: pristine checkout at its own version" s3_ac_22
run_test S3-AC-23 "build: TOOLS-REFERENCED covers single-word names" s3_ac_23
run_test S3-AC-24 "build: SKILL-SECTIONS expects the nine headings" s3_ac_24
run_test S3-AC-26 "release.sh 1.0.1 without --push" s3_ac_26
run_test S3-AC-27 "stub_server.py keeps its own list: the 30 plus others" s3_ac_27
run_test S3-AC-28 "check-server: C13 names a misspelled listed tool" s3_ac_28
run_test S3-AC-29 "listing copy, manifests, READMEs, icon, LICENSE as in 2f9bea1" s3_ac_29
run_test S3-AC-25 "the suite passes at versions 1.0.1 and 2.3.4 and unmodified (second to last)" s3_ac_25
run_test S2-AC-26 "the whole suite passes, every id kept (last)" s2_ac_26

echo
echo "$TOTAL tests, $((TOTAL - FAILED)) passed, $FAILED failed"
[ -z "$FAILED_IDS" ] || echo "failed:$FAILED_IDS"
[ "$FAILED" = 0 ]
