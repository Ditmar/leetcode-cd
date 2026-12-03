#!/usr/bin/env bash
set -euo pipefail

readonly CONFIG_FILE="${1:-}"
readonly TOTAL_TIMEOUT_SECONDS=105
readonly REQUEST_CONNECT_TIMEOUT_SECONDS=5
readonly REQUEST_MAX_TIMEOUT_SECONDS=10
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

for dependency in jq curl; do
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
[[ "$ENVIRONMENT" == "ppd" || "$ENVIRONMENT" == "prod" ]] || error "Unsupported environment: $ENVIRONMENT"
[[ -n "$IMAGE" ]] || error "Configuration has no image"
[[ "$BASE_URL" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(:[0-9]{1,5})?$ ]] ||
  error "Configuration has an invalid baseUrl"
if [[ "$BASE_URL" =~ :([0-9]+)$ ]]; then
  port="${BASH_REMATCH[1]}"
  ((10#$port >= 1 && 10#$port <= 65535)) || error "Configuration has an invalid baseUrl port"
fi

printf 'Smoke tests: app=%s environment=%s image=%s\n' "$APP" "$ENVIRONMENT" "$IMAGE"

response_file="$(mktemp)"
trap 'rm -f "$response_file"' EXIT
SECONDS=0
HTTP_STATUS=""

request() {
  local path="$1"
  local max_time
  local connect_time

  max_time="$(smoke_request_max_time "$SECONDS" "$TOTAL_TIMEOUT_SECONDS" "$REQUEST_MAX_TIMEOUT_SECONDS")" || return 1
  connect_time="$REQUEST_CONNECT_TIMEOUT_SECONDS"
  ((connect_time <= max_time)) || connect_time="$max_time"

  if ! HTTP_STATUS=$(curl --silent --show-error \
    --connect-timeout "$connect_time" \
    --max-time "$max_time" \
    --output "$response_file" \
    --write-out '%{http_code}' \
    "$BASE_URL$path" 2>/dev/null); then
    return 1
  fi
  [[ "$HTTP_STATUS" =~ ^[0-9]{3}$ ]]
}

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

  for ((attempt = 1; attempt <= READINESS_ATTEMPTS; attempt++)); do
    if request "/health/ready" &&
      [[ "$HTTP_STATUS" == "200" ]] &&
      jq -e '.status == "ready" and .database == "connected"' "$response_file" >/dev/null 2>&1; then
      ready=true
      break
    fi

    if ((attempt < READINESS_ATTEMPTS)); then
      ((SECONDS < TOTAL_TIMEOUT_SECONDS)) || error "GET /health/ready: global time limit exceeded"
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

  blocked "signup/login smoke requires a supported test-user cleanup mechanism; no account was created"
}

check_spa() {
  local package_version

  require_http_200 "/" "GET /"
  grep -Fq 'Build skill one problem at a time.' "$response_file" ||
    error "GET /: expected homepage heading was not found"
  pass "GET /"

  require_http_200 "/problems" "GET /problems"
  grep -Fq 'Problems | LeetCode SPA' "$response_file" ||
    error "GET /problems: expected page title was not found"
  pass "GET /problems"

  request "/sysinfo" || error "GET /sysinfo: request failed or exceeded its time limit"
  if [[ "$HTTP_STATUS" == "404" ]]; then
    blocked "SPA version is hidden in production (/sysinfo returned HTTP 404)"
  fi
  [[ "$HTTP_STATUS" == "200" ]] ||
    error "GET /sysinfo: expected HTTP 200, received HTTP ${HTTP_STATUS:-unknown}"
  package_version="$(sed -nE 's/.*"packageVersion"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "$response_file" | head -n 1)"
  is_valid_semver "$package_version" ||
    error "GET /sysinfo: packageVersion is missing or invalid"
  printf 'INFO: /sysinfo contains packageVersion, but no trusted expected version is available.\n'
  blocked "SPA version cannot be verified against the deployed image from current configuration"
}

case "$APP" in
  api-leetcode) check_api ;;
  leetcode-spa) check_spa ;;
esac
