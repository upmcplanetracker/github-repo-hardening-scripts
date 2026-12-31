#!/usr/bin/env bash
# run-tests.sh — offline tests for harden-github using tests/fake-gh (no network, no token).
# Usage: tests/run-tests.sh            exit 0 when every test passes
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/harden-github"
PASS=0 FAIL=0
T="" OUT="" RC=0
SCRIPT_ARGS=()                   # extra arguments for interrupt()
# Minimal protection response that satisfies the baseline.
COMPLIANT='{"enforce_admins":{"enabled":true},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'

# setup — fresh fixture dir with gh + sleep shims on PATH and a compliant public repo o/r.
setup() {
    T=$(mktemp -d)
    mkdir -p "$T/bin"
    cp "$ROOT/tests/fake-gh" "$T/bin/gh"
    printf '#!/bin/sh\necho "$@" >>"%s/sleeps"\n' "$T" >"$T/bin/sleep"
    chmod +x "$T/bin/gh" "$T/bin/sleep"
    : >"$T/routes"
    : >"$T/calls"
    echo "o/r" >"$T/repo_list"
    route GET user 200 '{"login":"tester"}'
    route GET repos/o/r 200 "$(repo_json)"
    route GET repos/o/r/branches/main 200 '{"name":"main"}'
    route GET repos/o/r/branches/main/protection 200 \
        "$COMPLIANT"
    route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
    route GET repos/o/r/vulnerability-alerts 204 ''
    route GET repos/o/r/automated-security-fixes 200 '{"enabled":true,"paused":false}'
    route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 200 '{"name":"dependabot.yml"}'
    route GET repos/o/r/code-scanning/default-setup 200 '{"state":"configured","query_suite":"default"}'
    route GET repos/o/r/actions/permissions 200 '{"enabled":true,"allowed_actions":"all","sha_pinning_required":false}'
    route GET repos/o/r/actions/permissions/workflow 200 \
        '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
    route GET repos/o/r/actions/permissions/fork-pr-contributor-approval 200 \
        '{"approval_policy":"all_external_contributors"}'
    route GET repos/o/r/immutable-releases 200 '{"enabled":true,"enforced_by_owner":false}'
}

teardown() { rm -rf "$T"; }

# repo_json [JQ_UPDATE] — repository metadata for o/r, optionally modified by a jq expression.
repo_json() {
    jq -c "${1:-.}" <<'EOF'
{"full_name":"o/r","owner":{"type":"User"},"archived":false,"fork":false,"private":false,"default_branch":"main","permissions":{"admin":true},
 "security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"},
 "secret_scanning_validity_checks":{"status":"enabled"},"secret_scanning_non_provider_patterns":{"status":"enabled"},
 "dependabot_security_updates":{"status":"disabled"}}}
EOF
}

# route METHOD PATH STATUS BODY — replace all responses for METHOD PATH with this one.
route() {
    awk -F'\t' -v m="$1" -v p="$2" '!($1 == m && $2 == p)' "$T/routes" >"$T/routes.new"
    mv "$T/routes.new" "$T/routes"
    seq_route "$@"
}

# seq_route METHOD PATH STATUS BODY — append a response (served in order after earlier ones).
seq_route() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$T/routes"; }

# tree PATH... — files on the default branch, as the git trees API lists them. "x:PATH" = executable.
tree() {
    route GET 'repos/o/r/git/trees/main?recursive=1' 200 "$(printf '%s\n' "$@" | jq -Rnc '{truncated: false, tree: [
        inputs | select(. != "") | {type: "blob", mode: (if startswith("x:") then "100755" else "100644" end), path: ltrimstr("x:")}]}')"
}

# file PATH TEXT — contents of a file on the default branch.
file() {
    route GET "repos/o/r/contents/$1?ref=main" 200 "$(jq -nc --arg t "$2" '{sha: "0ld", content: ($t + "\n" | @base64)}')"
}

run() {
    OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" "$SCRIPT" "$@" 2>&1 </dev/null)
    RC=$?
}

writes() { grep -Ev '^(GET|LIST) ' "$T/calls" || true; }
calls_matching() { grep -cE "$1" "$T/calls" || true; }

check() {
    local desc=$1
    shift
    if "$@" >/dev/null; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        echo "FAIL [$TEST] $desc"
        echo "  rc=$RC"
        printf '  | %s\n' "${OUT//$'\n'/$'\n'  | }"
        echo "  calls:"
        sed 's/^/  > /' "$T/calls"
    fi
}

# body_of METHOD PATH — JSON body of the first call to METHOD PATH.
body_of() { awk -v k="$1 $2 " 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$T/calls"; }

# committed PATH — text of the file sent in the first commit to PATH.
committed() { body_of PUT "repos/o/r/contents/$1" | jq -r '.content | @base64d'; }

# events TEXT — the lines of a workflow's "on:" block.
events() { awk '/^on:/ { on = 1; next } on && /^$/ { exit } on' <<<"$1"; }

# ---------------------------------------------------------------------------
TEST="compliant repo with --all makes no writes"
setup; run --all
check "exit 0" test "$RC" -eq 0
check "no writes" test -z "$(writes)"
check "existing CodeQL suite left as-is" grep -q "suite: default); left unchanged" <<<"$OUT"
teardown

TEST="no opt-in flags never touches Dependabot, CodeQL or Actions"
setup
route GET repos/o/r 200 "$(repo_json '.security_and_analysis.secret_scanning_validity_checks.status="disabled"')"
seq_route PATCH repos/o/r 200 "$(repo_json)"
run
check "exit 0" test "$RC" -eq 0
check "no dependabot/codeql/actions calls" test "$(calls_matching 'vulnerability-alerts|automated-security-fixes|contents/|code-scanning|actions/')" -eq 0
check "PATCH only sends one secret-scanning key" \
    jq -e '.security_and_analysis | keys == ["secret_scanning_validity_checks"]' <<<"$(body_of PATCH repos/o/r)"
teardown

TEST="branch protection merge preserves existing rules"
setup
route GET repos/o/r/branches/main/protection 200 "$(jq -c . <<<'{
 "required_status_checks":{"strict":true,"contexts":["ci/test"],"checks":[{"context":"ci/test","app_id":15368}]},
 "enforce_admins":{"enabled":false},
 "required_pull_request_reviews":{"dismiss_stale_reviews":true,"require_code_owner_reviews":false,
   "required_approving_review_count":2,"require_last_push_approval":true,
   "dismissal_restrictions":{"users":[],"teams":[],"apps":[]},
   "bypass_pull_request_allowances":{"users":[{"login":"alice"}],"teams":[],"apps":[]}},
 "required_linear_history":{"enabled":true},"allow_force_pushes":{"enabled":true},
 "allow_deletions":{"enabled":false},"required_conversation_resolution":{"enabled":true},
 "lock_branch":{"enabled":false},"required_signatures":{"enabled":true}}')"
before=$(awk -F'\t' '$2 ~ /protection$/ { print $4 }' "$T/routes")
seq_route GET repos/o/r/branches/main/protection 200 \
    "$(jq -c '.enforce_admins.enabled = true | .allow_force_pushes.enabled = false' <<<"$before")"
route PUT repos/o/r/branches/main/protection 200 \
    "$COMPLIANT"
run
b=$(body_of PUT repos/o/r/branches/main/protection)
check "exit 0" test "$RC" -eq 0
check "baseline enforced" jq -e '.enforce_admins == true and .allow_force_pushes == false and .allow_deletions == false' <<<"$b"
check "status checks kept with app_id" jq -e '.required_status_checks == {"strict":true,"checks":[{"context":"ci/test","app_id":15368}]}' <<<"$b"
check "reviews kept" jq -e '.required_pull_request_reviews | .required_approving_review_count == 2 and .dismiss_stale_reviews and .require_last_push_approval' <<<"$b"
check "bypass actors kept as logins" jq -e '.required_pull_request_reviews.bypass_pull_request_allowances.users == ["alice"]' <<<"$b"
check "empty dismissal restrictions dropped" jq -e '.required_pull_request_reviews | has("dismissal_restrictions") | not' <<<"$b"
check "linear history + conversation resolution kept" jq -e '.required_linear_history and .required_conversation_resolution' <<<"$b"
teardown

TEST="unprotected branch gets baseline"
setup
route GET repos/o/r/branches/main/protection 404 '{"message":"Branch not protected"}'
seq_route GET repos/o/r/branches/main/protection 200 "$COMPLIANT"
route PUT repos/o/r/branches/main/protection 200 \
    "$COMPLIANT"
run
b=$(body_of PUT repos/o/r/branches/main/protection)
check "exit 0" test "$RC" -eq 0
check "null optional sections" jq -e '.required_status_checks == null and .required_pull_request_reviews == null and .restrictions == null and .enforce_admins == true' <<<"$b"
teardown

TEST="protection PUT accepted but not in effect is a failure"
setup
route GET repos/o/r/branches/main/protection 404 '{"message":"Branch not protected"}'
seq_route GET repos/o/r/branches/main/protection 200 "$(jq -c '.enforce_admins.enabled = false' <<<"$COMPLIANT")"
route PUT repos/o/r/branches/main/protection 200 "$COMPLIANT"
run
check "exit 1" test "$RC" -eq 1
check "reported" grep -q "accepted but not in effect" <<<"$OUT"
teardown

TEST="repo list failure aborts loudly"
setup; touch "$T/repo_list_fail"; run
check "exit 2" test "$RC" -eq 2
check "message" grep -q "listing repositories failed" <<<"$OUT"
check "listing retried 3x" test "$(calls_matching '^LIST')" -eq 3
teardown

TEST="auth failure aborts"
setup; route GET user 401 '{"message":"Bad credentials"}'; run
check "exit 2" test "$RC" -eq 2
check "message" grep -q "Bad credentials" <<<"$OUT"
teardown

TEST="dependabot.yml lookup error never creates the file"
setup
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 500 '{"message":"Server Error"}'
run --dependabot
check "exit 1" test "$RC" -eq 1
check "no contents PUT" test "$(calls_matching '^PUT repos/o/r/contents')" -eq 0
check "500 retried" test "$(calls_matching '^GET repos/o/r/contents/.github/dependabot.yml')" -eq 4
teardown

TEST="lost contents PUT response does not double-commit or false-fail"
setup
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 404 '{"message":"Not Found"}'
seq_route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 200 '{"name":"dependabot.yml"}'
tree .github/workflows/ci.yml
seq_route PUT repos/o/r/contents/.github/dependabot.yml 000 ''
seq_route PUT repos/o/r/contents/.github/dependabot.yml 422 '{"message":"Invalid request. \"sha\" wasn'"'"'t supplied."}'
run --dependabot
check "exit 0" test "$RC" -eq 0
check "reported present" grep -q "dependabot.yml already present" <<<"$OUT"
check "two PUT attempts only" test "$(calls_matching '^PUT repos/o/r/contents')" -eq 2
teardown

TEST="dependabot.yml skipped when there is nothing to update"
setup
tree README.md nts-top
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 404 '{"message":"Not Found"}'
run --dependabot
check "exit 0" test "$RC" -eq 0
check "no PUT" test "$(calls_matching '^PUT repos/o/r/contents')" -eq 0
teardown

TEST="dependabot alerts enabled before security updates"
setup
route GET repos/o/r/vulnerability-alerts 404 '{"message":"Vulnerability alerts are disabled."}'
seq_route GET repos/o/r/vulnerability-alerts 204 ''
route PUT repos/o/r/vulnerability-alerts 204 ''
route GET repos/o/r/automated-security-fixes 404 '{"message":"Not Found"}'
seq_route GET repos/o/r/automated-security-fixes 200 '{"enabled":true,"paused":false}'
route PUT repos/o/r/automated-security-fixes 204 ''
run --dependabot
check "exit 0" test "$RC" -eq 0
check "order" test "$(writes | awk '{print $2}' | tr '\n' ' ')" = "repos/o/r/vulnerability-alerts repos/o/r/automated-security-fixes "
teardown

TEST="CodeQL advanced setup is left alone"
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
route GET 'repos/o/r/code-scanning/analyses?tool_name=CodeQL&per_page=1' 200 '[{"id":1}]'
run --codeql
check "exit 0" test "$RC" -eq 0
check "no PATCH" test -z "$(writes)"
teardown

TEST="CodeQL enabled when absent"
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
route GET 'repos/o/r/code-scanning/analyses?tool_name=CodeQL&per_page=1' 404 '{"message":"no analysis found"}'
route PATCH repos/o/r/code-scanning/default-setup 202 '{"run_id":1}'
run --codeql
check "exit 0" test "$RC" -eq 0
check "PATCH sent" jq -e '.state == "configured" and .query_suite == "extended"' <<<"$(body_of PATCH repos/o/r/code-scanning/default-setup)"
teardown

TEST="actions hardening"
setup
route GET repos/o/r/actions/permissions/workflow 200 '{"default_workflow_permissions":"write","can_approve_pull_request_reviews":true}'
seq_route GET repos/o/r/actions/permissions/workflow 200 '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
route PUT repos/o/r/actions/permissions/workflow 204 ''
route GET repos/o/r/actions/permissions/fork-pr-contributor-approval 200 '{"approval_policy":"first_time_contributors"}'
seq_route GET repos/o/r/actions/permissions/fork-pr-contributor-approval 200 '{"approval_policy":"all_external_contributors"}'
route PUT repos/o/r/actions/permissions/fork-pr-contributor-approval 204 ''
run --actions
check "exit 0" test "$RC" -eq 0
check "token read-only" jq -e '.default_workflow_permissions == "read" and .can_approve_pull_request_reviews == false' <<<"$(body_of PUT repos/o/r/actions/permissions/workflow)"
check "fork approval" jq -e '.approval_policy == "all_external_contributors"' <<<"$(body_of PUT repos/o/r/actions/permissions/fork-pr-contributor-approval)"
teardown

TEST="transient 502 and secondary rate limit are retried"
setup
route GET repos/o/r 200 "$(repo_json '.security_and_analysis.secret_scanning_push_protection.status="disabled"')"
seq_route PATCH repos/o/r 502 '{"message":"Bad Gateway"}'
seq_route PATCH repos/o/r 403 '{"message":"You have exceeded a secondary rate limit."}'
seq_route PATCH repos/o/r 200 "$(repo_json)"
run
check "exit 0" test "$RC" -eq 0
check "3 attempts" test "$(calls_matching '^PATCH repos/o/r ')" -eq 3
check "backed off, at least a minute for the secondary limit" test "$(tr '\n' ' ' <"$T/sleeps")" = "2 120 "
teardown

TEST="silently ignored PATCH is caught"
setup
route GET repos/o/r 200 "$(repo_json '.security_and_analysis.secret_scanning_push_protection.status="disabled" | .security_and_analysis.secret_scanning_validity_checks.status="disabled"')"
route PATCH repos/o/r 200 "$(repo_json '.security_and_analysis.secret_scanning_push_protection.status="disabled" | .security_and_analysis.secret_scanning_validity_checks.status="disabled"')"
run
check "exit 1 (required feature)" test "$RC" -eq 1
check "push protection failure" grep -q "secret_scanning_push_protection request accepted but status is still 'disabled'" <<<"$OUT"
check "optional feature is info, not a notice" grep -q "ℹ secret_scanning_validity_checks not available" <<<"$OUT"
check "optional feature does not add notice" grep -q "Compliant with notices:    0" <<<"$OUT"
teardown

TEST="private free-plan repo: unavailable features are notices"
setup
route GET repos/o/r 200 "$(repo_json '.private=true | .security_and_analysis={"dependabot_security_updates":{"status":"disabled"}}')"
route GET repos/o/r/branches/main/protection 403 '{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}'
run
check "exit 0" test "$RC" -eq 0
check "no PVR call" test "$(calls_matching 'private-vulnerability-reporting')" -eq 0
check "notice" grep -q "branch protection not available" <<<"$OUT"
check "counted with notices" grep -q "Compliant with notices:    1" <<<"$OUT"
teardown

TEST="dry run sends no writes"
setup
route GET repos/o/r/branches/main/protection 404 '{"message":"Branch not protected"}'
route GET repos/o/r/vulnerability-alerts 404 '{"message":"disabled"}'
run --dry-run --all
check "exit 0" test "$RC" -eq 0
check "no writes" test -z "$(writes)"
check "planned writes printed" grep -q "\[dry-run\] PUT repos/o/r/branches/main/protection" <<<"$OUT"
check "not reported as compliant" grep -q "Compliant:                 0" <<<"$OUT"
check "counted as outstanding" grep -q "Would change:              1" <<<"$OUT"
check "no step claims to be done" test "$(grep -c "✓ .*applied\|✓ Dependabot alerts enabled" <<<"$OUT")" -eq 0
teardown

TEST="archived and forks skipped"
setup
printf 'o/r\no/f\n' >"$T/repo_list"
route GET repos/o/r 200 "$(repo_json '.archived=true')"
route GET repos/o/f 200 "$(repo_json '.fork=true | .full_name="o/f"')"
run --skip-forks
check "exit 0" test "$RC" -eq 0
check "2 skipped" grep -q "Skipped:                   2" <<<"$OUT"
check "no writes" test -z "$(writes)"
teardown

TEST="empty repository skips branch steps"
setup
route GET repos/o/r/branches/main 404 '{"message":"Branch not found"}'
run --dependabot
check "exit 0" test "$RC" -eq 0
check "no protection/contents calls" test "$(calls_matching 'protection|contents/')" -eq 0
teardown

TEST="one bad repo does not stop the run"
setup
printf 'o/bad\no/r\n' >"$T/repo_list"
route GET repos/o/bad 200 '{"unexpected":true}'
run
check "exit 1" test "$RC" -eq 1
check "second repo processed" grep -q "Compliant:                 1" <<<"$OUT"
check "bad repo listed" grep -q "  - o/bad" <<<"$OUT"
teardown

TEST="branch names are URL-encoded"
setup
route GET repos/o/r 200 "$(repo_json '.default_branch="rel/1#x"')"
route GET 'repos/o/r/branches/rel%2F1%23x' 200 '{}'
route GET 'repos/o/r/branches/rel%2F1%23x/protection' 200 \
    "$COMPLIANT"
run
check "exit 0" test "$RC" -eq 0
teardown

# interrupt SIGNAL TARGET — run with PVR hanging, send SIGNAL to the script ("pid": the process
# only, as `kill` or podman stop does; "group": the whole group), record RC, OUT and TOOK.
interrupt() {
    local pid sent
    echo "GET repos/o/r/private-vulnerability-reporting" >"$T/hang"
    # Background jobs start with SIGINT ignored, which bash cannot trap; restore the default.
    PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T" setsid env --default-signal=INT "$SCRIPT" "${SCRIPT_ARGS[@]}" >"$T/out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do grep -q private-vulnerability "$T/calls" && break; command -p sleep 0.1; done
    sent=$SECONDS
    if [[ $2 == group ]]; then kill -"$1" -- "-$pid"; else kill -"$1" "$pid"; fi
    wait "$pid"; RC=$?
    TOOK=$((SECONDS - sent))
    OUT=$(cat "$T/out")
}

for how in "TERM group" "TERM pid" "HUP pid" "INT pid"; do
    TEST="interrupt: SIG$how"
    setup
    printf 'o/r\no/later\n' >"$T/repo_list"
    # shellcheck disable=SC2086  # two words on purpose
    interrupt $how
    check "exit 130" test "$RC" -eq 130
    check "stops at once instead of finishing the repository" test "$TOOK" -lt 10
    check "summary says interrupted" grep -q "INTERRUPTED while processing: o/r" <<<"$OUT"
    check "unprocessed repositories counted" grep -q "Not completed:             2" <<<"$OUT"
    check "temp dir removed" test -z "$(find "$T" -maxdepth 1 -name 'harden-github.*')"
    teardown
done

# --- Ambiguous reads must never lead to a write -----------------------------------------------
TEST="malformed protection data is not read as 'unprotected'"
for body in '{}' '[]' '{"message":"ok"}' '{"enforce_admins":{"enabled":fal'; do
    setup
    route GET repos/o/r/branches/main/protection 200 "$body"
    run
    check "exit 1 for $body" test "$RC" -eq 1
    check "no writes for $body" test -z "$(writes)"
    teardown
done

TEST="protection 404 other than 'not protected' is not read as 'unprotected'"
setup
route GET repos/o/r/branches/main/protection 404 '{"message":"Not Found"}'
run
check "exit 1" test "$RC" -eq 1
check "no writes" test -z "$(writes)"
teardown

TEST="only admin enforcement missing: no full protection PUT"
setup
route GET repos/o/r/branches/main/protection 200 "$(jq -c '.enforce_admins.enabled = false' <<<"$COMPLIANT")"
seq_route GET repos/o/r/branches/main/protection 200 "$COMPLIANT"
route POST repos/o/r/branches/main/protection/enforce_admins 200 '{"enabled":true}'
run
check "exit 0" test "$RC" -eq 0
check "single narrow write" test "$(writes)" = "POST repos/o/r/branches/main/protection/enforce_admins "
teardown

TEST="checks open to any app are sent as app_id -1"
setup
loose=$(jq -c '.allow_force_pushes.enabled = true
    | .required_status_checks = {"strict":true,"checks":[{"context":"ci","app_id":null}]}' <<<"$COMPLIANT")
route GET repos/o/r/branches/main/protection 200 "$loose"
seq_route GET repos/o/r/branches/main/protection 200 "$(jq -c '.allow_force_pushes.enabled = false' <<<"$loose")"
route PUT repos/o/r/branches/main/protection 200 '{}'
run
check "exit 0" test "$RC" -eq 0
check "app_id -1" jq -e '.required_status_checks.checks == [{"context":"ci","app_id":-1}]' <<<"$(body_of PUT repos/o/r/branches/main/protection)"
teardown

TEST="a rule lost by the protection PUT is reported"
setup
route GET repos/o/r/branches/main/protection 200 "$loose"
seq_route GET repos/o/r/branches/main/protection 200 "$COMPLIANT"
route PUT repos/o/r/branches/main/protection 200 '{}'
run
check "exit 1" test "$RC" -eq 1
check "says so" grep -q "changed more than intended" <<<"$OUT"
check "prints the previous rules" grep -q 'before: .*"context":"ci"' <<<"$OUT"
teardown

TEST="organization repo keeps an empty dismissal list (admins only)"
setup
route GET repos/o/r 200 "$(repo_json '.owner.type="Organization"')"
strict=$(jq -c '.allow_deletions.enabled = true | .required_pull_request_reviews =
    {"required_approving_review_count":1,"dismissal_restrictions":{"users":[],"teams":[],"apps":[]}}' <<<"$COMPLIANT")
route GET repos/o/r/branches/main/protection 200 "$strict"
seq_route GET repos/o/r/branches/main/protection 200 "$(jq -c '.allow_deletions.enabled = false' <<<"$strict")"
route PUT repos/o/r/branches/main/protection 200 '{}'
run
check "exit 0" test "$RC" -eq 0
check "kept" jq -e '.required_pull_request_reviews.dismissal_restrictions == {"users":[],"teams":[],"apps":[]}' <<<"$(body_of PUT repos/o/r/branches/main/protection)"
teardown

TEST="CodeQL default setup is not enabled on doubt"
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
route GET 'repos/o/r/code-scanning/analyses?tool_name=CodeQL&per_page=1' 500 '{"message":"Server Error"}'
run --codeql
check "analyses lookup failed: exit 1" test "$RC" -eq 1
check "analyses lookup failed: no writes" test -z "$(writes)"
teardown
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"conf'
run --codeql
check "truncated state: exit 1" test "$RC" -eq 1
check "truncated state: no writes" test -z "$(writes)"
teardown

TEST="CodeQL workflow without any analyses yet is left alone"
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
route GET 'repos/o/r/code-scanning/analyses?tool_name=CodeQL&per_page=1' 404 '{"message":"no analysis found"}'
route GET 'repos/o/r/actions/workflows?per_page=100' 200 \
    '{"total_count":1,"workflows":[{"name":"Scan","path":".github/workflows/codeql.yml"}]}'
run --codeql
check "exit 0" test "$RC" -eq 0
check "no writes" test -z "$(writes)"
teardown

TEST="GitHub's own dynamic CodeQL entry is not an advanced setup"
setup
route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
route GET 'repos/o/r/actions/workflows?per_page=100' 200 \
    '{"total_count":1,"workflows":[{"name":"CodeQL","path":"dynamic/github-code-scanning/codeql"}]}'
route PATCH repos/o/r/code-scanning/default-setup 202 '{"run_id":1}'
run --codeql
check "exit 0" test "$RC" -eq 0
check "enabled" test "$(calls_matching '^PATCH repos/o/r/code-scanning')" -eq 1
teardown

TEST="CodeQL: unclear or incomplete workflow list stops the step"
for body in '{}' '{"workflows":null}' \
    '{"total_count":130,"workflows":[{"name":"a","path":".github/workflows/a.yml"}]}'; do
    setup
    route GET repos/o/r/code-scanning/default-setup 200 '{"state":"not-configured"}'
    route GET 'repos/o/r/actions/workflows?per_page=100' 200 "$body"
    route PATCH repos/o/r/code-scanning/default-setup 202 '{"run_id":1}'
    run --codeql
    check "exit 1 for $body" test "$RC" -eq 1
    check "no writes for $body" test -z "$(writes)"
    teardown
done

TEST="previous protection rules are on record even if the write cannot be verified"
setup
route GET repos/o/r/branches/main/protection 200 "$loose"
seq_route GET repos/o/r/branches/main/protection 500 '{"message":"Server Error"}'
route PUT repos/o/r/branches/main/protection 200 '{}'
run
check "exit 1" test "$RC" -eq 1
check "rules printed" grep -q 'rules before this change: .*"context":"ci"' <<<"$OUT"
teardown

# --- Partial responses, false success ----------------------------------------------------------
TEST="truncated response is retried"
setup
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":tr'
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
run
check "exit 0" test "$RC" -eq 0
check "no writes" test -z "$(writes)"
teardown

TEST="write that never takes effect is a failure"
setup
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
route PUT repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
run
check "exit 1" test "$RC" -eq 1
check "says so" grep -q "accepted but not in effect: private vulnerability" <<<"$OUT"
teardown

TEST="a crashing step is a failure whatever its exit code"
for code in 2 3 4 5; do
    setup
    printf '#!/bin/sh\ncase "$*" in *security_and_analysis*status*absent*) exit %s ;; esac\nexec "%s" "$@"\n' \
        "$code" "$(command -v jq)" >"$T/bin/jq"
    chmod +x "$T/bin/jq"
    run
    check "exit 1 when jq exits $code" test "$RC" -eq 1
    check "listed as failed when jq exits $code" grep -q "Failed:                    1" <<<"$OUT"
    teardown
done

TEST="dependabot.yml committed although every response was lost"
setup
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 404 '{"message":"Not Found"}'
seq_route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 200 '{"name":"dependabot.yml"}'
tree .github/workflows/ci.yml
route PUT repos/o/r/contents/.github/dependabot.yml 000 ''
run --dependabot
check "exit 0" test "$RC" -eq 0
teardown

TEST="renamed repository is written under its new name"
setup
route GET repos/o/old 200 "$(repo_json)"
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
route PUT repos/o/r/private-vulnerability-reporting 204 ''
run --repo o/old
check "exit 0" test "$RC" -eq 0
check "new name used" test "$(writes)" = "PUT repos/o/r/private-vulnerability-reporting "
teardown

# --- Credentials, rate limits, clock -----------------------------------------------------------
TEST="credentials rejected mid-run stops the run"
setup
printf 'o/r\no/b\no/c\n' >"$T/repo_list"
route GET repos/o/r/private-vulnerability-reporting 401 '{"message":"Bad credentials"}'
run
check "exit 1" test "$RC" -eq 1
check "later repositories not called" test "$(calls_matching 'repos/o/[bc]')" -eq 0
check "remaining counted" grep -q "Not completed:             2" <<<"$OUT"
teardown

TEST="rate limit reset beyond the cap stops the run"
setup
printf 'o/r\no/b\n' >"$T/repo_list"
printf 'X-RateLimit-Remaining: 0\nX-RateLimit-Reset: 1798765200\nDate: Fri, 01 Jan 2027 00:00:00 GMT\n' >"$T/headers"
route GET repos/o/r/private-vulnerability-reporting 403 '{"message":"API rate limit exceeded for user ID 1."}'
run
check "exit 1" test "$RC" -eq 1
check "one call, no retry" test "$(calls_matching 'private-vulnerability')" -eq 1
check "next repository not called" test "$(calls_matching 'repos/o/b')" -eq 0
teardown

TEST="rate limit wait uses GitHub's clock, not the local one"
setup
printf 'X-RateLimit-Remaining: 0\nX-RateLimit-Reset: 946684830\nDate: Sat, 01 Jan 2000 00:00:00 GMT\n' >"$T/headers"
route GET repos/o/r/private-vulnerability-reporting 403 '{"message":"API rate limit exceeded for user ID 1."}'
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
run
check "exit 0" test "$RC" -eq 0
check "31 s" test "$(cat "$T/sleeps")" = 31
teardown

# --- Environment and arguments -----------------------------------------------------------------
TEST="empty --owner= does not fall back to the whole account"
setup; run --owner=
check "exit 2" test "$RC" -eq 2
check "no calls" test ! -s "$T/calls"
teardown

TEST="conflicting --owner values are rejected"
setup; run --owner a --owner b
check "exit 2" test "$RC" -eq 2
teardown

TEST="repositories are de-duplicated case-insensitively"
setup; run --repo o/r --repo O/R
check "exit 0" test "$RC" -eq 0
check "processed once" test "$(calls_matching '^GET repos/[oO]/[rR] ')" -eq 1
teardown

TEST="unexpected repository list entry aborts"
setup; echo "null" >"$T/repo_list"; run
check "exit 2" test "$RC" -eq 2
teardown

TEST="GH_FORCE_TTY does not break parsing"
setup
export GH_FORCE_TTY=1; run; unset GH_FORCE_TTY
check "exit 0" test "$RC" -eq 0
teardown

TEST="unusable TMPDIR is a setup error"
setup
OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T/missing" "$SCRIPT" 2>&1); RC=$?
check "exit 2" test "$RC" -eq 2
teardown

TEST="hung API call is killed and retried"
if timeout --foreground -k 1 5 true 2>/dev/null; then
    setup
    sed 's/^API_TIMEOUT=60 /API_TIMEOUT=1 /' "$SCRIPT" >"$T/harden-fast"
    chmod +x "$T/harden-fast"
    echo "GET repos/o/r/private-vulnerability-reporting" >"$T/hang"
    OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" "$T/harden-fast" 2>&1); RC=$?
    check "exit 1" test "$RC" -eq 1
    check "4 attempts" test "$(calls_matching 'private-vulnerability')" -eq 4
    check "reported" grep -q "no complete response within 1s" <<<"$OUT"
    teardown
fi

TEST="incomplete repository metadata is never guessed"
for field in archived fork private owner; do
    setup
    route GET repos/o/r 200 "$(repo_json "del(.$field)")"
    route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
    run
    check "no $field: exit 1" test "$RC" -eq 1
    check "no $field: reported" grep -q "unexpected repository metadata" <<<"$OUT"
    check "no $field: nothing written" test -z "$(writes)"
    teardown
done

TEST="security updates paused by GitHub are reported, not re-enabled"
setup
route GET repos/o/r/automated-security-fixes 200 '{"enabled":true,"paused":true}'
run --dependabot
check "exit 0" test "$RC" -eq 0
check "reported" grep -q "PAUSED by GitHub" <<<"$OUT"
check "counted as a notice" grep -Eq "Compliant with notices: +1" <<<"$OUT"
check "nothing written" test -z "$(writes)"
teardown

TEST="immutable releases"
IR=repos/o/r/immutable-releases
setup; run
check "not touched without the flag" test "$(calls_matching immutable)" -eq 0
run --immutable-releases
check "already on: exit 0" test "$RC" -eq 0
check "already on: nothing written" test -z "$(writes)"
teardown
for off in '200 {"enabled":false,"enforced_by_owner":false}' '404 {"message":"Not Found"}'; do
    setup
    route GET "$IR" "${off%% *}" "${off#* }"
    run --immutable-releases --dry-run
    check "off (${off%% *}), dry run: nothing written" test -z "$(writes)"
    check "off (${off%% *}), dry run: said so" grep -q "would change: immutable releases" <<<"$OUT"
    rm -rf "$T/count"
    seq_route GET "$IR" 200 '{"enabled":true,"enforced_by_owner":false}'
    route PUT "$IR" 204 ''
    run --immutable-releases
    check "off (${off%% *}): exit 0" test "$RC" -eq 0
    check "off (${off%% *}): one PUT" test "$(calls_matching "^PUT $IR")" -eq 1
    check "off (${off%% *}): reported" grep -q "✓ immutable releases enabled" <<<"$OUT"
    teardown
done
setup; route GET "$IR" 200 '{"enabled":false}'; route PUT "$IR" 409 '{"message":"Conflict"}'
run --immutable-releases
check "refused: exit 1" test "$RC" -eq 1
check "refused: reported" grep -q "not done: immutable releases enabled.*409" <<<"$OUT"
teardown
setup; route GET "$IR" 200 '{"enabled":false}'; route PUT "$IR" 204 ''
run --immutable-releases
check "accepted but still off: exit 1" test "$RC" -eq 1
teardown
for odd in '{}' '{"enabled":"no"}' '[]'; do
    setup; route GET "$IR" 200 "$odd"; run --immutable-releases
    check "unexpected answer $odd: exit 1" test "$RC" -eq 1
    check "unexpected answer $odd: nothing written" test -z "$(writes)"
    teardown
done
setup; run --all
check "--all includes it" test "$(calls_matching immutable)" -eq 1
teardown

TEST="--version"
setup; run --version
check "exit 0" test "$RC" -eq 0
check "version" grep -Eq '^harden-github [0-9]+\.[0-9]+\.[0-9]+$' <<<"$OUT"
check "no API call" test ! -s "$T/calls"
teardown

# --- Login ---------------------------------------------------------------------------------------
TEST="no login is reported at once"
setup; touch "$T/logged_out"; run
check "exit 2" test "$RC" -eq 2
check "says how to log in" grep -q "not logged in to GitHub.*gh auth login" <<<"$OUT"
check "no retries" test "$(calls_matching .)" -eq 1
teardown

# --- Plan and confirmation -------------------------------------------------------------------------
TEST="plan before a run"
setup
printf 'o/r\no/b\n' >"$T/repo_list"
run --dry-run --all --ci auto --trivy --trivy-weekly --strict
check "says that it is one pass and a dry run" grep -qx "Plan (dry run, nothing is changed): go through 2 repositories once. Steps for each:" <<<"$OUT"
check "eleven steps" test "$(grep -cE '^  [0-9]+\. ' <<<"$OUT")" -eq 11
check "names the repositories" grep -qx "Repositories: o/r, o/b" <<<"$OUT"
check "comes before the first repository" test "$(grep -nE '^Repositories:' <<<"$OUT" | cut -d: -f1)" -lt "$(grep -n '^--- o/r' <<<"$OUT" | cut -d: -f1)"
run
check "baseline only: three steps" test "$(grep -cE '^  [0-9]+\. ' <<<"$OUT")" -eq 3
check "without a terminal: does not ask" test "$(grep -c '\[y/N\]' <<<"$OUT")" -eq 0
check "without a terminal: runs" grep -q "^--- o/r ---" <<<"$OUT"
run --status --repo o/r
check "status has a plan too" grep -q "^Plan: list the current settings of 1 repository" <<<"$OUT"
teardown

# ask ANSWER ARGS... — run in a terminal and type ANSWER at the prompt. Sets OUT and RC.
ask() {
    local answer=$1
    shift
    # shellcheck disable=SC2016  # expanded by the inner shell
    OUT=$( (for _ in $(seq 100); do grep -qF '[y/N]' "$T/typescript" 2>/dev/null && break; command -p sleep 0.1; done
        printf '%b' "$answer"; command -p sleep 0.3) |
        PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TERM=xterm ASK_SCRIPT=$SCRIPT ASK_ARGS="$*" \
            env --default-signal=INT script -qefc 'trap : INT; "$ASK_SCRIPT" $ASK_ARGS; exit $?' "$T/typescript" | tr -d '\r')
    RC=$(sed -n 's/.*COMMAND_EXIT_CODE="\([0-9]*\)".*/\1/p' "$T/typescript" | tail -n 1)
}

TEST="confirmation in a terminal"
setup
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
route PUT repos/o/r/private-vulnerability-reporting 204 ''
for answer in '\n' 'n\n' './harden-github --all\n' '\x04'; do
    ask "$answer"
    check "asks" grep -qF "Apply this plan to 1 repository? [y/N]" <<<"$OUT"
    check "stops, exit 1" test "$RC" -eq 1
    check "says so, without a summary" test "$(grep -c 'nothing was changed' <<<"$OUT") $(grep -c '=====' <<<"$OUT")" = "1 0"
    check "no repository was even read" test "$(calls_matching 'repos/o/r')" -eq 0
    rm -f "$T/typescript"
done
ask '\x03'
check "Ctrl-C: exit 130" test "$RC" -eq 130
check "Ctrl-C: nothing written" test -z "$(writes)"
check "Ctrl-C: says so, without a summary" test "$(grep -c 'nothing was changed' <<<"$OUT") $(grep -c '=====' <<<"$OUT")" = "1 0"
rm -f "$T/typescript"
ask 'Y\n'
check "yes: runs" test "$(writes)" = "PUT repos/o/r/private-vulnerability-reporting "
check "yes: exit 0" test "$RC" -eq 0
rm -f "$T/typescript"
ask 'yes\n' -o "$T/log"
check "with --output: asked after the plan" test "$(grep -nF '[y/N]' <<<"$OUT" | cut -d: -f1 | head -n 1)" -gt "$(grep -n '^Repositories:' <<<"$OUT" | cut -d: -f1)"
check "with --output: runs" grep -q "^--- o/r ---" "$T/log.txt"
teardown
setup
for args in --yes --dry-run --status; do
    : >"$T/typescript"
    # shellcheck disable=SC2016  # expanded by the inner shell
    OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TERM=xterm ASK_SCRIPT=$SCRIPT ASK_ARGS=$args \
        script -qefc '"$ASK_SCRIPT" $ASK_ARGS' "$T/typescript" </dev/null)
    check "$args: not asked" test "$(grep -cF '[y/N]' <<<"$OUT") $(grep -c '^--- o/r ---' <<<"$OUT")" = "0 1"
done
teardown

# --- Update ----------------------------------------------------------------------------------------
PROJECT=repos/upmcplanetracker/github-repo-hardening-scripts

# release VERSION [JQ_FILTER] — offer VERSION as the newest release: this script with that number.
# JQ_FILTER changes the API's answer for the file.
release() {
    sed "s/^readonly VERSION=.*/readonly VERSION=\"$1\"/" "$REAL_SCRIPT" >"$T/release"
    route GET "$PROJECT/releases/latest" 200 "{\"tag_name\":\"v$1\"}"
    route GET "$PROJECT/contents/harden-github?ref=v$1" 200 "$(jq -Rsc --arg sha "$(
        { printf 'blob %s\0' "$(($(wc -c <"$T/release")))"; cat "$T/release"; } | sha1sum | cut -c 1-40)" \
        "{sha: \$sha, content: (@base64 | [scan(\".{1,60}\")] | join(\"\\n\"))} | ${2:-.}" "$T/release")"
}

# installed — put a copy of the script into a directory of its own and use that for run and tui_start.
REAL_SCRIPT=$SCRIPT
installed() {
    setup
    mkdir "$T/my bin"
    SCRIPT="$T/my bin/harden-github"
    cp "$REAL_SCRIPT" "$SCRIPT"
    chmod 750 "$SCRIPT"
}
same() { cmp -s "$1" "$2"; }

# notes VERSION TEXT — CHANGELOG.md of that release.
notes() {
    route GET "$PROJECT/contents/CHANGELOG.md?ref=v$1" 200 "$(jq -nc --arg t "$2" \
        '{content: ($t | @base64 | [scan(".{1,60}")] | join("\n"))}')"
}
CHANGES="# Changelog

Text before the first version.

## 99.1.0

- Not released yet

## 99.0.0

An introduction.

- **Newest thing** with \`code\`
$(printf -- '- point %d\n' 1 2 3 4 5 6 7 8 9)
- Escape \u001b[31mred

## 98.0.0

* Middle thing

## $("$REAL_SCRIPT" --version | cut -d ' ' -f 2)

- Known already

## 1.1.x

- Old"

TEST="--update says what is new"
installed; release 99.0.0
CHANGES=${CHANGES//\\u001b/$'\e'}
notes 99.0.0 "$CHANGES"
run --update --dry-run
check "exit 0" test "$RC" -eq 0
check "versions in between, newest first" test "$(grep -E '^[0-9.]+:$' <<<"$OUT" | tr '\n' ' ')" = "99.0.0: 98.0.0: "
check "plain text" grep -qxF "  • Newest thing with code" <<<"$OUT"
check "other bullet" grep -qxF "  • Middle thing" <<<"$OUT"
check "not what is known, old or unreleased" test "$(grep -cE 'Known already|Old|Not released' <<<"$OUT")" -eq 0
check "no escape sequences from the file" test "$(grep -c $'\e\[31m' <<<"$OUT")" -eq 0
check "address too" grep -q "^What is new: https://github.com/.*/releases/tag/v99.0.0$" <<<"$OUT"
for answer in '{"content":null}' '{"content":"%%%"}' '[]' '{"content":""}'; do
    route GET "$PROJECT/contents/CHANGELOG.md?ref=v99.0.0" 200 "$answer"
    run --update --dry-run
    check "unreadable changelog is no problem: $answer" test "$RC $(grep -c '•' <<<"$OUT")" = "0 0"
done
route GET "$PROJECT/contents/CHANGELOG.md?ref=v99.0.0" 404 '{"message":"Not Found"}'
run --update
check "none: still updates" same "$SCRIPT" "$T/release"
SCRIPT=$REAL_SCRIPT
teardown

TEST="CHANGELOG.md starts with this version"
check "newest entry" test "$(sed -n 's/^## //p' "$ROOT/CHANGELOG.md" | head -n 1)" = "$("$REAL_SCRIPT" --version | cut -d ' ' -f 2)"

TEST="--update installs the newest release"
installed; release 99.10.0
ln -s "$SCRIPT" "$T/link"
run --update --dry-run
check "dry run: exit 0" test "$RC" -eq 0
check "dry run: says what is available" grep -q "^Version 99.10.0 is available, this is " <<<"$OUT"
check "dry run: not installed" same "$SCRIPT" "$REAL_SCRIPT"
real=$SCRIPT SCRIPT="$T/link"; run --update; SCRIPT=$real
check "exit 0" test "$RC" -eq 0
check "exactly the released file" same "$SCRIPT" "$T/release"
check "permissions kept" test "$(stat -c %a "$SCRIPT")" = 750
check "a link stays a link" test -L "$T/link"
check "old version kept" same "$SCRIPT.bak" "$REAL_SCRIPT"
check "nothing else left behind" test "$(find "$T/my bin" -type f | wc -l)" -eq 2
check "no summary of a run" test "$(grep -c '=====' <<<"$OUT")" -eq 0
run --version
check "the new version runs" test "$OUT" = "harden-github 99.10.0"
run --update
check "up to date" grep -qx "This is 99.10.0, the newest version." <<<"$OUT"
release 99.9.0; run --update
check "never back to an older one (99.10 > 99.9)" grep -q "newer than the newest release (99.9.0)" <<<"$OUT"
check "older one not installed" test "$(calls_matching 'ref=v99.9.0')" -eq 0
teardown

TEST="--update of a script found through PATH"
installed; release 99.0.0
OUT=$(cd / && PATH="$T/my bin:$T/bin:$PATH" FAKE_GH_DIR="$T" harden-github --update 2>&1 </dev/null); RC=$?
check "exit 0" test "$RC" -eq 0
check "updates the installed file" same "$SCRIPT" "$T/release"
SCRIPT=$REAL_SCRIPT
teardown

# protected — like installed, but as a user who may not write to the script's directory. The fake
# sudo opens it for one command. Everything belongs to that user, since root may always write.
AS_USER=()
protected() {
    installed; release 99.0.0
    cat >"$T/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "SUDO $*" | tr '\n' ' ' >>"$FAKE_GH_DIR/sudo_calls"
if [[ -e $FAKE_GH_DIR/sudo_fails ]]; then
    echo "sudo: 3 incorrect password attempts" >&2
    exit 1
fi
[[ $1 != -- ]] || shift
chmod 755 "$FAKE_GH_DIR/my bin"
"$@"
rc=$?
chmod 555 "$FAKE_GH_DIR/my bin"
exit "$rc"
EOF
    chmod +x "$T/bin/sudo"
    chmod 555 "$T/my bin"
    if ((EUID == 0)); then
        chown -R 65534:65534 "$T"
        AS_USER=(setpriv --reuid=65534 --regid=65534 --clear-groups)
    fi
}
unprotect() { chmod 755 "$T/my bin"; AS_USER=(); SCRIPT=$REAL_SCRIPT; teardown; }
run_as_user() {
    OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T" HOME="$T" "${AS_USER[@]}" "$SCRIPT" "$@" 2>&1 </dev/null)
    RC=$?
}

TEST="--update where only root may write"
protected
run_as_user --update --dry-run
check "dry run: no sudo" test ! -e "$T/sudo_calls"
touch "$T/sudo_fails"; run_as_user --update
check "no password: exit 2" test "$RC" -eq 2
check "no password: says that nothing changed" grep -q "could not replace .*; it was not changed" <<<"$OUT"
check "no password: script untouched" same "$SCRIPT" "$REAL_SCRIPT"
rm "$T/sudo_fails" "$T/sudo_calls"; run_as_user --update
check "exit 0" test "$RC" -eq 0
check "says why" grep -q "Only root may change $T/my bin, so sudo is needed" <<<"$OUT"
check "updated" same "$SCRIPT" "$T/release"
check "old version kept" same "$SCRIPT.bak" "$REAL_SCRIPT"
check "sudo once, only for the swap" test "$(grep -c SUDO "$T/sudo_calls") $(grep -c 'gh ' "$T/sudo_calls")" = "1 0"
unprotect
protected; rm "$T/bin/sudo"
if ! PATH="$T/bin:/usr/bin:/bin" command -v sudo >/dev/null; then
    run_as_user --update
    check "without sudo: exit 2" test "$RC" -eq 2
    check "without sudo: says why" grep -q "no permission to replace" <<<"$OUT"
fi
unprotect

# run_install ARGS... — run a copy of the script in $T/src with $T as HOME and a PATH without ~/.local/bin.
run_install() {
    mkdir -p "$T/src"
    [[ -e $T/src/harden-github ]] || cp "$REAL_SCRIPT" "$T/src/harden-github"
    OUT=$(cd "$T/src" && PATH="${IN_PATH:+$IN_PATH:}$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T" HOME="$T" \
        "${AS_USER[@]}" ./harden-github "$@" 2>&1 </dev/null)
    RC=$?
}
IN_PATH=""

TEST="--install into ~/.local/bin"
setup
run_install --install --dry-run
check "dry run: exit 0" test "$RC" -eq 0
check "dry run: says where" grep -q "^Would install harden-github .* as $T/.local/bin/harden-github$" <<<"$OUT"
check "dry run: nothing created" test ! -e "$T/.local"
run_install --install
dest=$T/.local/bin/harden-github
check "exit 0" test "$RC" -eq 0
check "same file" same "$dest" "$REAL_SCRIPT"
check "executable" test "$(stat -c %a "$dest")" = 755
check "nothing else left behind" test "$(find "$T/.local" -type f | wc -l)" -eq 1
check "no GitHub calls, no summary" test "$(wc -l <"$T/calls") $(grep -c '=====' <<<"$OUT")" = "0 0"
check "not in PATH: says so" grep -q "$T/.local/bin is not in your PATH yet" <<<"$OUT"
check "says how to reload" grep -qx "    source ~/.bashrc" <<<"$OUT"
check ".bashrc is left to the user" test ! -e "$T/.bashrc"
# Do what it says, in a new bash.
sed -n 's/^    //p' <<<"$OUT" >"$T/advice"
found=$(cd / && HOME="$T" bash -c '. "$1"; command -v harden-github; harden-github --version' - "$T/advice")
check "its commands work" test "$found" = "$dest"$'\n'"$("$REAL_SCRIPT" --version)"
run_install --install
check "again: already installed" grep -q "is already installed as $dest" <<<"$OUT"
check "again: line in ~/.bashrc found, only reload" test "$(grep -c '^    echo' <<<"$OUT") $(grep -c '^    source' <<<"$OUT")" = "0 1"
check "again: no backup" test ! -e "$dest.bak"
IN_PATH=$T/.local/bin/ run_install --install
check "in PATH: says so" grep -q "is in your PATH, so this works from any directory" <<<"$OUT"
check "in PATH: no ~/.bashrc advice, but hash -r" test "$(grep -c bashrc <<<"$OUT") $(grep -c 'hash -r' <<<"$OUT")" = "0 1"
teardown

TEST="--install into other directories"
setup
mkdir "$T/a dir"; echo old >"$T/a dir/harden-github"
run_install --install "$T/a dir/"
check "existing file replaced" same "$T/a dir/harden-github" "$REAL_SCRIPT"
check "and kept" test "$(<"$T/a dir/harden-github.bak")" = old
check "directory with a space" grep -qF "echo 'export PATH=\"\$HOME/a dir:\$PATH\"' >> ~/.bashrc" <<<"$OUT"
IN_PATH=$T/one:$T/two; mkdir "$T/one"; cp "$REAL_SCRIPT" "$T/one/harden-github"
run_install --install "$T/two"
check "another copy comes first: says which" grep -q "But $T/one/harden-github comes first" <<<"$OUT"
IN_PATH=""
run_install --install=~/x
check "~ after = is the home directory" test -x "$T/x/harden-github"
run_install --install ../rel/sub
check "relative, created" test -x "$T/rel/sub/harden-github"
ln -s "$T/src/harden-github" "$T/one/link"; mkdir "$T/ln"; ln -s "$T/src/harden-github" "$T/ln/harden-github"
run_install --install "$T/ln"
check "a link to this script is as good" test -L "$T/ln/harden-github"
rm "$T/bin/gh"; run_install --install "$T/nogh"
check "works before gh is installed" test -x "$T/nogh/harden-github"
teardown

TEST="--install refuses what cannot work"
setup
mkdir -p "$T/d/harden-github"; touch "$T/file"
for bad in "" "$T/a:b" "$T/a\$b" "$T/a\"b" "$T/d" "$T/file" "$T/file/sub"; do
    run_install --install "$bad"
    check "exit 2 for '$bad'" test "$RC" -eq 2
done
run_install --install --codeql
check "not with other options" grep -q "cannot be combined" <<<"$OUT"
OUT=$(PATH="$T/bin:$PATH" HOME="$T" bash -s -- --install <"$REAL_SCRIPT" 2>&1); RC=$?
check "piped into bash: says to download it" grep -q "download it first" <<<"$OUT"
if ((EUID == 0)); then
    SUDO_USER=anna run_install --install
    check "with sudo and no directory: exit 2" test "$RC" -eq 2
    check "with sudo and no directory: says why" grep -q "without sudo" <<<"$OUT"
    SUDO_USER=anna run_install --install "$T/system"
    check "with sudo and a directory" test -x "$T/system/harden-github"
fi
check "nothing in the home directory" test ! -e "$T/.local"
teardown

TEST="--install where only root may write"
protected; echo old >"$SCRIPT"
run_install --install "$T/my bin" --dry-run
check "dry run: mentions sudo, does not use it" test "$(grep -c '(with sudo)' <<<"$OUT") $(find "$T" -name sudo_calls | wc -l)" = "1 0"
touch "$T/sudo_fails"; run_install --install "$T/my bin"
check "no password: exit 2, unchanged" test "$RC $(<"$SCRIPT")" = "2 old"
rm "$T/sudo_fails" "$T/sudo_calls"; run_install --install "$T/my bin"
check "exit 0" test "$RC" -eq 0
check "installed" same "$SCRIPT" "$REAL_SCRIPT"
check "sudo once" test "$(grep -c SUDO "$T/sudo_calls")" = 1
unprotect

# install_to DIR... — copies of the script in directories below $T.
install_to() { local d; for d in "$@"; do mkdir -p "$T/$d"; cp "$REAL_SCRIPT" "$T/$d/harden-github"; done; }

TEST="--uninstall the running copy"
setup; install_to src one two
echo mine >"$T/src/other"; cp "$REAL_SCRIPT" "$T/src/harden-github.bak"
mkdir "$T/links"; ln -s "$T/src/harden-github" "$T/links/harden-github"
IN_PATH=$T/links:$T/one
run_install --uninstall --dry-run
check "dry run: exit 0" test "$RC" -eq 0
check "dry run: lists script, backup and link" test "$(grep -cxE "  $T/(src/harden-github|src/harden-github.bak|links/harden-github)" <<<"$OUT")" -eq 3
check "dry run: nothing deleted" test -e "$T/src/harden-github"
run_install --uninstall
check "nobody to ask: exit 2, nothing deleted" test "$RC $(find "$T/src" "$T/links" -name 'harden*' | wc -l)" = "2 3"
check "nobody to ask: says what to do" grep -q "add --yes" <<<"$OUT"
OUT=$(cd "$T/src" && echo n | PATH="$T/bin:$PATH" HOME="$T" TMPDIR="$T" timeout 20 script -qec "./harden-github --uninstall" /dev/null 2>&1); RC=$?
check "answered no: exit 1, nothing deleted" test "$RC $(find "$T/src" "$T/links" -name 'harden*' | wc -l)" = "1 3"
run_install --uninstall --yes
check "exit 0" test "$RC" -eq 0
check "deleted, other files stay" test "$(find "$T/src" "$T/links" ! -type d) $(<"$T/src/other")" = "$T/src/other mine"
check "the link is gone" test ! -L "$T/links/harden-github"
check "names the copy that is left" grep -qxF "  $T/one/harden-github --uninstall $T/one" <<<"$OUT"
check "that copy still there" same "$T/one/harden-github" "$REAL_SCRIPT"
check "no GitHub calls" test ! -s "$T/calls"
IN_PATH=""
run_install --uninstall "$T/two" -y
check "from a directory" test "$RC" = 0 -a ! -e "$T/two/harden-github"
check "the running one stays" test -e "$T/src/harden-github"
teardown

TEST="--uninstall leaves alone what is not ours"
setup; install_to src one; mkdir "$T/other" "$T/link"
echo "somebody's" >"$T/other/harden-github"; echo mine >"$T/one/harden-github.bak"
run_install --uninstall "$T/other" --yes
check "another program: exit 2, still there" test "$RC $(<"$T/other/harden-github")" = "2 somebody's"
run_install --uninstall "$T/one" --yes
check "backup of another program stays" test "$(ls "$T/one") $(<"$T/one/harden-github.bak")" = "harden-github.bak mine"
check "and it says so" grep -q "harden-github.bak is not a version of this script and stays" <<<"$OUT"
run_install --uninstall "$T/one" --yes
check "nothing there: exit 2" test "$RC" -eq 2
ln -s "$T/src/harden-github" "$T/link/harden-github"
run_install --uninstall "$T/link" --yes
check "a link that is named: only the link" test ! -L "$T/link/harden-github" -a -e "$T/src/harden-github"
run_install --uninstall --install
check "not with other options" grep -q "cannot be combined" <<<"$OUT"
if command -v git >/dev/null; then     # not in the uutils container of the CI
    git -C "$T/src" init -q && git -C "$T/src" add harden-github
    run_install --uninstall --yes
    check "git checkout: exit 2, stays" test "$RC" = 2 -a -e "$T/src/harden-github"
    ln -s "$T/src/harden-github" "$T/link/harden-github"
    IN_PATH=$T/link run_install --uninstall --yes
    check "link to a checkout: only the link" test "$RC" = 0 -a ! -L "$T/link/harden-github" -a -e "$T/src/harden-github"
    IN_PATH=""
fi
teardown

TEST="--uninstall where only root may write"
protected; cp "$SCRIPT" "$T/mine"
touch "$T/sudo_fails"; run_as_user --uninstall --yes
check "no password: exit 2, still there" test "$RC" = 2 -a -e "$SCRIPT"
rm "$T/sudo_fails" "$T/sudo_calls"; run_as_user --uninstall --yes
check "exit 0" test "$RC" -eq 0
check "deleted" test ! -e "$SCRIPT"
check "sudo once, only for rm" test "$(grep -c SUDO "$T/sudo_calls") $(grep -c 'SUDO -- rm -f -- ' "$T/sudo_calls")" = "1 1"
unprotect

TEST="--update keeps the script when something is wrong"
installed
# shellcheck disable=SC2016  # jq filters
for bad in '.content = .content[0:4000]' '.sha = "0123456789012345678901234567890123456789"' 'del(.content)'; do
    release 99.0.0 "$bad"; run --update
    check "damaged download: exit 2 for $bad" test "$RC" -eq 2
    check "damaged download: says so" grep -q "damaged (wrong checksum); nothing was changed" <<<"$OUT"
done
release 99.0.0; route GET "$PROJECT/releases/latest" 200 '{"tag_name":"v99.0.1"}'
file_answer=$(jq -Rsc --arg sha "$(printf 'blob 3\0hi\n' | sha1sum | cut -c 1-40)" '{sha: $sha, content: @base64}' <<<hi)
route GET "$PROJECT/contents/harden-github?ref=v99.0.1" 200 "$file_answer"
run --update
check "not our script" grep -q "does not contain a valid script" <<<"$OUT"
for tag in '"latest"' '"v1.2"' '"v1.2.3; rm -rf x"' null; do
    route GET "$PROJECT/releases/latest" 200 "{\"tag_name\":$tag}"; run --update
    check "odd release name $tag" grep -q "unexpected data from API" <<<"$OUT"
done
route GET "$PROJECT/releases/latest" 404 '{"message":"Not Found"}'; run --update
check "no release: exit 2" test "$RC" -eq 2
touch "$T/logged_out"; run --update
check "no login: says how" grep -q "gh auth login" <<<"$OUT"
if ((EUID == 0)); then
    SUDO_USER=anna run --update
    check "started with sudo: says to leave it out" grep -q "run it without sudo: the login belongs to anna" <<<"$OUT"
fi
rm "$T/logged_out"
check "script untouched" same "$SCRIPT" "$REAL_SCRIPT"
check "no backup, no leftovers" test "$(find "$T/my bin" -type f | wc -l)" -eq 1
release 99.0.0
mkdir "$T/my bin/.git"; run --update
check "git checkout: not touched" grep -q "part of a git checkout; update it with git pull" <<<"$OUT"
check "git checkout: exit 2" test "$RC" -eq 2
run --update --repo o/r
check "not with other options" test "$RC" -eq 2
SCRIPT=$REAL_SCRIPT
teardown

# --- Progress --------------------------------------------------------------------------------------
TEST="progress between repositories"
setup
run
check "none for a single repository" test "$(grep -c ' elapsed ' <<<"$OUT")" -eq 0
printf 'o/r\no/b\no/c\n' >"$T/repo_list"
run
check "one line per repository, also after a failed one" test "$(grep -c '^\[[123]/3\] elapsed ' <<<"$OUT")" -eq 3
check "estimate between repositories" test "$(grep -B1 '^--- o/b ---' <<<"$OUT" | head -n 1 |
    grep -cE '^\[1/3\] elapsed [0-9]+s, est\. time left [0-9]+s, est\. finish [0-9]{1,2}:[0-9]{2} [AP]M$')" -eq 1
check "no estimate after the last one" grep -Eq '^\[3/3\] elapsed [0-9]+s$' <<<"$OUT"
teardown

# The estimate itself, with fixed numbers. 1798644600 is 2026-12-30 15:30:00 UTC.
eval "$(sed -n '/^duration() {/,/^}/p; /^progress() {/,/^}/p' "$SCRIPT")"
OUT=$(export TZ=UTC; progress 1 28 14 1798644600; progress 7 28 100 1798644600; progress 1 300 25 1798644600; progress 28 28 363 1798644600)
check "calculation" test "$OUT" = "[1/28] elapsed 14s, est. time left 6m 18s, est. finish 3:36 PM
[7/28] elapsed 1m 40s, est. time left 5m 0s, est. finish 3:35 PM
[1/300] elapsed 25s, est. time left 2h 4m, est. finish 5:34 PM
[28/28] elapsed 6m 3s"

# --- Text file -------------------------------------------------------------------------------------
TEST="--output"
setup; mkdir "$T/out dir"
run --output "$T/out dir"
f=$(ls "$T/out dir")
check "exit 0" test "$RC" -eq 0
check "automatic name with underscores only" grep -Eq '^harden_github_[0-9]{4}_[0-9]{2}_[0-9]{2}_[0-9]{6}\.txt$' <<<"$f"
check "says where" grep -qF "Output saved to $T/out dir/$f" <<<"$OUT"
check "same text as on screen" test "$(sed 1d "$T/out dir/$f")" = "$(sed '$d' <<<"$OUT")"
check "readable by the owner only" test "$(stat -c %a "$T/out dir/$f")" = 600
run -o "$T/my report"
run -o "$T/my report"
check "spaces in a file name become underscores" test -s "$T/my_report.txt"
check "a second run is appended" test "$(grep -c '^=== harden-github ' "$T/my_report.txt")" -eq 2
teardown
setup; run --output="$T/none/x.txt"
check "missing directory: exit 2" test "$RC" -eq 2
check "missing directory: no call" test ! -s "$T/calls"
run --output=
check "empty value: exit 2" test "$RC" -eq 2
teardown
setup
# shellcheck disable=SC2088  # literally, as after --output=
HOME=$T run -o "~/home.txt"
check "~ is the home directory" test -s "$T/home.txt"
route GET repos/o/r/private-vulnerability-reporting 502 '{"message":"Bad Gateway"}'
run -o "$T/err"
check "messages on stderr are in the file too" grep -q "retry 1/3" "$T/err.txt"
check "exit code of the run is kept" test "$RC" -eq 1
teardown

TEST="--output of an interrupted run is complete"
setup
SCRIPT_ARGS=(-o "$T/log.txt"); interrupt TERM group; SCRIPT_ARGS=()
check "exit 130" test "$RC" -eq 130
check "summary on screen" grep -q "INTERRUPTED while processing: o/r" <<<"$OUT"
check "summary in the file" grep -q "INTERRUPTED while processing: o/r" "$T/log.txt"
teardown

# --- Link to a changed repository ------------------------------------------------------------------
TEST="web address under a changed repository"
setup; run
check "not when nothing changed" test "$(grep -c "↳" <<<"$OUT")" -eq 0
route GET repos/o/r 200 "$(repo_json '.html_url = "https://git.example.com/o/r"')"
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
run --dry-run
check "dry run: shown for what would change" grep -q "↳ https://git.example.com/o/r" <<<"$OUT"
rm -rf "$T/count"
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
route PUT repos/o/r/private-vulnerability-reporting 204 ''
run
check "after a change, directly above the summary" test "$(grep -B1 -m1 '^=====' <<<"$OUT" | head -n 1)" = "  ↳ https://git.example.com/o/r"
teardown
setup
route GET repos/o/r 200 "$(repo_json '.html_url = "https://x\u001b[31m"')"
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
route PUT repos/o/r/private-vulnerability-reporting 204 ''
route GET repos/o/r/immutable-releases 500 '{"message":"Server Error"}'
run --immutable-releases
check "shown although a later step failed; odd address replaced" grep -q "↳ https://github.com/o/r$" <<<"$OUT"
check "exit 1" test "$RC" -eq 1
teardown

# --- dependabot.yml --------------------------------------------------------------------------------
TEST="dependabot.yml covers what the repository uses"
setup
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 404 '{"message":"Not Found"}'
route PUT repos/o/r/contents/.github/dependabot.yml 201 '{}'
tree .github/workflows/ci.yml Dockerfile web/package.json web/package-lock.json web/packages/a/package.json \
    web/node_modules/x/package.json a/requirements.txt b/requirements-dev.txt go.mod Cargo.toml Cargo.lock crates/x/Cargo.toml docs/compose.yaml
run --dependabot
y=$(committed .github/dependabot.yml)
check "exit 0" test "$RC" -eq 0
check "ecosystems" test "$(sed -n 's/.*package-ecosystem: "\(.*\)"/\1/p' <<<"$y" | paste -sd ' ' -)" = "npm pip cargo gomod docker docker-compose github-actions"
check "lock file decides, node_modules ignored" test "$(grep -A1 '"npm"' <<<"$y" | tail -n 1)" = '    directory: "/web"'
check "several directories" test "$(grep -A3 '"pip"' <<<"$y" | tail -n 3 | tr -d '\n')" = '    directories:      - "/a"      - "/b"'
check "one block of settings per ecosystem" test "$(grep -c 'default-days: 7' <<<"$y")" -eq 7
check "malware alerts: link to the switch" grep -q "malware alerts: .*github.com/o/r/settings/security_analysis" <<<"$OUT"
teardown
setup
route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 404 '{"message":"Not Found"}'
route GET 'repos/o/r/git/trees/main?recursive=1' 200 '{"truncated":true,"tree":[{"type":"blob","mode":"100644","path":"Dockerfile"}]}'
run --dependabot --ci auto --trivy
check "incomplete file list: exit 1" test "$RC" -eq 1
check "incomplete file list: nothing written" test -z "$(writes)"
teardown

# --- CI --------------------------------------------------------------------------------------------
CI=.github/workflows/ci.yml
TEST="--ci chooses the trigger"
setup
tree Dockerfile package-lock.json
route PUT "repos/o/r/contents/$CI" 201 '{}'
run --ci auto
y=$(committed "$CI")
check "container: exit 0" test "$RC" -eq 0
check "container: only on release" test "$(events "$y" | tr -d ' \n')" = "release:types:[published]"
check "container: publishes" grep -q "podman push" <<<"$y"
check "actions are pinned" test "$(grep 'uses:' <<<"$y" | grep -cvE '@[0-9a-f]{40} # v')" -eq 0
: >"$T/calls"
run --ci push
y=$(committed "$CI")
check "push: pull requests and default branch" test "$(events "$y" | tr -d ' \n')" = 'pull_request:push:branches:["main"]workflow_dispatch:'
check "push: builds, does not publish" test "$(grep -c "podman build" <<<"$y") $(grep -c "podman push\|packages: write" <<<"$y")" = "1 0"
: >"$T/calls"
tree x:tool README.md
run --ci auto
y=$(committed "$CI")
check "no container: on push" grep -q "branches: \[\"main\"\]" <<<"$y"
check "no container: checks scripts" grep -q "shellcheck" <<<"$y"
: >"$T/calls"
run --ci release
check "release for any repository" test "$(events "$(committed "$CI")" | tr -d ' \n')" = "release:types:[published]"
: >"$T/calls"
tree README.md
run --ci auto
check "nothing to check: nothing written" test -z "$(writes)"
teardown

TEST="--ci leaves existing workflows alone"
setup
tree Dockerfile .github/workflows/build.yml
run --ci push
check "exit 0" test "$RC" -eq 0
check "no writes" test -z "$(writes)"
check "says so" grep -q "workflows already present (build.yml)" <<<"$OUT"
run --ci sometimes
check "unknown mode: exit 2" test "$RC" -eq 2
teardown

TEST="workflow scope missing"
setup
tree Dockerfile
echo "repo, security_events" >"$T/scopes"
run --ci auto
check "exit 1" test "$RC" -eq 1
check "says what to do" grep -q "gh auth refresh --scopes workflow" <<<"$OUT"
check "no writes" test -z "$(writes)"
teardown

TEST="a branch that needs pull requests gets one"
setup
tree x:tool
route GET repos/o/r/branches/main 200 '{"name":"main","commit":{"sha":"abc"}}'
route PUT "repos/o/r/contents/$CI" 409 '{"message":"Could not update file: Changes must be made through a pull request."}'
seq_route PUT "repos/o/r/contents/$CI" 201 '{}'
route GET 'repos/o/r/pulls?state=open&head=o%3Aharden-github%2Fci.yml' 200 '[]'
route POST repos/o/r/git/refs 201 '{}'
route POST repos/o/r/pulls 201 '{"html_url":"https://github.com/o/r/pull/5"}'
run --ci auto
check "exit 0" test "$RC" -eq 0
check "branch from the head commit" test "$(body_of POST repos/o/r/git/refs)" = '{"ref":"refs/heads/harden-github/ci.yml","sha":"abc"}'
check "committed there" test "$(grep "^PUT repos/o/r/contents/$CI " "$T/calls" | tail -n 1 | grep -c '"branch":"harden-github/ci.yml"')" -eq 1
check "link shown" grep -q "opened https://github.com/o/r/pull/5" <<<"$OUT"
rm -rf "$T/count"; : >"$T/calls"
route GET 'repos/o/r/pulls?state=open&head=o%3Aharden-github%2Fci.yml' 200 '[{"html_url":"https://github.com/o/r/pull/5"}]'
run --ci auto
check "no second pull request" test "$(calls_matching '^POST')" -eq 0
teardown

TEST="a branch left from a closed pull request is brought up to date, not proposed as it is"
for case in same old; do
    setup
    tree x:tool
    route GET repos/o/r/branches/main 200 '{"name":"main","commit":{"sha":"abc"}}'
    route PUT "repos/o/r/contents/$CI" 409 '{"message":"Could not update file: Changes must be made through a pull request."}'
    seq_route PUT "repos/o/r/contents/$CI" 422 '{"message":"Invalid request.\n\n\"sha\" wasn'"'"'t supplied."}'
    seq_route PUT "repos/o/r/contents/$CI" 200 '{}'
    route GET 'repos/o/r/pulls?state=open&head=o%3Aharden-github%2Fci.yml' 200 '[]'
    route POST repos/o/r/git/refs 422 '{"message":"Reference already exists"}'
    route POST repos/o/r/pulls 201 '{"html_url":"https://github.com/o/r/pull/6"}'
    text="name: old"
    [[ $case == old ]] || text=$(run --ci auto >/dev/null; committed "$CI"; rm -rf "$T/count"; : >"$T/calls")
    route GET "repos/o/r/contents/$CI?ref=harden-github%2Fci.yml" 200 \
        "$(jq -nc --arg t "$text" '{sha: "0ld", content: ($t + "\n" | @base64)}')"
    run --ci auto
    check "$case: exit 0" test "$RC" -eq 0
    check "$case: link shown" grep -q "opened https://github.com/o/r/pull/6" <<<"$OUT"
    puts=2
    [[ $case == same ]] || puts=3
    check "$case: number of commits tried" test "$(calls_matching '^PUT')" -eq "$puts"
    if [[ $case == old ]]; then
        check "old: last commit replaces the old file" test "$(grep '^PUT' "$T/calls" | tail -n 1 | grep -c '"sha":"0ld"')" -eq 1
    fi
    teardown
done

# --- Trivy -----------------------------------------------------------------------------------------
TRIVY=.github/workflows/trivy.yml
TEST="--trivy runs when the CI runs"
for case in "push:|on:§  pull_request:§  push:§    branches: [main]" "release:|on:§  release:§    types: [published]" \
    "release:|on:§  push:§    tags: [\"v*\"]" "push:|on: [push, pull_request]" "push:|\"on\": push"; do
    setup
    tree Dockerfile "$CI"
    file "$CI" "$(tr '§' '\n' <<<"${case#*|}")"$'\njobs:'
    route PUT "repos/o/r/contents/$TRIVY" 201 '{}'
    run --trivy
    y=$(events "$(committed "$TRIVY")")
    check "exit 0 for ${case#*|}" test "$RC" -eq 0
    check "${case%%|*} for ${case#*|}" grep -q "^  ${case%%|*}" <<<"$y"
    check "not weekly" test "$(grep -c schedule <<<"$y")" -eq 0
    teardown
done

TEST="--trivy-weekly"
setup
tree Dockerfile "$CI"
file "$CI" $'on:\n  release:\n    types: [published]\njobs:\n  a:\n    steps:\n      - uses: aquasecurity/trivy-action@0'
route PUT "repos/o/r/contents/$TRIVY" 201 '{}'
run --trivy --trivy-weekly
y=$(events "$(committed "$TRIVY")")
check "scan at release already there" grep -q "Trivy already scans in ci.yml" <<<"$OUT"
check "only the weekly scan is added" test "$(grep -c '^  schedule:' <<<"$y") $(grep -c '^  \(push\|release\)' <<<"$y")" = "1 0"
own=$(committed "$TRIVY" | sed 's/v7.0.1/v9.9.9/')
teardown
setup
tree README.md "$TRIVY"
file "$TRIVY" "$own"
route PUT "repos/o/r/contents/$TRIVY" 200 '{}'
run --trivy
y=$(committed "$TRIVY")
check "own file: replaced by blob id" test "$(body_of PUT "repos/o/r/contents/$TRIVY" | jq -r .sha)" = 0ld
check "own file: trigger added, weekly kept" test "$(events "$y" | grep -c '^  \(push\|schedule\)')" -eq 2
check "own file: the rest is untouched" test "$(sed '1,/^permissions/d' <<<"$y")" = "$(sed '1,/^permissions/d' <<<"$own")"
teardown

# --- Workflows where actions are restricted ----------------------------------------------------------
# uses TEXT — the actions a workflow uses, without comments.
uses() { grep -v '^ *#' <<<"$1" | grep 'uses:' || true; }
AP=repos/o/r/actions/permissions
SEL=repos/o/r/actions/permissions/selected-actions

TEST="workflows without actions where the policy may refuse them"
# shellcheck disable=SC2089  # JSON
for policy in '200 {"allowed_actions":"local_only"}' '200 {"allowed_actions":"selected"}' '403 {"message":"Forbidden"}'; do
    setup
    tree Dockerfile x:tool README.md
    route GET "$AP" "${policy%% *}" "${policy#* }"
    route GET "$SEL" 200 '{"github_owned_allowed":true,"verified_allowed":false,"patterns_allowed":[]}'
    route PUT "repos/o/r/contents/$CI" 201 '{}'
    route PUT "repos/o/r/contents/$TRIVY" 201 '{}'
    run --ci push --trivy --trivy-weekly
    y=$(committed "$CI")
    check "exit 0 for $policy" test "$RC" -eq 0
    check "CI: no actions for $policy" test -z "$(uses "$y")"
    check "CI: still scans the image" test "$(grep -c 'sha256sum --check' <<<"$y") $(grep -c 'trivy" image --input' <<<"$y")" = "1 1"
    check "CI: every job checks out" test "$(grep -c '^  [a-z]*:$' <<<"$(sed '1,/^jobs:/d' <<<"$y")") $(grep -c 'git fetch' <<<"$y")" = "2 2"
    check "policy looked up once" test "$(calls_matching "^GET $AP ")" -eq 1
    teardown
done
setup
tree package-lock.json
route GET "$AP" 200 '{"allowed_actions":"local_only"}'
route PUT "repos/o/r/contents/$TRIVY" 201 '{}'
run --trivy --trivy-weekly
y=$(committed "$TRIVY")
check "Trivy: no actions" test -z "$(uses "$y")"
check "Trivy: pinned by version and checksum" test "$(grep -cE '^  TRIVY_(VERSION: "[0-9.]+|SHA256: "[0-9a-f]{64})"$' <<<"$y")" -eq 2
check "Trivy: scans the files" grep -q 'trivy" fs . --scanners vuln,secret' <<<"$y"
teardown

TEST="scan without anything to depend on"
setup
tree x:tool; route PUT "repos/o/r/contents/$TRIVY" 201 '{}'; run --trivy
check "says that it looks for secrets only" grep -q "no dependency files on 'main'" <<<"$OUT"
check "pushes are not cancelled by the next one" grep -q "github.event_name == 'pull_request' && github.ref || github.run_id" <<<"$(committed "$TRIVY")"
blocked=$(committed "$TRIVY")
teardown

TEST="a generated workflow that the policy blocks is repaired"
setup
tree package-lock.json "$TRIVY"
file "$TRIVY" "${blocked/trigger: push/trigger: push weekly}"
route PUT "repos/o/r/contents/$TRIVY" 200 '{}'
run --trivy
check "actions allowed: left alone" test -z "$(writes)"
route GET "$AP" 200 '{"allowed_actions":"selected"}'
route GET "$SEL" 200 '{"github_owned_allowed":true,"verified_allowed":false,"patterns_allowed":["aquasecurity/*"]}'
run --trivy
check "Trivy's actions allowed by name: left alone" test -z "$(writes)"
route GET "$AP" 200 '{"allowed_actions":"local_only"}'
run --status
check "status says so" grep -q "Trivy scan together with the CI.*CANNOT RUN: actions not allowed here; repair with --trivy" <<<"$OUT"
run --trivy
y=$(committed "$TRIVY")
check "replaced by blob id" test "$(body_of PUT "repos/o/r/contents/$TRIVY" | jq -r .sha)" = 0ld
check "no actions left" test -z "$(uses "$y")"
check "same triggers" test "$(events "$y" | grep -c '^  \(push\|schedule\)')" -eq 2
teardown
setup
tree Dockerfile "$CI"
file "$CI" $'name: Release\n\n# Created by harden-github, trigger: release\non:\n  release:\n    types: [published]\njobs:\n  a:\n    steps:\n      - uses: actions/checkout@v4'
route GET "$AP" 200 '{"allowed_actions":"local_only"}'
route PUT "repos/o/r/contents/$CI" 200 '{}'
run --ci auto
y=$(committed "$CI")
check "CI too: no actions left" test -z "$(uses "$y")"
check "CI too: still only on release, still publishes" test "$(events "$y" | tr -d ' \n') $(grep -c 'podman push' <<<"$y")" = "release:types:[published] 1"
teardown

TEST="a workflow repaired by hand stays"
setup
tree x:tool "$TRIVY"
file "$TRIVY" "name: Trivy

# Created by harden-github, trigger: push weekly. Edited by hand since:
# no \"uses:\" in here, for the reason given in ci.yml.
on:
  pull_request:
  push:
    branches: [\"main\"]
  schedule:
    - cron: \"23 6 * * 1\"

jobs:
  files:
    env:
      TRIVY_VERSION: \"99.0.0\"
      TRIVY_SHA256: abc"
route GET "$AP" 200 '{"allowed_actions":"local_only"}'
route PUT "repos/o/r/contents/$CI" 201 '{}'
run --trivy --trivy-weekly --ci auto
check "exit 0" test "$RC" -eq 0
check "not touched" test "$(calls_matching "^PUT repos/o/r/contents/$TRIVY")" -eq 0
teardown

TEST="an old Trivy release is replaced"
setup
tree package-lock.json "$TRIVY"
own=$(printf '%s\n' 'name: Trivy' '' '# Created by harden-github, trigger: push' 'on:' '  push:' '' '# mine' 'env:' \
    '  TRIVY_VERSION: "0.9.1"' '  TRIVY_SHA256: "old"' 'jobs:')
file "$TRIVY" "$own"
route GET "$AP" 200 '{"allowed_actions":"local_only"}'
route PUT "repos/o/r/contents/$TRIVY" 200 '{}'
run --trivy
y=$(committed "$TRIVY")
check "version and checksum together" test "$(sed -n 's/^readonly \(TRIVY_VERSION\|TRIVY_SHA256\)=/  \1: /p' "$SCRIPT")" = "$(grep '^  TRIVY_' <<<"$y")"
check "the rest stays" test "$(sed '1,/^# mine/d; /TRIVY_/d' <<<"$y")" = $'env:\njobs:'
teardown

# --- Strict ----------------------------------------------------------------------------------------
TEST="--all does not include --strict, --ci or --trivy"
setup; run --all
check "no such calls" test "$(calls_matching 'rulesets|git/trees|actions/permissions ')" -eq 0
teardown

TEST="--require-pr"
setup
route GET repos/o/r/branches/main/protection 200 "$COMPLIANT"
seq_route GET repos/o/r/branches/main/protection 200 "$(jq -c '.required_pull_request_reviews = {"required_approving_review_count":0}' <<<"$COMPLIANT")"
route PUT repos/o/r/branches/main/protection 200 '{}'
run --require-pr
b=$(body_of PUT repos/o/r/branches/main/protection)
check "exit 0" test "$RC" -eq 0
check "no approval needed" jq -e '.required_pull_request_reviews.required_approving_review_count == 0 and .enforce_admins' <<<"$b"
teardown
setup
route GET repos/o/r/branches/main/protection 200 "$(jq -c '.required_pull_request_reviews = {"required_approving_review_count":2}' <<<"$COMPLIANT")"
run --require-pr
check "existing review rule stays" test -z "$(writes)"
teardown

TEST="--pin-actions"
setup
tree "$CI"
route GET repos/o/r/actions/permissions 200 '{"enabled":true,"allowed_actions":"all","sha_pinning_required":false}'
file "$CI" $'jobs:\n  a:\n    steps:\n      - uses: actions/checkout@v4\n      - uses: ./local\n      - uses: a/b@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7'
run --pin-actions
check "unpinned action: not turned on" test -z "$(writes)"
check "unpinned action: named" grep -q "pin these actions first: actions/checkout@v4$" <<<"$OUT"
file "$CI" $'      - uses: a/b@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7'
rm -rf "$T/count"
seq_route GET repos/o/r/actions/permissions 200 '{"enabled":true,"allowed_actions":"all","sha_pinning_required":true}'
route PUT repos/o/r/actions/permissions 204 ''
run --pin-actions
check "all pinned: exit 0" test "$RC" -eq 0
check "other settings kept" test "$(body_of PUT repos/o/r/actions/permissions)" = '{"enabled":true,"allowed_actions":"all","sha_pinning_required":true}'
teardown

TEST="--protect-tags"
RS='repos/o/r/rulesets?per_page=100'
setup
route GET "$RS" 200 '[]'
seq_route GET "$RS" 200 '[{"id":7,"name":"harden-github: protect version tags","target":"tag","enforcement":"active"}]'
route POST repos/o/r/rulesets 201 '{}'
run --protect-tags
check "exit 0" test "$RC" -eq 0
check "rules" jq -e '.target == "tag" and ([.rules[].type] == ["deletion","non_fast_forward","update"])' <<<"$(body_of POST repos/o/r/rulesets)"
: >"$T/calls"
route GET "$RS" 200 '[{"id":3,"name":"mine","target":"tag","enforcement":"active"}]'
run --protect-tags
check "own ruleset of the user stays" test -z "$(writes)"
route GET "$RS" 403 '{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}'
run --protect-tags
check "not on this plan: notice" grep -Eq "Compliant with notices: +1" <<<"$OUT"
teardown

# --- Branches protected by rulesets ------------------------------------------------------------------
# ruleset ID NAME BYPASS_JSON TYPE... — an active ruleset for the default branch. BYPASS_JSON "" = GitHub does not say.
RULE_LIST='[]'
ruleset() {
    local id=$1 name=$2 bypass=$3
    shift 3
    RULE_LIST=$(jq -c --argjson id "$id" '. + [ $ARGS.positional[] | {type: ., ruleset_id: $id, ruleset_source_type: "Repository"} ]' \
        --args "$@" <<<"$RULE_LIST")
    route GET 'repos/o/r/rules/branches/main?per_page=100' 200 "$RULE_LIST"
    route GET "repos/o/r/rulesets/$id" 200 "$(jq -nc --arg n "$name" --argjson id "$id" --argjson b "${bypass:-null}" \
        '{id: $id, name: $n, enforcement: "active"} + (if $b == null then {} else {bypass_actors: $b} end)')"
}
ruled_setup() {
    setup
    RULE_LIST='[]'
    route GET repos/o/r/branches/main/protection 404 '{"message":"Branch not protected"}'
}
ROLE='[{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"always"}]'

TEST="rulesets: count as branch protection"
ruled_setup; ruleset 11 "main rules" '[]' deletion non_fast_forward required_linear_history
run
check "exit 0" test "$RC" -eq 0
check "nothing added" test -z "$(writes)"
check "says which" grep -qF "'main' already protected by ruleset 'main rules', for admins too" <<<"$OUT"
run --require-pr
check "no pull request rule: classic protection" test "$(calls_matching '^PUT repos/o/r/branches/main/protection')" -ge 1
check "and why" grep -qF "ruleset 'main rules' covers only a part of this" <<<"$OUT"
run --status
check "status: force pushes" grep -Eq "^  \[x\] Block force pushes .* ruleset 'main rules'$" <<<"$OUT"
check "status: deletion" grep -Eq "^  \[x\] Block deletion .* ruleset 'main rules'$" <<<"$OUT"
check "status: admins" grep -Eq "^  \[x\] Branch protection also applies to admins +nobody can bypass ruleset 'main rules'$" <<<"$OUT"
check "status: pull requests off" grep -Eq "^  \[ \] Default branch only changes by pull request$" <<<"$OUT"
teardown

TEST="rulesets: together, and with --require-pr"
ruled_setup; ruleset 11 "a" '[]' deletion; ruleset 12 "b" '[]' non_fast_forward pull_request
run --require-pr
check "nothing added" test -z "$(writes)"
check "names both" grep -qF "by ruleset 'a', 'b', for admins too" <<<"$OUT"
teardown

TEST="rulesets: one that can be bypassed is not enough"
for bypass in "$ROLE" ""; do
    ruled_setup; ruleset 11 "loose" "$bypass" deletion non_fast_forward pull_request
    run --status
    check "status: off, and why" grep -Eq "^  \[ \] Block force pushes .* only in ruleset 'loose', which some may bypass$" <<<"$OUT"
    check "status: admins off" grep -Eq "^  \[ \] Branch protection also applies to admins$" <<<"$OUT"
    run
    check "classic protection is added" test "$(calls_matching '^PUT repos/o/r/branches/main/protection')" -ge 1
    # a second one without a way around it wins, in either order
    ruleset 9 "strict" '[]' deletion non_fast_forward; ruleset 12 "strict too" '[]' deletion
    : >"$T/calls"; run
    check "a strict one wins" test -z "$(writes)"
    check "names the strict one" grep -qF "by ruleset 'strict', for admins too" <<<"$OUT"
    teardown
done

TEST="rulesets: unclear or missing answers"
ruled_setup
route GET 'repos/o/r/rules/branches/main?per_page=100' 500 '{"message":"Server Error"}'
run --status
check "status: unknown, not off" grep -Eq "^  \[\?\] Block force pushes .* read rulesets: " <<<"$OUT"
check "status: exit 1" test "$RC" -eq 1
run
check "run: protected the classic way" test "$(calls_matching '^PUT repos/o/r/branches/main/protection')" -ge 1
for answer in '{"message":"x"}' '[{"ruleset_id":3}]' 'null'; do
    route GET 'repos/o/r/rules/branches/main?per_page=100' 200 "$answer"
    run --status
    check "status: unexpected data: $answer" grep -Eq "^  \[\?\] Block deletion .* unexpected ruleset data" <<<"$OUT"
done
route GET 'repos/o/r/rules/branches/main?per_page=100' 404 '{"message":"Not Found"}'
run --status
check "server without rulesets: off" grep -Eq "^  \[ \] Block force pushes to the default branch$" <<<"$OUT"
teardown

TEST="rulesets: not asked when classic protection is enough"
setup; run
check "no such call" test "$(calls_matching 'rules/branches')" -eq 0
route GET repos/o/r/branches/main/protection 200 '{"enforce_admins":{"enabled":false},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'
RULE_LIST='[]'; ruleset 11 "strict" '[]' deletion non_fast_forward
run --status
check "classic protection without admins stays off" grep -Eq "^  \[ \] Branch protection also applies to admins$" <<<"$OUT"
teardown

# --- Status ----------------------------------------------------------------------------------------
TEST="--status"
setup
tree "$CI"
file "$CI" $'on:\n  push:\n    branches: [main]\n  # comment\n  schedule:\n    - cron: "1 1 * * 1"\njobs:'
route GET repos/o/r/vulnerability-alerts 404 '{"message":"disabled"}'
route GET repos/o/r/actions/permissions 200 '{"enabled":true,"sha_pinning_required":false}'
route GET "$RS" 200 '[]'
run --status
check "exit 0" test "$RC" -eq 0
check "reads only" test -z "$(writes)"
check "on" grep -Fq "[x] Secret scanning" <<<"$OUT"
check "off" grep -Fq "[ ] Dependabot alerts" <<<"$OUT"
check "shows when workflows run" grep -Eq "\[x\] CI runs on every push .*ci.yml: push, schedule" <<<"$OUT"
check "link" grep -q "↳ https://github.com/o/r" <<<"$OUT"
route GET repos/o/r/vulnerability-alerts 500 '{"message":"Server Error"}'
run --status
check "unreadable is not off" grep -Fq "[?] Dependabot alerts" <<<"$OUT"
check "unreadable: exit 1" test "$RC" -eq 1
run --status --codeql
check "not together with changes" test "$RC" -eq 2
teardown

# --- TUI -------------------------------------------------------------------------------------------
# Driven through a pseudo-terminal made by script(1).
TEST="--tui without a terminal"
setup; run --tui </dev/null
check "exit 2" test "$RC" -eq 2
check "no call" test ! -s "$T/calls"
teardown

# tui_start ARGS... — start the TUI in a 100x40 terminal. Its screen goes to $T/screen, tui_keys types.
# (Background jobs start with SIGINT ignored, see interrupt. The trap is for the shell around the TUI:
# dash would die of the Ctrl-C that is meant for the TUI.)
tui_start() {
    mkfifo "$T/keys"
    : >"$T/screen"
    # shellcheck disable=SC2016  # expanded by the inner shell
    PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T" TERM=xterm TUI_SCRIPT=$SCRIPT TUI_ARGS="$*" TUI_AS="${AS_USER[*]}" \
        env --default-signal=INT script -qefc 'trap : INT; stty rows 40 cols 100; $TUI_AS "$TUI_SCRIPT" --tui $TUI_ARGS; echo "exit=$?"' "$T/screen" \
        <"$T/keys" >/dev/null 2>&1 &
    TUI_PID=$!
    exec {TUI_FD}>"$T/keys"
    SEEN=0
}

# tui_wait TEXT — wait until TEXT is drawn after the last key; on timeout, fail the check using it.
tui_wait() {
    local i
    for ((i = 0; i < 100; i++)); do
        if grep -aqF -- "$1" < <(tail -c "+$((SEEN + 1))" "$T/screen" | sed 's/\x1b\[[0-9;]*m//g'); then return 0; fi
        command -p sleep 0.1
    done
    OUT="waited for: $1"$'\n'$(tail -c "+$((SEEN + 1))" "$T/screen" | sed 's/\x1b\[[0-9;?]*[A-Za-z]/ /g' | tail -c 1500)
    return 1
}

# tui_keys KEY... — type; what is drawn before this does not count for the next tui_wait.
tui_keys() {
    SEEN=$(stat -c %s "$T/screen")
    printf '%b' "$@" >&"$TUI_FD"
}
# tui_stop — end of the test; a TUI that has not quit by now is killed instead of waited for.
tui_stop() {
    local i
    for ((i = 0; i < 30; i++)); do
        kill -0 "$TUI_PID" 2>/dev/null || break
        command -p sleep 0.1
    done
    kill "$TUI_PID" 2>/dev/null
    exec {TUI_FD}>&-
    wait "$TUI_PID" 2>/dev/null || true
}
DOWN='\e[B' ENTER='\r' SPACE=' '

TEST="TUI: select, preview, apply"
setup
route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":false}'
route PUT repos/o/r/private-vulnerability-reporting 204 ''
tui_start -o "$T"
check "starts" tui_wait "Repositories: 0 of 1"
check "colours" grep -aqF $'\e[1;33mD\e[0m' "$T/screen"
check "every option shows its key" tui_wait "D ▐ ▌ --dependabot"
check "link to the project" grep -aqF $'\e]8;;https://github.com/upmcplanetracker/github-repo-hardening-scripts\e\\' "$T/screen"
check "login shown" grep -aq "Logged in to github.com as tester" "$T/screen"
tui_keys d; check "nothing ticked: says so" tui_wait "Tick a repository first"
tui_keys x; check "nothing to stop: says so" tui_wait "Nothing is running"
tui_keys "$SPACE"; check "select" tui_wait "▐X▌ o/r"
tui_keys I; check "a letter ticks its option" tui_wait "I ▐X▌ --immutable-releases"
check "command line" tui_wait "harden-github --immutable-releases -o $T"
tui_keys S; check "CI on push" tui_wait "S ▐X▌ --ci push"
tui_keys L; check "CI options exclude each other" tui_wait "S ▐ ▌ --ci push"
check "the other one is on" tui_wait "L ▐X▌ --ci release"
tui_keys L; check "off again" tui_wait "L ▐ ▌ --ci release"
tui_keys d; check "dry run runs" tui_wait "Dry run (no changes) for 1 repository: done"
check "dry run writes nothing" test -z "$(writes)"
tui_keys c; check "copied (OSC 52)" tui_wait $'\e]52;c;'
tui_keys o; check "options hidden" tui_wait "▶ 1 repository selected, --immutable-releases"
tui_keys o; check "options come back" tui_wait "▼ Options"
seq_route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
rm -rf "$T/count"
tui_keys a; check "asks first" tui_wait "Apply to 1 repository"
tui_keys a a a; command -p sleep 0.5
check "a held key is no answer: nothing written" test -z "$(writes)"
tui_keys y; check "apply runs" tui_wait "Applying to 1 repository: done"
check "written" test "$(writes)" = "PUT repos/o/r/private-vulnerability-reporting "
check "link to the repository" grep -aq "↳ https://github.com/o/r" "$T/screen"
tui_keys q; check "quits, exit 0" tui_wait "exit=0"
check "terminal given back" tui_wait $'\e[?1049l'
tui_stop
check "output in text files" test "$(cat "$T"/harden_github_*.txt | grep -c '^Authenticated as tester')" -eq 2
check "temp dir removed" test -z "$(find "$T" -maxdepth 1 -name 'harden-github.*')"
teardown

TEST="TUI: browse and turn a setting off"
setup
tree README.md
route GET repos/o/r/actions/permissions 200 '{"enabled":true,"sha_pinning_required":false}'
route GET "$RS" 200 '[]'
tui_start
tui_wait "Repositories: 0 of 1"
tui_keys 2; check "browse" tui_wait "Browse: choose a repository"
tui_keys "$ENTER"; check "settings" tui_wait "I ▐X▌ Immutable releases"
check "address of the repository" grep -aq " https://github.com/o/r" "$T/screen"
tui_keys I; check "marked" tui_wait "will be turned off"
tui_keys "$ENTER"; check "asks, back is preselected" tui_wait "> b Back"
check "names it" tui_wait "Turn OFF: Immutable releases"
tui_keys "$ENTER"; check "back keeps the mark" tui_wait "will be turned off"
check "nothing written yet" test -z "$(writes)"
route DELETE repos/o/r/immutable-releases 204 ''
route GET repos/o/r/immutable-releases 404 '{"message":"Not Found"}'
tui_keys "$ENTER"; tui_wait "> b Back"
tui_keys y; check "applied" tui_wait "immutable releases turned off"
check "one write" test "$(writes)" = "DELETE repos/o/r/immutable-releases "
tui_wait "Changing o/r: done" || true
tui_keys "$ENTER"; check "read again" tui_wait "I ▐ ▌ Immutable releases"
tui_keys '\x03'; check "Ctrl-C quits" tui_wait "exit=130"
tui_stop
teardown

TEST="TUI: updates itself at the start"
installed; release 99.0.0
tui_start --repo o/r
check "installs and starts the new version, says so" tui_wait "Updated from version $("$REAL_SCRIPT" --version | cut -d ' ' -f 2) to 99.0.0"
check "beside the tabs too" tui_wait "✓ Updated to 99.0.0"
check "same arguments" tui_wait "Repositories: 1 of 1"
check "installed, old one kept" test "$(cksum <"$SCRIPT") $(cksum <"$SCRIPT.bak")" = "$(cksum <"$T/release") $(cksum <"$REAL_SCRIPT")"
check "looked once, not again after the restart" test "$(calls_matching 'releases/latest')" -eq 1
tui_keys q; tui_wait "exit=0"; tui_stop; rm "$T/keys"
tui_start
check "next start: newest version" tui_wait "✓ Newest version (99.0.0)"
check "colours" grep -aqF $'\e[32m✓ Newest version' "$T/screen"
tui_keys q; tui_wait "exit=0"; tui_stop; rm "$T/keys"
NO_COLOR=1 tui_start
check "NO_COLOR: says it" tui_wait "✓ Newest version (99.0.0)"
check "NO_COLOR: no colours" test "$(grep -acE $'\e\\[[0-9;]*(3|4|9)[0-7]m' "$T/screen")" -eq 0
tui_keys q; tui_wait "exit=0"; tui_stop
SCRIPT=$REAL_SCRIPT
teardown

TEST="TUI: says what is new"
installed; release 99.0.0
notes 99.0.0 "$CHANGES"
tui_start --repo o/r
check "after the restart" tui_wait "• Newest thing"
check "address too" tui_wait "/releases/tag/v99.0.0"
check "at most eight lines, then dots" tui_wait "   …"
check "menu still there" tui_wait "Browse"
tui_keys q; tui_wait "exit=0"; tui_stop
SCRIPT=$REAL_SCRIPT
teardown

TEST="TUI: does not update by itself"
installed; release 99.0.0
tui_start --dry-run
check "dry run: only says it" tui_wait "Version 99.0.0 is available"
tui_keys q; tui_wait "exit=0"; tui_stop; rm "$T/keys"
: >"$T/calls"
tui_start --no-update-check
tui_wait "Repositories: 0 of 1"
check "--no-update-check: does not look" test "$(calls_matching 'releases/latest')" -eq 0
tui_keys q; tui_wait "exit=0"; tui_stop; rm "$T/keys"
release 99.0.0 '.sha = "0123456789012345678901234567890123456789"'
tui_start
check "damaged download: goes on, says why" tui_wait "is damaged (wrong checksum)"
tui_keys q; tui_wait "exit=0"; tui_stop; rm "$T/keys"
route GET "$PROJECT/releases/latest" 000 ''
tui_start
check "no answer: goes on" tui_wait "Could not look for a new version"
check "no answer: did not wait for a retry" test ! -s "$T/sleeps"
tui_keys q; tui_wait "exit=0"; tui_stop
check "script untouched" same "$SCRIPT" "$REAL_SCRIPT"
SCRIPT=$REAL_SCRIPT
teardown
run_cli_calls() { setup; run --status; calls_matching 'releases/latest'; teardown; }
check "without a terminal: never looks" test "$(run_cli_calls)" -eq 0

TEST="update check without the menus"
installed; release 99.0.0
ask 'n\n'
check "newer: says so and how" grep -qF "Version 99.0.0 is available, this is $("$REAL_SCRIPT" --version | cut -d ' ' -f 2). To install it: harden-github --update" <<<"$OUT"
check "before the question" test "$(grep -n '99.0.0 is available' <<<"$OUT" | cut -d: -f1)" -lt "$(grep -nF '[y/N]' <<<"$OUT" | cut -d: -f1)"
check "installs nothing" same "$SCRIPT" "$REAL_SCRIPT"
rm -f "$T/typescript"
ask 'n\n' -o "$T/log"
check "with --output: on the screen" grep -qF "99.0.0 is available" <<<"$OUT"
check "with --output: not in the file" test "$(grep -c '99.0.0' "$T/log.txt")" -eq 0
rm -f "$T/typescript"; : >"$T/calls"
ask 'n\n' --no-update-check
check "--no-update-check: does not look" test "$(calls_matching 'releases/latest')" -eq 0
check "--no-update-check: runs" grep -qF '[y/N]' <<<"$OUT"
rm -f "$T/typescript"
release "$("$REAL_SCRIPT" --version | cut -d ' ' -f 2)"
ask 'n\n'
check "newest: says so" grep -qF "the newest version." <<<"$OUT"
rm -f "$T/typescript" "$T/sleeps"
route GET "$PROJECT/releases/latest" 000 ''
ask 'y\n'
check "no answer: says so" grep -qF "Could not look for a new version." <<<"$OUT"
check "no answer: runs anyway" test "$RC:$(grep -c '^--- o/r ---' <<<"$OUT")" = 0:1
check "no answer: no retry" test ! -s "$T/sleeps"
SCRIPT=$REAL_SCRIPT
teardown

TEST="TUI: update"
installed; release 99.0.0
tui_start --repo o/r --no-update-check
tui_wait "u Update"
tui_keys u; check "finds the release" tui_wait "Version 99.0.0 is available"
check "names the file" tui_wait "my bin/harden-github.bak"
check "asks first" same "$SCRIPT" "$REAL_SCRIPT"
tui_keys "$ENTER"; check "the new version starts, with the same arguments" tui_wait "harden-github 99.0.0"
check "arguments kept" tui_wait "Repositories: 1 of 1"
check "installed" same "$SCRIPT" "$T/release"
tui_keys u; check "now up to date" tui_wait "This is 99.0.0, the newest version."
tui_keys "$ENTER"; tui_wait "Browse"
tui_keys q; check "quits" tui_wait "exit=0"
tui_stop
check "temp dirs removed" test -z "$(find "$T" -maxdepth 1 -name 'harden-github.*')"
SCRIPT=$REAL_SCRIPT
teardown

TEST="TUI: update where only root may write"
protected; touch "$T/sudo_fails"
tui_start --repo o/r
check "does not ask for sudo by itself" tui_wait "Press u to install it: that needs sudo here"
check "sudo not used" test ! -e "$T/sudo_calls"
tui_keys u; check "announces sudo" tui_wait "sudo may ask for your password"
tui_keys "$ENTER"; check "refused: back in the menus with the reason" tui_wait "it was not changed"
check "the prompt had the normal screen" grep -aq "3 incorrect password attempts" "$T/screen"
rm "$T/sudo_fails"
tui_keys "$ENTER"; tui_wait "Browse"
tui_keys u; tui_wait "Update and restart"
tui_keys "$ENTER"; check "the new version starts" tui_wait "harden-github 99.0.0"
check "installed" same "$SCRIPT" "$T/release"
tui_wait "Browse"
tui_keys q; check "quits" tui_wait "exit=0"
tui_stop
unprotect

TEST="TUI: no login"
setup; touch "$T/logged_out"
tui_start
check "says so and offers the login" tui_wait "Log in now"
rm "$T/logged_out"
tui_keys "$DOWN" "$ENTER"; check "try again works" tui_wait "Repositories: 0 of 1"
tui_keys q; tui_wait "exit=0"
tui_stop
teardown

TEST="TUI: a run with failures says so"
setup
route GET repos/o/r/private-vulnerability-reporting 500 '{"message":"boom"}'
tui_start --repo o/r
tui_wait "Repositories: 1 of 1"
tui_keys d; check "in the title" tui_wait "Dry run (no changes) for 1 repository: finished with failures"
tui_keys q; tui_wait "exit=0"
tui_stop
teardown

TEST="TUI: filter, mouse"
setup
printf 'o/a\tpublic\no/r\tpublic\n' >"$T/repo_list"
tui_start
tui_wait "Repositories: 0 of 2"
tui_keys / r; check "filters while typing" tui_wait "filter: r_"
tui_keys "$ENTER" +; check "all: only the ones listed" tui_wait "Repositories: 1 of 2"
tui_keys '\e'; tui_wait "o/a" || true
tui_keys '\e[<0;6;5M'; check "a click on a repository ticks it" tui_wait "Repositories: 2 of 2"
tui_keys '\e[<0;6;5m' -; check "none" tui_wait "Repositories: 0 of 2"
tui_keys '\e[<0;20;2M'; check "a click on the tab opens it" tui_wait "Browse: choose a repository"
tui_keys 1; check "back to the first tab" tui_wait "▼ Options"
tui_keys "?"; check "instructions" tui_wait "Every highlighted letter is a key"
tui_keys q; tui_wait "▼ Options"
tui_keys q; check "quits" tui_wait "exit=0"
tui_stop
check "mouse given back" grep -aqF $'\e[?1000l' "$T/screen"
teardown

# bash reports a timeout for a key that comes just as the time is up. `read` is replaced, because that moment
# cannot be hit on purpose: it takes the next of $FEED and then says that the time was up.
TEST="TUI: a key at the last moment counts"
late_key() (
    eval "$(sed -n '/^tui_key() {$/,/^}$/p' "$SCRIPT")"
    # shellcheck disable=SC2034,SC2317,SC2329  # called by tui_key, whose variable c is
    read() { [[ $1 == -rsN1 ]] || return 1; c=${FEED:0:1} FEED=${FEED:1}; return 142; }
    FEED=$1 KEY=""
    tui_key 0.1 || KEY=none-came
    [[ $KEY == "$2" ]]
)
check "a letter" late_key x x
check "Enter" late_key $'\n' enter
check "an arrow" late_key $'\e[A' up
check "Esc" late_key $'\e' esc
check "no key is still no key" late_key "" none-came

TEST="TUI: stops a job, not the TUI"
setup
echo "GET repos/o/r/private-vulnerability-reporting" >"$T/hang"
printf 'o/a\no/r\n' >"$T/repo_list"
tui_start --repo o/a --repo o/r
tui_wait "Repositories: 2 of 2"
tui_keys d; tui_wait "secret_scanning_non_provider_patterns already"
check "title shows position and estimate" grep -aqE 'Dry run \(no changes\) for 2 repositories: 2/2, [0-9]+s left, finish [0-9]+:[0-9]+ [AP]M' "$T/screen"
tui_keys u; check "busy: says so" tui_wait "Busy, try again when the job is done"
tui_keys x; check "job stopped with its summary" tui_wait "INTERRUPTED while processing: o/r"
check "TUI still there" tui_wait ": stopped"
tui_keys q; check "exit 0" tui_wait "exit=0"
tui_stop
check "temp dir removed" test -z "$(find "$T" -maxdepth 1 -name 'harden-github.*')"
teardown

echo "passed: $PASS  failed: $FAIL"
((FAIL == 0))
