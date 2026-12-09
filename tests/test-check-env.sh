#!/usr/bin/env bash
# CD-007: Isolated tests for environment variable validation.
# No real Railway requests or credentials are used.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-env.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

mkdir -p "$WORK/bin"

# Mock curl to prevent real network requests.
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
if [[ "${MOCK_FAILURE:-false}" == "true" ]]; then
    exit 7
fi

printf '%s\n' "$MOCK_RESPONSE"
EOF

chmod +x "$WORK/bin/curl"

export PATH="$WORK/bin:$PATH"
export RAILWAY_API_TOKEN="FAKE_TEST_TOKEN"

run_test() {
    local label="$1"
    local expected_code="$2"
    local expected_message="$3"
    shift 3

    local output
    local actual_code=0

    output=$(bash "$SCRIPT" "$@" 2>&1) || actual_code=$?

    if [[ "$actual_code" -eq "$expected_code" &&
          "$output" == *"$expected_message"* &&
          "$output" != *"FAKE_SECRET_VALUE"* &&
          "$output" != *"FAKE_TEST_TOKEN"* &&
          "$output" != *"FAKE_SENSITIVE_ERROR"* ]]; then
        printf 'PASS: %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf 'FAIL: %s (exit code: %s)\n' \
            "$label" "$actual_code" >&2
        FAIL=$((FAIL + 1))
    fi
}

# API: all required variables present.
export MOCK_RESPONSE='{"data":{"variables":{"DATABASE_URL":"FAKE_SECRET_VALUE","JWT_SECRET":"FAKE_SECRET_VALUE"}}}'

run_test "API ppd: required variables present" 0 \
    "All required variables are present" api-leetcode ppd

run_test "API prod: required variables present" 0 \
    "All required variables are present" api-leetcode prod

# Missing JWT_SECRET.
export MOCK_RESPONSE='{"data":{"variables":{"DATABASE_URL":"FAKE_SECRET_VALUE"}}}'

run_test "API: missing JWT_SECRET" 1 \
    "Missing required variable: JWT_SECRET" api-leetcode ppd

# Missing DATABASE_URL.
export MOCK_RESPONSE='{"data":{"variables":{"JWT_SECRET":"FAKE_SECRET_VALUE"}}}'

run_test "API: missing DATABASE_URL" 1 \
    "Missing required variable: DATABASE_URL" api-leetcode ppd

# Empty variable collection.
export MOCK_RESPONSE='{"data":{"variables":{}}}'

run_test "API: empty variable collection" 1 \
    "2 required variable(s) missing" api-leetcode ppd

# Optional variables must not block deployment.
export MOCK_RESPONSE='{"data":{"variables":{"DATABASE_URL":"FAKE_SECRET_VALUE","JWT_SECRET":"FAKE_SECRET_VALUE"}}}'

run_test "API: optional variables missing" 0 \
    "Optional variable not configured" api-leetcode ppd

# Unknown variables produce warnings.
export MOCK_RESPONSE='{"data":{"variables":{"DATABASE_URL":"FAKE_SECRET_VALUE","JWT_SECRET":"FAKE_SECRET_VALUE","EXTRA_VARIABLE":"FAKE_SECRET_VALUE"}}}'

run_test "API: undocumented variable warning" 0 \
    "Variable not listed in template: EXTRA_VARIABLE" api-leetcode ppd

# SPA required configuration.
export MOCK_RESPONSE='{"data":{"variables":{"API_BASE_URL":"http://api.example.invalid"}}}'

run_test "SPA ppd: API_BASE_URL present" 0 \
    "All required variables are present" leetcode-spa ppd

run_test "SPA prod: API_BASE_URL present" 0 \
    "All required variables are present" leetcode-spa prod

export MOCK_RESPONSE='{"data":{"variables":{}}}'

run_test "SPA: missing API_BASE_URL" 1 \
    "Missing required variable: API_BASE_URL" leetcode-spa ppd

# GraphQL errors must not expose sensitive response details.
export MOCK_RESPONSE='{"errors":[{"message":"FAKE_SENSITIVE_ERROR"}]}'

run_test "Railway: GraphQL error" 1 \
    "Unable to retrieve Railway variable names" api-leetcode ppd

# Invalid JSON.
export MOCK_RESPONSE='FAKE_SENSITIVE_ERROR'

run_test "Railway: malformed JSON" 1 \
    "Unable to retrieve Railway variable names" api-leetcode ppd

# Invalid response structure.
export MOCK_RESPONSE='{"data":{"variables":null}}'

run_test "Railway: invalid response structure" 1 \
    "Unable to retrieve Railway variable names" api-leetcode ppd

# Network failure.
export MOCK_FAILURE=true

run_test "Railway: connection failure" 1 \
    "Unable to retrieve Railway variable names" api-leetcode ppd

unset MOCK_FAILURE

# Invalid arguments.
run_test "Arguments: missing arguments" 1 \
    "Usage:"

run_test "Arguments: path traversal rejected" 1 \
    "Invalid application name" ../api-leetcode ppd

run_test "Arguments: invalid environment" 1 \
    "Invalid environment" api-leetcode dev

run_test "Arguments: nonexistent application" 1 \
    "Invalid application directory" nonexistent-app ppd

# Missing token.
unset RAILWAY_API_TOKEN

run_test "Authentication: missing token" 1 \
    "RAILWAY_API_TOKEN is not configured" api-leetcode ppd

printf '\n========================================\n'
printf 'CD-007 test results\n'
printf 'Passed: %s\n' "$PASS"
printf 'Failed: %s\n' "$FAIL"
printf '========================================\n'

if (( FAIL > 0 )); then
    exit 1
fi
