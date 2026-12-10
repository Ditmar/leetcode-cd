#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
readonly ROOT WORK
trap 'rm -rf "$WORK"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
}

expect_exit() {
  local description="$1"
  local expected_status="$2"
  local expected_message="$3"
  shift 3
  local output
  local actual_status

  if output=$("$@" 2>&1); then
    actual_status=0
  else
    actual_status=$?
  fi
  [[ "$actual_status" == "$expected_status" ]] ||
    fail "$description exited $actual_status; expected $expected_status: $output"
  [[ "$output" == *"$expected_message"* ]] ||
    fail "$description did not report '$expected_message': $output"
  LAST_FAILURE_OUTPUT="$output"
  printf '%s\n' "$output"
  pass "$description"
}

command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v bash >/dev/null 2>&1 || fail "bash is required"

source "$ROOT/scripts/smoke-timeout.sh"
actual_timeout="$(smoke_request_max_time 0 105 10)" ||
  fail "initial request timeout could not be calculated"
[[ "$actual_timeout" == "10" ]] || fail "initial request timeout should be capped at 10 seconds"
actual_timeout="$(smoke_request_max_time 100 105 10)" ||
  fail "remaining global budget was not applied to request timeout"
[[ "$actual_timeout" == "5" ]] || fail "request timeout should shrink to the remaining 5 seconds"
if smoke_request_max_time 105 105 10 >/dev/null; then
  fail "request was allowed after the 105-second global budget expired"
fi
pass "global time budget caps requests and rejects an expired deadline without waiting"

mkdir -p "$WORK/bin"
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

url=""
output=""
method="GET"
payload_file=""
config_file=""
while (($#)); do
  case "$1" in
    --output|-o)
      output="$2"
      shift 2
      ;;
    --write-out|-w|--connect-timeout|--max-time|--request|-X|--data-binary|--config|-K|--header|-H)
      case "$1" in
        --request|-X) method="$2" ;;
        --data-binary) payload_file="${2#@}" ;;
        --config|-K) config_file="$2" ;;
      esac
      shift 2
      ;;
    --*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

path="${url#*://*/}"
scenario="${SMOKE_SCENARIO:-api_ok}"
status=200
body=""
email=""
if [[ -n "$payload_file" && -f "$payload_file" ]]; then
  email="$(jq -r '.email // empty' "$payload_file" 2>/dev/null || true)"
fi
if [[ -n "${SMOKE_CALLS_FILE:-}" ]]; then
  printf '%s %s %s\n' "$method" "$path" "$email" >> "$SMOKE_CALLS_FILE"
fi

case "$path" in
  health/ready)
    body='{"status":"ready","database":"connected"}'
    if [[ "$scenario" == "readiness_fail" ]]; then
      status=503
      body='{"status":"unavailable","database":"disconnected"}'
    elif [[ "$scenario" == "timeout" ]]; then
      exit 28
    elif [[ "$scenario" == "connection_error" ]]; then
      exit 7
    fi
    ;;
  api/courses)
    body='{"success":true,"data":[],"pagination":{"total":0,"page":1,"limit":10,"totalPages":0}}'
    if [[ "$scenario" == "courses_500" ]]; then
      status=500
      body='{"error":"unavailable"}'
    fi
    ;;
  api/problems)
    body='{"data":[],"meta":{"page":1,"pageSize":20,"total":0,"totalPages":0}}'
    if [[ "$scenario" == "problems_invalid" ]]; then
      body='{"data":{},"meta":null}'
    fi
    ;;
  api/auth/smoke-test-user/ready)
    if [[ "$scenario" == "auth_preflight_fail" || -z "$config_file" ]]; then
      status=404
      body='{"error":"Not found"}'
    else
      status=204
    fi
    ;;
  api/auth/signup)
    if [[ -z "$config_file" ]]; then
      status=404
      body='{"error":"Not found"}'
    elif [[ "$scenario" == "auth_signup_fail" ]]; then
      status=500
      body='{"error":"unavailable"}'
    elif [[ "$scenario" == "auth_signup_invalid" ]]; then
      status=201
      body='{"user":{"email":"incorrect"}}'
    elif [[ "$scenario" == "auth_signup_conflict" ]]; then
      status=409
      body='{"error":"User already exists"}'
    else
      status=201
      body=$(jq -cn --arg email "$email" \
        '{message:"User registered successfully",user:{id:"smoke-user-id",name:"CD014 smoke test",email:$email,createdAt:"2026-01-02T03:04:05.000Z"}}')
    fi
    ;;
  api/auth/login)
    if [[ -z "$config_file" ]]; then
      status=404
      body='{"error":"Not found"}'
    elif [[ "$scenario" == "auth_login_fail" ]]; then
      status=401
      body='{"error":"Invalid credentials"}'
    elif [[ "$scenario" == "auth_login_invalid" ]]; then
      status=200
      body='{"user":{}}'
    else
      status=200
      body=$(jq -cn --arg email "$email" \
        '{accessToken:"mock-access-token",refreshToken:"mock-refresh-token",user:{id:"smoke-user-id",name:"CD014 smoke test",email:$email,createdAt:"2026-01-02T03:04:05.000Z"}}')
    fi
    ;;
  api/auth/smoke-test-user)
    if [[ -z "$config_file" ]]; then
      status=404
      body='{"error":"Not found"}'
    elif [[ "$scenario" == "auth_cleanup_fail" ]]; then
      status=500
      body='{"error":"unavailable"}'
    elif [[ "$scenario" == "auth_cleanup_false" ]]; then
      status=200
      body='{"deleted":false}'
    else
      status=200
      body='{"deleted":true}'
    fi
    ;;
  *)
    case "$path" in
      problems)
        body='<html><head><title>Problems | LeetCode SPA</title></head><body></body></html>'
        ;;
      "")
        body='<html><body><h1>Build skill one problem at a time.</h1></body></html>'
        ;;
      sysinfo)
        body="<pre>{\"packageVersion\":\"${SMOKE_MOCK_PACKAGE_VERSION:-0.12.0}\"}</pre>"
        case "$scenario" in
          sysinfo_missing_version) body='<pre>{"otherVersion":"0.12.0"}</pre>' ;;
          sysinfo_unavailable) status=404; body='Not found' ;;
          sysinfo_invalid_version) body='<pre>{"packageVersion":"not-a-version"}</pre>' ;;
          sysinfo_empty_version) body='<pre>{"packageVersion":" "}</pre>' ;;
          sysinfo_500) status=500; body='Internal server error' ;;
          sysinfo_connection_error) exit 7 ;;
        esac
        ;;
      *)
        status=404
        ;;
    esac
    ;;
esac

printf '%s' "$body" > "$output"
printf '%s' "$status"
EOF
chmod +x "$WORK/bin/curl"

run_smoke() {
  local config="$1"
  local scenario="$2"
  local automation_token="${3-test-only-smoke-automation-token-0123456789}"
  local diagnostics_token="${4-test-only-diagnostics-token-0123456789abcdef}"
  local expected_version="${5-0.12.0}"
  : > "$WORK/calls.log"
  PATH="$WORK/bin:$PATH" \
    SMOKE_SCENARIO="$scenario" \
    SMOKE_CALLS_FILE="$WORK/calls.log" \
    SMOKE_TEST_AUTOMATION_TOKEN="$automation_token" \
    SMOKE_DIAGNOSTICS_TOKEN="$diagnostics_token" \
    EXPECTED_SPA_VERSION="$expected_version" \
    bash "$ROOT/scripts/smoke-tests.sh" "${config/#apps\//$ROOT/apps/}"
}

expect_exit "API signup, login and cleanup succeed" 0 \
  "PASS: temporary API smoke-test user cleanup" \
  run_smoke apps/api-leetcode/ppd.json api_ok
output="$LAST_FAILURE_OUTPUT"
[[ "$output" == *"PASS: POST /api/auth/signup"* &&
   "$output" == *"PASS: POST /api/auth/login"* &&
   "$output" == *"PASS: temporary API smoke-test user cleanup"* ]] ||
  fail "API account lifecycle did not complete successfully"
grep -q '^POST api/auth/signup cd014-smoke-[a-f0-9]\{32\}@smoke.invalid$' "$WORK/calls.log" ||
  fail "API signup did not use a unique reserved smoke-test email"
grep -q '^POST api/auth/login cd014-smoke-[a-f0-9]\{32\}@smoke.invalid$' "$WORK/calls.log" ||
  fail "API login did not use the generated smoke-test account"
grep -q '^DELETE api/auth/smoke-test-user cd014-smoke-[a-f0-9]\{32\}@smoke.invalid$' "$WORK/calls.log" ||
  fail "API smoke-test account was not deleted"
pass "API uses a reserved unique identity and confirms cleanup"

expect_exit "API production smoke does not create accounts" 0 \
  "PASS: API signup/login account creation is PPD-only; prod smoke remains read-only" \
  run_smoke apps/api-leetcode/prod.json api_ok ""
if grep -q '^POST api/auth/signup ' "$WORK/calls.log" ||
   grep -q '^DELETE api/auth/smoke-test-user ' "$WORK/calls.log"; then
  fail "API production smoke attempted user creation or cleanup"
fi
pass "API production smoke is read-only without the automation secret"

expect_exit "API missing automation token blocks before signup" 2 \
  "BLOCKED: API smoke account automation token is not configured" \
  run_smoke apps/api-leetcode/ppd.json api_ok ""
if grep -q '^POST api/auth/signup ' "$WORK/calls.log"; then
  fail "API account was created without the automation token"
fi
pass "API missing token cannot create a test account"

expect_exit "unavailable API readiness fails" 1 \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json readiness_fail
expect_exit "API courses HTTP 500 fails" 1 \
  "GET /api/courses: expected HTTP 200, received HTTP 500" \
  run_smoke apps/api-leetcode/ppd.json courses_500
expect_exit "API problems with invalid JSON structure fails" 1 \
  "GET /api/problems: response does not match the problems contract" \
  run_smoke apps/api-leetcode/ppd.json problems_invalid
expect_exit "API request timeout fails" 1 \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json timeout
expect_exit "API connection failure fails" 1 \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json connection_error

expect_exit "API without cleanup support blocks before signup" 2 \
  "BLOCKED: API does not confirm the protected smoke-account cleanup mechanism" \
  run_smoke apps/api-leetcode/ppd.json auth_preflight_fail
if grep -q '^POST api/auth/signup ' "$WORK/calls.log"; then
  fail "API signup ran without a confirmed cleanup mechanism"
fi
pass "API cleanup capability is verified before account creation"

expect_exit "API signup failure still triggers cleanup" 1 \
  "POST /api/auth/signup: expected HTTP 201, received HTTP 500" \
  run_smoke apps/api-leetcode/ppd.json auth_signup_fail
grep -q '^DELETE api/auth/smoke-test-user ' "$WORK/calls.log" ||
  fail "API cleanup was not attempted after signup failed"
pass "API cleanup is attempted after signup failure"

expect_exit "API login failure still deletes the temporary user" 1 \
  "POST /api/auth/login: expected HTTP 200, received HTTP 401" \
  run_smoke apps/api-leetcode/ppd.json auth_login_fail
grep -q '^DELETE api/auth/smoke-test-user cd014-smoke-' "$WORK/calls.log" ||
  fail "API cleanup was not attempted after login failure"
pass "API cleanup is guaranteed when login fails"

expect_exit "invalid signup response fails and still cleans up" 1 \
  "POST /api/auth/signup: response does not match the signup contract" \
  run_smoke apps/api-leetcode/ppd.json auth_signup_invalid
grep -q '^DELETE api/auth/smoke-test-user ' "$WORK/calls.log" ||
  fail "API cleanup was not attempted after invalid signup response"

expect_exit "API signup conflict does not delete a pre-existing account" 1 \
  "POST /api/auth/signup: expected HTTP 201, received HTTP 409" \
  run_smoke apps/api-leetcode/ppd.json auth_signup_conflict
if grep -q '^DELETE api/auth/smoke-test-user ' "$WORK/calls.log"; then
  fail "API cleanup attempted to delete an account after a signup conflict"
fi

expect_exit "invalid login response fails and still cleans up" 1 \
  "POST /api/auth/login: response does not match the login contract" \
  run_smoke apps/api-leetcode/ppd.json auth_login_invalid
grep -q '^DELETE api/auth/smoke-test-user ' "$WORK/calls.log" ||
  fail "API cleanup was not attempted after invalid login response"

expect_exit "API cleanup failure fails the smoke test" 1 \
  "FAIL: temporary API smoke-test user cleanup could not be confirmed" \
  run_smoke apps/api-leetcode/ppd.json auth_cleanup_fail
expect_exit "API cleanup returning false fails closed" 1 \
  "FAIL: temporary API smoke-test user cleanup could not be confirmed" \
  run_smoke apps/api-leetcode/ppd.json auth_cleanup_false

expect_exit "SPA pages and matching image version pass" 0 \
  "PASS: GET /sysinfo packageVersion matches deployed image metadata" \
  run_smoke apps/leetcode-spa/ppd.json spa_ok test-only-smoke-automation-token-0123456789 \
    test-only-diagnostics-token-0123456789abcdef 0.12.0
output="$LAST_FAILURE_OUTPUT"
[[ "$output" == *"PASS: GET /"* && "$output" == *"PASS: GET /problems"* ]] ||
  fail "SPA page checks did not run"
grep -q '^GET sysinfo ' "$WORK/calls.log" ||
  fail "SPA PPD smoke did not request /sysinfo"
pass "SPA page content and exact image version are verified"

expect_exit "SPA package-version mismatch fails" 1 \
  "does not match image version 0.13.0" \
  run_smoke apps/leetcode-spa/ppd.json spa_ok test-only-smoke-automation-token-0123456789 \
    test-only-diagnostics-token-0123456789abcdef 0.13.0
expect_exit "SPA missing image metadata blocks" 2 \
  "BLOCKED: SPA image does not provide trusted package-version metadata" \
  run_smoke apps/leetcode-spa/ppd.json spa_ok test-only-smoke-automation-token-0123456789 \
    test-only-diagnostics-token-0123456789abcdef ""
expect_exit "SPA invalid image metadata blocks" 2 \
  "BLOCKED: SPA image package-version metadata is invalid" \
  run_smoke apps/leetcode-spa/ppd.json spa_ok test-only-smoke-automation-token-0123456789 \
    test-only-diagnostics-token-0123456789abcdef invalid
expect_exit "SPA missing diagnostics token blocks before sysinfo" 2 \
  "BLOCKED: SPA diagnostics automation token is not configured" \
  run_smoke apps/leetcode-spa/ppd.json spa_ok test-only-smoke-automation-token-0123456789 "" 0.12.0
if grep -q '^GET sysinfo ' "$WORK/calls.log"; then
  fail "SPA /sysinfo was requested without a diagnostics token"
fi

expect_exit "SPA sysinfo without packageVersion fails" 1 \
  "GET /sysinfo: packageVersion is missing or invalid" run_smoke \
  apps/leetcode-spa/ppd.json sysinfo_missing_version
expect_exit "invalid SPA packageVersion format fails" 1 \
  "GET /sysinfo: packageVersion is missing or invalid" run_smoke \
  apps/leetcode-spa/ppd.json sysinfo_invalid_version
expect_exit "empty SPA packageVersion fails" 1 \
  "GET /sysinfo: packageVersion is missing or invalid" run_smoke \
  apps/leetcode-spa/ppd.json sysinfo_empty_version
expect_exit "SPA production passes read-only page checks without optional diagnostics" 0 \
  "PASS: SPA version check is PPD-only; prod smoke remains read-only" \
  run_smoke apps/leetcode-spa/prod.json sysinfo_unavailable "" "" ""
if grep -q '^GET sysinfo ' "$WORK/calls.log"; then
  fail "SPA production smoke requested /sysinfo"
fi
pass "SPA production skips /sysinfo, diagnostics tokens, and image-version comparison"
expect_exit "SPA sysinfo HTTP 500 fails" 1 \
  "GET /sysinfo: expected HTTP 200, received HTTP 500" \
  run_smoke apps/leetcode-spa/ppd.json sysinfo_500
expect_exit "SPA sysinfo connection failure fails" 1 \
  "GET /sysinfo: request failed or exceeded its time limit" \
  run_smoke apps/leetcode-spa/ppd.json sysinfo_connection_error

# CD-016 compatibility: DEV smoke checks must remain read-only.
jq '.environment = "dev"' "$ROOT/apps/api-leetcode/prod.json" > "$WORK/api-dev.json"
jq '.environment = "dev"' "$ROOT/apps/leetcode-spa/prod.json" > "$WORK/spa-dev.json"

expect_exit "API DEV smoke passes without automation secrets" 0 \
  "PASS: API signup/login account creation is PPD-only; dev smoke remains read-only" \
  run_smoke "$WORK/api-dev.json" api_ok "" "" ""

for endpoint in health/ready api/courses api/problems; do
  grep -q "^GET $endpoint " "$WORK/calls.log" ||
    fail "API DEV did not check $endpoint"
done

if grep -Eq '^(POST|DELETE) |^GET api/auth/' "$WORK/calls.log"; then
  fail "API DEV smoke attempted account operations"
fi
pass "API DEV smoke remains read-only"

expect_exit "SPA DEV smoke passes without diagnostics secrets" 0 \
  "PASS: SPA version check is PPD-only; dev smoke remains read-only" \
  run_smoke "$WORK/spa-dev.json" sysinfo_unavailable "" "" ""

grep -q '^GET  ' "$WORK/calls.log" ||
  fail "SPA DEV did not check the home page"
grep -q '^GET problems ' "$WORK/calls.log" ||
  fail "SPA DEV did not check the problems page"

if grep -q '^GET sysinfo ' "$WORK/calls.log"; then
  fail "SPA DEV smoke requested /sysinfo"
fi
pass "SPA DEV skips diagnostics and image-version comparison"

printf 'CD-014 local smoke-script tests passed.\n'
