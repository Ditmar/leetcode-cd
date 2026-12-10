#!/usr/bin/env bash
set -euo pipefail

readonly CONFIG_FILE="${1:-}"
readonly TOTAL_TIMEOUT_SECONDS=105
readonly CLEANUP_RESERVE_SECONDS=12
readonly REQUEST_DEADLINE_SECONDS=$((TOTAL_TIMEOUT_SECONDS - CLEANUP_RESERVE_SECONDS))
readonly REQUEST_CONNECT_TIMEOUT_SECONDS=5
readonly REQUEST_MAX_TIMEOUT_SECONDS=10
readonly CLEANUP_REQUEST_MAX_TIMEOUT_SECONDS=3
readonly CLEANUP_ATTEMPTS=3
readonly CLEANUP_RETRY_DELAY_SECONDS=1
readonly READINESS_ATTEMPTS=3
readonly READINESS_RETRY_DELAY_SECONDS=2
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/smoke-timeout.sh"

error() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

blocked() {
  printf 'BLOCKED: %s\n' "$*" >&2
  exit 2
}

pass() {
  printf 'PASS: %s\n' "$1"
}

if [[ -z "$CONFIG_FILE" || ! -f "$CONFIG_FILE" ]]; then
  error "Usage: $0 <deployment-config.json>"
fi

for dependency in jq curl od tr; do
  command -v "$dependency" >/dev/null 2>&1 || error "Required tool not found: $dependency"
done

if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$CONFIG_FILE" >/dev/null 2>&1; then
  error "Configuration must contain exactly one JSON object: $CONFIG_FILE"
fi

APP="$(jq -r '.app // empty' "$CONFIG_FILE")"
ENVIRONMENT="$(jq -r '.environment // empty' "$CONFIG_FILE")"
BASE_URL="$(jq -r '.baseUrl // empty' "$CONFIG_FILE")"
IMAGE="$(jq -r '.image // empty' "$CONFIG_FILE")"

[[ "$APP" == "api-leetcode" || "$APP" == "leetcode-spa" ]] || error "Unsupported application: $APP"
[[ "$ENVIRONMENT" == "dev" || "$ENVIRONMENT" == "ppd" || "$ENVIRONMENT" == "prod" ]] || error "Unsupported environment: $ENVIRONMENT"
[[ -n "$IMAGE" ]] || error "Configuration has no image"
[[ "$BASE_URL" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(:[0-9]{1,5})?$ ]] ||
  error "Configuration has an invalid baseUrl"
if [[ "$BASE_URL" =~ :([0-9]+)$ ]]; then
  port="${BASH_REMATCH[1]}"
  ((10#$port >= 1 && 10#$port <= 65535)) || error "Configuration has an invalid baseUrl port"
fi

printf 'Smoke tests: app=%s environment=%s image=%s\n' "$APP" "$ENVIRONMENT" "$IMAGE"

response_file="$(mktemp)"
request_payload_file="$(mktemp)"
SMOKE_CURL_CONFIG_FILE=""
SMOKE_TEST_CLEANUP_PENDING=false
SMOKE_TEST_EMAIL=""
SECONDS=0
HTTP_STATUS=""

write_curl_header_config() {
  local header_name="$1"
  local token="$2"

  [[ "$token" =~ ^[A-Za-z0-9._~-]{32,}$ ]] || return 1
  SMOKE_CURL_CONFIG_FILE="$(mktemp)"
  chmod 600 "$SMOKE_CURL_CONFIG_FILE"
  printf 'header = "%s: %s"\n' "$header_name" "$token" > "$SMOKE_CURL_CONFIG_FILE"
}

request() {
  local path="$1"
  local method="${2:-GET}"
  local payload_file="${3:-}"
  local deadline="${4:-$REQUEST_DEADLINE_SECONDS}"
  local max_timeout="${5:-$REQUEST_MAX_TIMEOUT_SECONDS}"
  local max_time
  local connect_time
  local -a curl_options=()

  max_time="$(smoke_request_max_time "$SECONDS" "$deadline" "$max_timeout")" || return 1
  connect_time="$REQUEST_CONNECT_TIMEOUT_SECONDS"
  ((connect_time <= max_time)) || connect_time="$max_time"

  if [[ -n "$SMOKE_CURL_CONFIG_FILE" ]]; then
    curl_options+=(--config "$SMOKE_CURL_CONFIG_FILE")
  fi
  if [[ "$method" != "GET" ]]; then
    curl_options+=(--request "$method" --header 'Content-Type: application/json' --data-binary "@$payload_file")
  fi

  if ! HTTP_STATUS=$(curl "${curl_options[@]}" --silent --show-error \
    --connect-timeout "$connect_time" \
    --max-time "$max_time" \
    --output "$response_file" \
    --write-out '%{http_code}' \
    "$BASE_URL$path" 2>/dev/null); then
    return 1
  fi
  [[ "$HTTP_STATUS" =~ ^[0-9]{3}$ ]]
}

api_request() {
  local method="$1"
  local path="$2"
  local payload="$3"
  local deadline="${4:-$REQUEST_DEADLINE_SECONDS}"
  local max_timeout="${5:-$REQUEST_MAX_TIMEOUT_SECONDS}"

  printf '%s' "$payload" > "$request_payload_file"
  request "$path" "$method" "$request_payload_file" "$deadline" "$max_timeout"
}

cleanup_smoke_user() {
  local attempt
  local payload

  [[ "$SMOKE_TEST_CLEANUP_PENDING" == "true" ]] || return 0
  payload="$(jq -cn --arg email "$SMOKE_TEST_EMAIL" '{email: $email}')"

  for ((attempt = 1; attempt <= CLEANUP_ATTEMPTS; attempt++)); do
    if api_request "DELETE" "/api/auth/smoke-test-user" "$payload" \
      "$TOTAL_TIMEOUT_SECONDS" "$CLEANUP_REQUEST_MAX_TIMEOUT_SECONDS" &&
      [[ "$HTTP_STATUS" == "200" ]] &&
      jq -e '.deleted == true' "$response_file" >/dev/null 2>&1; then
      SMOKE_TEST_CLEANUP_PENDING=false
      pass "temporary API smoke-test user cleanup"
      return 0
    fi

    if ((attempt < CLEANUP_ATTEMPTS && SECONDS < TOTAL_TIMEOUT_SECONDS)); then
      sleep "$CLEANUP_RETRY_DELAY_SECONDS"
    fi
  done

  printf 'FAIL: temporary API smoke-test user cleanup could not be confirmed\n' >&2
  return 1
}

finish_smoke_test() {
  local status=$?
  trap - EXIT
  if ! cleanup_smoke_user; then
    status=1
  fi
  rm -f "$response_file" "$request_payload_file"
  if [[ -n "$SMOKE_CURL_CONFIG_FILE" ]]; then
    rm -f "$SMOKE_CURL_CONFIG_FILE"
  fi
  exit "$status"
}

trap finish_smoke_test EXIT

require_http_200() {
  local path="$1"
  local label="$2"

  request "$path" || error "$label: request failed or exceeded its time limit"
  [[ "$HTTP_STATUS" == "200" ]] || error "$label: expected HTTP 200, received HTTP ${HTTP_STATUS:-unknown}"
}

is_valid_semver() {
  local version="$1"
  local prerelease=""
  local identifier
  local -a identifiers

  [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-([0-9A-Za-z-]+)(\.[0-9A-Za-z-]+)*)?(\+([0-9A-Za-z-]+)(\.[0-9A-Za-z-]+)*)?$ ]] ||
    return 1

  if [[ "$version" == *-* ]]; then
    prerelease="${version#*-}"
    prerelease="${prerelease%%+*}"
    IFS='.' read -r -a identifiers <<< "$prerelease"
    for identifier in "${identifiers[@]}"; do
      if [[ "$identifier" =~ ^[0-9]+$ && "$identifier" =~ ^0[0-9]+$ ]]; then
        return 1
      fi
    done
  fi
}

check_api() {
  local attempt
  local ready=false
  local random_id
  local random_password
  local payload
  local user_id

  for ((attempt = 1; attempt <= READINESS_ATTEMPTS; attempt++)); do
    if request "/health/ready" &&
      [[ "$HTTP_STATUS" == "200" ]] &&
      jq -e '.status == "ready" and .database == "connected"' "$response_file" >/dev/null 2>&1; then
      ready=true
      break
    fi

    if ((attempt < READINESS_ATTEMPTS)); then
      ((SECONDS < REQUEST_DEADLINE_SECONDS)) || error "GET /health/ready: reserved cleanup time reached"
      sleep "$READINESS_RETRY_DELAY_SECONDS"
    fi
  done
  [[ "$ready" == "true" ]] || error "GET /health/ready: readiness was not confirmed after $READINESS_ATTEMPTS attempts"
  pass "GET /health/ready"

  require_http_200 "/api/courses" "GET /api/courses"
  if ! jq -e '
    .success == true
    and (.data | type == "array")
    and (.pagination | type == "object")
    and (.pagination.page | type == "number" and . >= 1 and floor == .)
    and (.pagination.limit | type == "number" and . >= 1 and floor == .)
    and (.pagination.total | type == "number" and . >= 0 and floor == .)
    and (.pagination.totalPages | type == "number" and . >= 0 and floor == .)
  ' "$response_file" >/dev/null 2>&1; then
    error "GET /api/courses: response does not match the courses contract"
  fi
  pass "GET /api/courses"

  require_http_200 "/api/problems" "GET /api/problems"
  if ! jq -e '
    (.data | type == "array")
    and (.meta | type == "object")
    and (.meta.page | type == "number" and . >= 1 and floor == .)
    and (.meta.pageSize | type == "number" and . >= 1 and floor == .)
    and (.meta.total | type == "number" and . >= 0 and floor == .)
    and (.meta.totalPages | type == "number" and . >= 0 and floor == .)
  ' "$response_file" >/dev/null 2>&1; then
    error "GET /api/problems: response does not match the problems contract"
  fi
  pass "GET /api/problems"

  if [[ "$ENVIRONMENT" != "ppd" ]]; then
    pass "API signup/login account creation is PPD-only; $ENVIRONMENT smoke remains read-only"
    return 0
  fi

  [[ -n "${SMOKE_TEST_AUTOMATION_TOKEN:-}" ]] ||
    blocked "API smoke account automation token is not configured; no account was created"
  write_curl_header_config "X-Smoke-Test-Token" "$SMOKE_TEST_AUTOMATION_TOKEN" ||
    blocked "API smoke account automation token is invalid; no account was created"

  request "/api/auth/smoke-test-user/ready" || blocked "API smoke account cleanup support could not be checked"
  [[ "$HTTP_STATUS" == "204" ]] ||
    blocked "API does not confirm the protected smoke-account cleanup mechanism; no account was created"

  random_id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  random_password="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$random_id" =~ ^[a-f0-9]{32}$ && "$random_password" =~ ^[a-f0-9]{64}$ ]] ||
    error "Could not generate a unique temporary smoke-test identity"
  SMOKE_TEST_EMAIL="cd014-smoke-${random_id}@smoke.invalid"
  payload="$(printf '{"name":"CD014 smoke test","email":"%s","password":"%s"}' \
    "$SMOKE_TEST_EMAIL" "$random_password")"

  SMOKE_TEST_CLEANUP_PENDING=true
  if ! api_request "POST" "/api/auth/signup" "$payload"; then
    error "POST /api/auth/signup: request failed or exceeded its time limit"
  fi
  if [[ "$HTTP_STATUS" =~ ^4[0-9]{2}$ ]]; then
    SMOKE_TEST_CLEANUP_PENDING=false
  fi
  [[ "$HTTP_STATUS" == "201" ]] ||
    error "POST /api/auth/signup: expected HTTP 201, received HTTP ${HTTP_STATUS:-unknown}"
  if ! jq -e --arg email "$SMOKE_TEST_EMAIL" '
    (.user | type == "object")
    and (.user.id | type == "string" and length > 0)
    and (.user.name == "CD014 smoke test")
    and (.user.email == $email)
    and (.user.createdAt | type == "string" and length > 0)
  ' "$response_file" >/dev/null 2>&1; then
    error "POST /api/auth/signup: response does not match the signup contract"
  fi
  user_id="$(jq -r '.user.id' "$response_file")"
  pass "POST /api/auth/signup"

  payload="$(printf '{"email":"%s","password":"%s"}' \
    "$SMOKE_TEST_EMAIL" "$random_password")"
  if ! api_request "POST" "/api/auth/login" "$payload"; then
    error "POST /api/auth/login: request failed or exceeded its time limit"
  fi
  [[ "$HTTP_STATUS" == "200" ]] ||
    error "POST /api/auth/login: expected HTTP 200, received HTTP ${HTTP_STATUS:-unknown}"
  if ! jq -e --arg email "$SMOKE_TEST_EMAIL" --arg id "$user_id" '
    (.accessToken | type == "string" and length > 0)
    and (.refreshToken | type == "string" and length > 0)
    and (.user | type == "object")
    and (.user.id == $id)
    and (.user.email == $email)
    and (.user.name == "CD014 smoke test")
    and (.user.createdAt | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.+-]+Z$"))
  ' "$response_file" >/dev/null 2>&1; then
    error "POST /api/auth/login: response does not match the login contract"
  fi
  pass "POST /api/auth/login"
  pass "API temporary-account smoke test"
}

check_spa() {
  local package_version
  local expected_version="${EXPECTED_SPA_VERSION:-}"

  require_http_200 "/" "GET /"
  grep -Fq 'Build skill one problem at a time.' "$response_file" ||
    error "GET /: expected homepage heading was not found"
  pass "GET /"

  require_http_200 "/problems" "GET /problems"
  grep -Fq 'Problems | LeetCode SPA' "$response_file" ||
    error "GET /problems: expected page title was not found"
  pass "GET /problems"

  if [[ "$ENVIRONMENT" != "ppd" ]]; then
    pass "SPA version check is PPD-only; $ENVIRONMENT smoke remains read-only"
    return 0
  fi

  [[ -n "${SMOKE_DIAGNOSTICS_TOKEN:-}" ]] ||
    blocked "SPA diagnostics automation token is not configured"
  write_curl_header_config "X-Smoke-Diagnostics-Token" "$SMOKE_DIAGNOSTICS_TOKEN" ||
    blocked "SPA diagnostics automation token is invalid"
  request "/sysinfo" || error "GET /sysinfo: request failed or exceeded its time limit"
  if [[ "$HTTP_STATUS" == "404" ]]; then
    blocked "SPA version is hidden in production (/sysinfo returned HTTP 404)"
  fi
  [[ "$HTTP_STATUS" == "200" ]] ||
    error "GET /sysinfo: expected HTTP 200, received HTTP ${HTTP_STATUS:-unknown}"
  package_version="$(sed -nE 's/.*"packageVersion"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "$response_file" | head -n 1)"
  is_valid_semver "$package_version" ||
    error "GET /sysinfo: packageVersion is missing or invalid"
  [[ -n "$expected_version" ]] ||
    blocked "SPA image does not provide trusted package-version metadata"
  is_valid_semver "$expected_version" ||
    blocked "SPA image package-version metadata is invalid"
  [[ "$package_version" == "$expected_version" ]] ||
    error "GET /sysinfo: packageVersion $package_version does not match image version $expected_version"
  pass "GET /sysinfo packageVersion matches deployed image metadata"
}

case "$APP" in
  api-leetcode) check_api ;;
  leetcode-spa) check_spa ;;
esac
