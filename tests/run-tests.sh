#!/usr/bin/env bash
# run-tests.sh — offline tests for harden-github using tests/fake-gh (no network, no token).
# Usage: tests/run-tests.sh            exit 0 when every test passes
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/harden-github"
PASS=0 FAIL=0
T="" OUT="" RC=0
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

run() {
    OUT=$(PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" "$SCRIPT" "$@" 2>&1)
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
route GET 'repos/o/r/contents/.github/workflows?ref=main' 200 '[{"name":"ci.yml"}]'
seq_route PUT repos/o/r/contents/.github/dependabot.yml 000 ''
seq_route PUT repos/o/r/contents/.github/dependabot.yml 422 '{"message":"Invalid request. \"sha\" wasn'"'"'t supplied."}'
run --dependabot
check "exit 0" test "$RC" -eq 0
check "reported present" grep -q "dependabot.yml already present" <<<"$OUT"
check "two PUT attempts only" test "$(calls_matching '^PUT repos/o/r/contents')" -eq 2
teardown

TEST="dependabot.yml skipped when there are no workflows"
setup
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
    PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" TMPDIR="$T" setsid env --default-signal=INT "$SCRIPT" >"$T/out" 2>&1 &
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
check "rules printed" grep -q 'rules to keep: .*"context":"ci"' <<<"$OUT"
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
route GET 'repos/o/r/contents/.github/workflows?ref=main' 200 '[{"name":"ci.yml"}]'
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
    sed 's/^readonly API_TIMEOUT=60 /readonly API_TIMEOUT=1 /' "$SCRIPT" >"$T/harden-fast"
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

echo "passed: $PASS  failed: $FAIL"
((FAIL == 0))
