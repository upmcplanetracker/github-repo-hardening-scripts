#!/usr/bin/env bash
# run-tests.sh — offline tests for harden-github using tests/fake-gh (no network, no token).
# Usage: tests/run-tests.sh            exit 0 when every test passes
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/harden-github"
PASS=0 FAIL=0
T="" OUT="" RC=0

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
        '{"enforce_admins":{"enabled":true},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'
    route GET repos/o/r/private-vulnerability-reporting 200 '{"enabled":true}'
    route GET repos/o/r/vulnerability-alerts 204 ''
    route GET repos/o/r/automated-security-fixes 200 '{"enabled":true,"paused":false}'
    route GET 'repos/o/r/contents/.github/dependabot.yml?ref=main' 200 '{"name":"dependabot.yml"}'
    route GET repos/o/r/code-scanning/default-setup 200 '{"state":"configured","query_suite":"default"}'
    route GET repos/o/r/actions/permissions/workflow 200 \
        '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
    route GET repos/o/r/actions/permissions/fork-pr-contributor-approval 200 \
        '{"approval_policy":"all_external_contributors"}'
}

teardown() { rm -rf "$T"; }

# repo_json [JQ_UPDATE] — repository metadata for o/r, optionally modified by a jq expression.
repo_json() {
    jq -c "${1:-.}" <<'EOF'
{"archived":false,"fork":false,"private":false,"default_branch":"main","permissions":{"admin":true},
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
route PUT repos/o/r/branches/main/protection 200 \
    '{"enforce_admins":{"enabled":true},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'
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
route PUT repos/o/r/branches/main/protection 200 \
    '{"enforce_admins":{"enabled":true},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'
run
b=$(body_of PUT repos/o/r/branches/main/protection)
check "exit 0" test "$RC" -eq 0
check "null optional sections" jq -e '.required_status_checks == null and .required_pull_request_reviews == null and .restrictions == null and .enforce_admins == true' <<<"$b"
teardown

TEST="protection PUT accepted but not in effect is a failure"
setup
route GET repos/o/r/branches/main/protection 404 '{"message":"Branch not protected"}'
route PUT repos/o/r/branches/main/protection 200 '{"enforce_admins":{"enabled":false}}'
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
route PUT repos/o/r/vulnerability-alerts 204 ''
route GET repos/o/r/automated-security-fixes 200 '{"enabled":false,"paused":false}'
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
route PUT repos/o/r/actions/permissions/workflow 204 ''
route GET repos/o/r/actions/permissions/fork-pr-contributor-approval 200 '{"approval_policy":"first_time_contributors"}'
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
check "backed off" test "$(wc -l <"$T/sleeps")" -eq 2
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
teardown

TEST="archived and forks skipped"
setup
printf 'o/r\no/f\n' >"$T/repo_list"
route GET repos/o/r 200 "$(repo_json '.archived=true')"
route GET repos/o/f 200 "$(repo_json '.fork=true')"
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
    '{"enforce_admins":{"enabled":true},"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false}}'
run
check "exit 0" test "$RC" -eq 0
teardown

TEST="SIGTERM prints summary and exits 130"
setup
echo "GET repos/o/r/private-vulnerability-reporting" >"$T/hang"
PATH="$T/bin:$PATH" FAKE_GH_DIR="$T" setsid "$SCRIPT" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 50); do grep -q private-vulnerability "$T/calls" && break; command -p sleep 0.1; done
kill -TERM -- "-$pid"
wait "$pid"; RC=$?
OUT=$(cat "$T/out")
check "exit 130" test "$RC" -eq 130
check "summary says interrupted" grep -q "INTERRUPTED while processing: o/r" <<<"$OUT"
teardown

echo "passed: $PASS  failed: $FAIL"
((FAIL == 0))
