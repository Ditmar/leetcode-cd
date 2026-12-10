#!/usr/bin/env bash
# test-validate-image.sh — Pruebas aisladas para scripts/validate-image.sh (CD-005).
# Usa mocks locales de curl y sleep (sin red real ni esperas de reintento).

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/validate-image.sh"
command -v jq >/dev/null || { echo "Se requiere jq" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
CALL_LOG="$WORK/calls.log"
SLEEP_LOG="$WORK/sleeps.log"

cat > "$WORK/bin/sleep" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_SLEEP_LOG"
exit 0
MOCK

cat > "$WORK/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail

all_args="$*"
printf 'curl %s\n' "$all_args" >> "$MOCK_CALL_LOG"

if [[ "${MOCK_CURL_EXIT:-0}" -ne 0 ]]; then
  exit "$MOCK_CURL_EXIT"
fi

body_file=""
headers_file=""
write_out=""
is_head=false
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o|--output) body_file="$2"; shift 2 ;;
    -D|--dump-header) headers_file="$2"; shift 2 ;;
    -w|--write-out) write_out="$2"; shift 2 ;;
    --config|-K|--connect-timeout|--max-time|-X|-H|--data-raw) shift 2 ;;
    --head|-I) is_head=true; shift ;;
    -s|-sS) shift ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done

case "$url" in
  https://auth.docker.io/token\?*)
    status="${MOCK_TOKEN_STATUS:-200}"
    [[ -n "$headers_file" ]] && printf 'HTTP/1.1 %s OK\r\n' "$status" > "$headers_file"
    if [[ -n "$body_file" ]]; then
      if [[ "$status" == "200" ]]; then
        printf '{"token":"fake-registry-token"}\n' > "$body_file"
      else
        : > "$body_file"
      fi
    fi
    if [[ "$write_out" == *'%{http_code}'* ]]; then
      printf '%s' "$status"
    fi
    exit 0
    ;;
  https://registry-1.docker.io/v2/*/manifests/*)
    [[ "$is_head" == "true" ]] || exit 96
    status="${MOCK_MANIFEST_STATUS:-200}"
    [[ -n "$body_file" ]] && : > "$body_file"
    if [[ -n "$headers_file" ]]; then
      printf 'HTTP/1.1 %s OK\r\n' "$status" > "$headers_file"
      if [[ "$status" == "200" ]]; then
        printf 'Docker-Content-Digest: sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\r\n' >> "$headers_file"
      fi
    fi
    if [[ "$write_out" == *'%{http_code}'* ]]; then
      printf '%s' "$status"
    fi
    exit 0
    ;;
  *)
    exit 97
    ;;
esac
MOCK
chmod +x "$WORK/bin/curl" "$WORK/bin/sleep"

PASS=0
FAIL=0

pass() {
  printf 'PASS: %s\n' "$1"
  PASS=$((PASS + 1))
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  FAIL=$((FAIL + 1))
}

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected to contain: $needle)"
  fi
}

run_validate() {
  : > "$CALL_LOG"
  : > "$SLEEP_LOG"
  if OUTPUT=$(
    PATH="$WORK/bin:$PATH" \
    MOCK_CALL_LOG="$CALL_LOG" \
    MOCK_SLEEP_LOG="$SLEEP_LOG" \
    TARGET_ENV="prod" \
    RAILWAY_ENVIRONMENT="production" \
    env "$@" bash "$SCRIPT" "$IMAGE_ARG" 2>&1
  ); then
    STATUS=0
  else
    STATUS=$?
  fi
}

# =============================================================================
# 1. Imagen existente (200 token + 200 manifest con digest) -> exit 0
# =============================================================================
IMAGE_ARG="ditmar/api-leetcode:1.2.3"
OUT_JSON="$WORK/validation-output.json"
run_validate MOCK_TOKEN_STATUS=200 MOCK_MANIFEST_STATUS=200 IMAGE_VALIDATION_OUTPUT="$OUT_JSON"
assert_eq "$STATUS" "0" "Valid image exits 0"
assert_eq "$(wc -l < "$CALL_LOG" | tr -d ' ')" "2" "Valid image makes 2 curl calls (token + manifest)"
digest_out=$(jq -r '.imageDigest // empty' "$OUT_JSON")
if [[ "$digest_out" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  pass "IMAGE_VALIDATION_OUTPUT records valid sha256 imageDigest"
else
  fail "IMAGE_VALIDATION_OUTPUT missing valid sha256 imageDigest (got: '${digest_out:-empty}')"
fi

# =============================================================================
# 2. Manifiesto 404 (tag inexistente) -> exit 1 y mensaje claro sin reintentos
# =============================================================================
IMAGE_ARG="ditmar/api-leetcode:9.9.9"
run_validate MOCK_TOKEN_STATUS=200 MOCK_MANIFEST_STATUS=404
assert_eq "$STATUS" "1" "Manifest 404 exits 1"
assert_contains "$OUTPUT" "El tag '9.9.9' no existe en ditmar/api-leetcode (HTTP 404)." \
  "Manifest 404 reports non-existent tag"
assert_eq "$(wc -l < "$CALL_LOG" | tr -d ' ')" "2" "Manifest 404 does not retry"

# =============================================================================
# 3. Manifiesto 401 (repositorio inexistente o sin acceso) -> exit 1 sin reintentos
# =============================================================================
IMAGE_ARG="ditmar/inexistente:1.0.0"
run_validate MOCK_TOKEN_STATUS=200 MOCK_MANIFEST_STATUS=401
assert_eq "$STATUS" "1" "Manifest 401 exits 1"
assert_contains "$OUTPUT" "El repositorio 'ditmar/inexistente' no existe o no hay acceso (HTTP 401)." \
  "Manifest 401 reports non-existent or inaccessible repository"
assert_eq "$(wc -l < "$CALL_LOG" | tr -d ' ')" "2" "Manifest 401 does not retry"

# =============================================================================
# 4. Manifiesto 500 -> exit 1 tras 3 reintentos (1 + 3 intentos al manifiesto)
# =============================================================================
IMAGE_ARG="ditmar/api-leetcode:1.2.3"
run_validate MOCK_TOKEN_STATUS=200 MOCK_MANIFEST_STATUS=500
assert_eq "$STATUS" "1" "Manifest 500 exits 1 after retries"
assert_contains "$OUTPUT" "HTTP 500" "Manifest 500 reports HTTP 500"
assert_contains "$OUTPUT" "tras 3 reintentos" "Manifest 500 reports 3 retries exhausted"
assert_eq "$(grep -c 'registry-1.docker.io/v2/ditmar/api-leetcode/manifests/1.2.3' "$CALL_LOG")" "4" \
  "Manifest 500 performs 4 total attempts (1 initial + 3 retries)"
sleeps_500=$(tr -d '\r' < "$SLEEP_LOG" | tr '\n' ',')
assert_eq "$sleeps_500" "1,2,4," "Manifest 500 uses 1s, 2s, 4s exponential backoff"

# =============================================================================
# 5. Token 429 (rate limit) -> exit 1 tras 3 reintentos sin consultar manifiesto
# =============================================================================
IMAGE_ARG="ditmar/api-leetcode:1.2.3"
run_validate MOCK_TOKEN_STATUS=429 MOCK_MANIFEST_STATUS=200
assert_eq "$STATUS" "1" "Token 429 exits 1 after retries"
assert_contains "$OUTPUT" "429 (rate limit) tras 3 reintentos" "Token 429 reports rate limit after 3 retries"
assert_eq "$(grep -c 'auth.docker.io/token?' "$CALL_LOG")" "4" \
  "Token 429 performs 4 total attempts (1 initial + 3 retries)"
assert_eq "$(grep -c 'registry-1.docker.io' "$CALL_LOG")" "0" \
  "Token 429 does not query manifest endpoint"
sleeps_429=$(tr -d '\r' < "$SLEEP_LOG" | tr '\n' ',')
assert_eq "$sleeps_429" "1,2,4," "Token 429 uses 1s, 2s, 4s exponential backoff"

# =============================================================================
# 6. Caída sin conexión (curl falla con código distinto de 0) -> exit 1
# =============================================================================
IMAGE_ARG="ditmar/api-leetcode:1.2.3"
run_validate MOCK_CURL_EXIT=7
assert_eq "$STATUS" "1" "Network failure exits 1"
assert_contains "$OUTPUT" "No se pudo conectar" "Network failure reports connection error"
assert_eq "$(wc -l < "$CALL_LOG" | tr -d ' ')" "1" "Network failure aborts on token request"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  exit 1
fi
exit 0
