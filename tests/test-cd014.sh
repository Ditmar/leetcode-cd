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

expect_failure() {
  local description="$1"
  local expected="$2"
  shift
  shift
  local output

  if output=$("$@" 2>&1); then
    fail "$description unexpectedly succeeded"
  fi
  [[ "$output" == *"$expected"* ]] || fail "$description did not report '$expected': $output"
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
while (($#)); do
  case "$1" in
    --output|-o)
      output="$2"
      shift 2
      ;;
    --write-out|-w)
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

case "$path" in
  health/ready)
    body='{"status":"ready","database":"connected"}'
    if [[ "$scenario" == "readiness_fail" ]]; then
      status=503
      body='{"status":"unavailable","database":"disconnected"}'
    fi
    if [[ "$scenario" == "timeout" ]]; then
      exit 28
    fi
    if [[ "$scenario" == "connection_error" ]]; then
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
  *)
    case "$path" in
      *)
        body=''
        ;;
    esac
    if [[ "$path" == "problems" ]]; then
      body='<html><head><title>Problems | LeetCode SPA</title></head><body></body></html>'
    elif [[ "$path" == "" ]]; then
      body='<html><body><h1>Build skill one problem at a time.</h1></body></html>'
    elif [[ "$path" == "sysinfo" ]]; then
      body='<pre>{"packageVersion":"0.12.0"}</pre>'
      if [[ "$scenario" == "sysinfo_missing_version" ]]; then
        body='<pre>{"otherVersion":"0.12.0"}</pre>'
      elif [[ "$scenario" == "sysinfo_unavailable" ]]; then
        status=404
        body='Not found'
      fi
    else
      status=404
    fi
    ;;
esac

printf '%s' "$body" > "$output"
printf '%s' "$status"
EOF
chmod +x "$WORK/bin/curl"

run_smoke() {
  local config="$1"
  local scenario="$2"
  shift 2

  PATH="$WORK/bin:$PATH" SMOKE_SCENARIO="$scenario" \
    bash "$ROOT/scripts/smoke-tests.sh" "$ROOT/$config" "$@"
}

expect_failure "healthy API stops safely at blocked account test" \
  "BLOCKED: signup/login smoke requires a supported test-user cleanup mechanism" run_smoke \
  apps/api-leetcode/ppd.json api_ok
output="$LAST_FAILURE_OUTPUT"
[[ "$output" == *"PASS: GET /health/ready"* && "$output" == *"PASS: GET /api/courses"* && "$output" == *"PASS: GET /api/problems"* ]] ||
  fail "healthy API read-only checks were not verified"
pass "API read-only contracts pass and user creation remains blocked"

expect_failure "unavailable API readiness fails" \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json readiness_fail
expect_failure "API courses HTTP 500 fails" \
  "GET /api/courses: expected HTTP 200, received HTTP 500" \
  run_smoke apps/api-leetcode/ppd.json courses_500
expect_failure "API problems with invalid JSON structure fails" \
  "GET /api/problems: response does not match the problems contract" \
  run_smoke apps/api-leetcode/ppd.json problems_invalid
expect_failure "API request timeout fails" \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json timeout
expect_failure "API connection failure fails" \
  "GET /health/ready: readiness was not confirmed after 3 attempts" \
  run_smoke apps/api-leetcode/ppd.json connection_error

expect_failure "valid SPA pages stop because expected version is not established" \
  "BLOCKED: SPA version cannot be verified against the deployed image from current configuration" run_smoke \
  apps/leetcode-spa/ppd.json spa_ok
output="$LAST_FAILURE_OUTPUT"
[[ "$output" == *"PASS: GET /"* && "$output" == *"PASS: GET /problems"* && "$output" == *"packageVersion"* ]] ||
  fail "SPA page checks or packageVersion inspection did not run"
pass "SPA page content passes while unverified version cannot authorize success"

expect_failure "SPA sysinfo without packageVersion fails" \
  "GET /sysinfo: packageVersion is missing or invalid" run_smoke \
  apps/leetcode-spa/ppd.json sysinfo_missing_version
expect_failure "production sysinfo 404 fails" \
  "GET /sysinfo: expected HTTP 200, received HTTP 404" \
  run_smoke apps/leetcode-spa/prod.json sysinfo_unavailable

printf 'CD-014 local smoke-script tests passed; account cleanup and production version verification remain blocked.\n'
