#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/write-smoke-result.sh"
WORK="$(mktemp -d)"
readonly ROOT SCRIPT WORK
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
  shift 2
  local output

  if output=$("$@" 2>&1); then
    fail "$description unexpectedly succeeded"
  fi
  [[ "$output" == *"$expected"* ]] || fail "$description did not report '$expected': $output"
  pass "$description"
}

command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v bash >/dev/null 2>&1 || fail "bash is required"

jq -n \
  --arg image 'ditmar/api-leetcode:1.2.3' \
  '{app:"api-leetcode",environment:"prod",image:$image,password:"fixture-only",token:"fixture-only"}' \
  > "$WORK/config.json"

for status in PASSED FAILED BLOCKED; do
  result="$WORK/$status.json"
  GITHUB_RUN_ID=123456 GITHUB_RUN_ATTEMPT=2 \
    bash "$SCRIPT" "$WORK/config.json" "$status" "$result" >/dev/null
  jq -e --arg status "$status" '
    .app == "api-leetcode"
    and .environment == "prod"
    and .image == "ditmar/api-leetcode:1.2.3"
    and .status == $status
    and (.timestamp | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    and .runId == "123456"
    and .runAttempt == "2"
    and (has("password") | not)
    and (has("token") | not)
  ' "$result" >/dev/null || fail "result fields were invalid for status $status"
  grep -Fq 'fixture-only' "$result" && fail "credentials-like config fields leaked into the result"
  pass "valid $status result preserves exact image and excludes unrelated fields"
done

env -u GITHUB_RUN_ID -u GITHUB_RUN_ATTEMPT \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/no-run-id.json" >/dev/null
jq -e '(["runId","runAttempt"] - keys | length) == 2' "$WORK/no-run-id.json" >/dev/null ||
  fail "runId and runAttempt should be omitted when GITHUB_RUN_ID is absent"
pass "missing GITHUB_RUN_ID is supported and omitted"

expect_failure "invalid status is rejected" "Status must be PASSED, FAILED, or BLOCKED" \
  bash "$SCRIPT" "$WORK/config.json" UNKNOWN "$WORK/invalid-status.json"

printf '{invalid json\n' > "$WORK/malformed.json"
expect_failure "malformed config is rejected" "Configuration must contain exactly one valid JSON object" \
  bash "$SCRIPT" "$WORK/malformed.json" PASSED "$WORK/malformed-result.json"

printf '[]\n' > "$WORK/not-object.json"
expect_failure "non-object config is rejected" "Configuration must contain exactly one valid JSON object" \
  bash "$SCRIPT" "$WORK/not-object.json" PASSED "$WORK/not-object-result.json"

jq 'del(.app)' "$WORK/config.json" > "$WORK/missing-app.json"
expect_failure "missing app is rejected" "valid app, environment, and image fields" \
  bash "$SCRIPT" "$WORK/missing-app.json" PASSED "$WORK/missing-app-result.json"

jq '.environment = "staging"' "$WORK/config.json" > "$WORK/invalid-environment.json"
expect_failure "unsupported environment is rejected" "valid app, environment, and image fields" \
  bash "$SCRIPT" "$WORK/invalid-environment.json" PASSED "$WORK/invalid-environment-result.json"

jq '.image = "ditmar/api-leetcode:latest"' "$WORK/config.json" > "$WORK/invalid-image.json"
expect_failure "invalid image is rejected" "The mutable 'latest' tag is not allowed" \
  bash "$SCRIPT" "$WORK/invalid-image.json" PASSED "$WORK/invalid-image-result.json"

expect_failure "invalid GITHUB_RUN_ID is rejected" "GITHUB_RUN_ID must be a positive integer" \
  env GITHUB_RUN_ID=not-a-run-id GITHUB_RUN_ATTEMPT=2 \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/invalid-run-id.json"

expect_failure "missing GITHUB_RUN_ATTEMPT is rejected with a run ID" \
  "GITHUB_RUN_ATTEMPT must be a positive integer" \
  env -u GITHUB_RUN_ATTEMPT GITHUB_RUN_ID=123456 \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/missing-run-attempt.json"

expect_failure "invalid GITHUB_RUN_ATTEMPT is rejected" \
  "GITHUB_RUN_ATTEMPT must be a positive integer" \
  env GITHUB_RUN_ID=123456 GITHUB_RUN_ATTEMPT=0 \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/invalid-run-attempt.json"

expect_failure "GITHUB_RUN_ATTEMPT without GITHUB_RUN_ID is rejected" \
  "GITHUB_RUN_ATTEMPT cannot be provided without GITHUB_RUN_ID" \
  env -u GITHUB_RUN_ID GITHUB_RUN_ATTEMPT=2 \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/orphan-run-attempt.json"

expect_failure "config cannot be used as output" "Output path must not overwrite the configuration" \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/config.json"

expect_failure "missing output directory is rejected" "Output directory does not exist or is not writable" \
  bash "$SCRIPT" "$WORK/config.json" PASSED "$WORK/missing/result.json"

expect_failure "incorrect argument count is rejected" "Usage:" \
  bash "$SCRIPT" "$WORK/config.json" PASSED

printf 'All smoke-result tests passed.\n'
