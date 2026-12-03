#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; }

mkdir -p "$TEMP_DIR/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'printf '\''{"data":{"variables":%s}}\n'\'' "$MOCK_VARIABLES"' \
  > "$TEMP_DIR/bin/curl"
chmod +x "$TEMP_DIR/bin/curl"

template_names() {
  awk '/^[A-Z_][A-Z0-9_]*=/ { name=$0; sub(/=.*/, "", name); print name }' "$1" |
    jq -R -s 'split("\n") | map(select(length > 0)) | map({(.): "fixture-value"}) | add'
}

API_VARIABLES=$(template_names "$ROOT/apps/api-leetcode/variables.example.env")
SPA_VARIABLES=$(template_names "$ROOT/apps/leetcode-spa/variables.example.env")

WORKER_TEMPLATE="$ROOT/apps/worker/variables.example.env"
[[ -f "$WORKER_TEMPLATE" ]] || fail "worker environment template is missing"
for variable in RABBITMQ_URL PISTON_URL PISTON_TOKEN PISTON_LANGUAGE_MAP WORKER_CONCURRENCY; do
  grep -Eq "^${variable}=" "$WORKER_TEMPLATE" ||
    fail "worker template is missing $variable"
done
pass "worker template documents pending integration variables"

run_check() {
  local app="$1" env_name="$2" variables="$3"
  PATH="$TEMP_DIR/bin:$PATH" MOCK_VARIABLES="$variables" RAILWAY_API_TOKEN='fixture-token' \
    bash "$ROOT/scripts/check-env.sh" "$app" "$env_name"
}

run_check api-leetcode ppd "$API_VARIABLES" >/dev/null ||
  fail "matching API variables were rejected"
pass "accepts matching API variables"

run_check leetcode-spa ppd "$SPA_VARIABLES" >/dev/null ||
  fail "matching SPA variables were rejected"
pass "accepts matching SPA variables"

MISSING_JWT=$(printf '%s\n' "$API_VARIABLES" | jq 'del(.JWT_SECRET)')
set +e
OUTPUT=$(PATH="$TEMP_DIR/bin:$PATH" MOCK_VARIABLES="$MISSING_JWT" RAILWAY_API_TOKEN='fixture-token' \
  bash "$ROOT/scripts/check-env.sh" api-leetcode ppd 2>&1)
STATUS=$?
set -e
[[ "$STATUS" -ne 0 ]] || fail "missing required JWT_SECRET was accepted"
grep -Fq 'JWT_SECRET' <<< "$OUTPUT" || fail "missing JWT_SECRET message was unclear"
pass "fails clearly when JWT_SECRET is missing"

SECRET_VALUE='do-not-print-this-secret'
LEAK_CHECK=$(printf '%s\n' "$API_VARIABLES" | jq --arg value "$SECRET_VALUE" '.JWT_SECRET = $value')
OUTPUT=$(run_check api-leetcode ppd "$LEAK_CHECK" 2>&1)
if grep -Fq "$SECRET_VALUE" <<< "$OUTPUT"; then
  fail "Railway variable values were printed"
fi
pass "does not print Railway variable values"

printf 'All environment-variable checks passed.\n'
