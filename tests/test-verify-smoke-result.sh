#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/verify-smoke-result.sh"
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
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3"}' \
  > "$WORK/ppd.json"

write_result() {
  local path="$1"
  shift
  jq -n "$@" > "$path"
}

write_result "$WORK/passed.json" \
  --arg image 'ditmar/api-leetcode:1.2.3' \
  '{app:"api-leetcode",environment:"ppd",image:$image,status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"2"}'

bash "$SCRIPT" "$WORK/ppd.json" "$WORK/passed.json" 54321 2 ||
  fail "matching PASSED result was rejected"
pass "matching PPD result is accepted"

for status in FAILED BLOCKED; do
  write_result "$WORK/$status.json" \
    --arg status "$status" \
    '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:$status,timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"2"}'
  expect_failure "$status result is rejected" "Smoke result status is not PASSED" \
    bash "$SCRIPT" "$WORK/ppd.json" "$WORK/$status.json" 54321 2
done

write_result "$WORK/other-app.json" \
  '{app:"leetcode-spa",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"2"}'
expect_failure "different application is rejected" "Smoke result application does not match PPD configuration" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/other-app.json" 54321 2

write_result "$WORK/other-environment.json" \
  '{app:"api-leetcode",environment:"prod",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"2"}'
expect_failure "non-PPD result is rejected" "Smoke result environment is not ppd" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/other-environment.json" 54321 2

write_result "$WORK/other-image.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.4",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"2"}'
expect_failure "different image is rejected" "Smoke result image does not match PPD configuration" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/other-image.json" 54321 2

write_result "$WORK/other-run.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54322",runAttempt:"2"}'
expect_failure "different run ID is rejected" "Smoke result runId does not match expected run ID" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/other-run.json" 54321 2

write_result "$WORK/other-attempt.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321",runAttempt:"3"}'
expect_failure "different run attempt is rejected" "Smoke result runAttempt does not match expected run attempt" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/other-attempt.json" 54321 2

write_result "$WORK/missing-run.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runAttempt:"2"}'
expect_failure "missing result runId is rejected" "Smoke result fields are missing or invalid" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/missing-run.json" 54321 2

write_result "$WORK/missing-attempt.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00Z",runId:"54321"}'
expect_failure "missing result run attempt is rejected" "Smoke result fields are missing or invalid" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/missing-attempt.json" 54321 2

write_result "$WORK/bad-date-format.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-12-03T17:00:00-04:00",runId:"54321",runAttempt:"2"}'
expect_failure "non-UTC timestamp is rejected" "Smoke result timestamp must be a valid UTC timestamp" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/bad-date-format.json" 54321 2

write_result "$WORK/bad-date-value.json" \
  '{app:"api-leetcode",environment:"ppd",image:"ditmar/api-leetcode:1.2.3",status:"PASSED",timestamp:"2026-02-30T17:00:00Z",runId:"54321",runAttempt:"2"}'
expect_failure "invalid calendar date is rejected" "Smoke result timestamp must be a valid UTC timestamp" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/bad-date-value.json" 54321 2

printf '{invalid json\n' > "$WORK/malformed-result.json"
expect_failure "malformed result JSON is rejected" "Smoke result must contain exactly one valid JSON object" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/malformed-result.json" 54321 2

printf '{invalid json\n' > "$WORK/malformed-config.json"
expect_failure "malformed PPD config is rejected" "PPD configuration must contain exactly one valid JSON object" \
  bash "$SCRIPT" "$WORK/malformed-config.json" "$WORK/passed.json" 54321 2

jq '.environment = "prod"' "$WORK/ppd.json" > "$WORK/prod-config.json"
expect_failure "production configuration is rejected" "environment ppd" \
  bash "$SCRIPT" "$WORK/prod-config.json" "$WORK/passed.json" 54321 2

jq '.image = "ditmar/api-leetcode:latest"' "$WORK/ppd.json" > "$WORK/invalid-image-config.json"
expect_failure "invalid PPD config image is rejected" "PPD configuration image is invalid" \
  bash "$SCRIPT" "$WORK/invalid-image-config.json" "$WORK/passed.json" 54321 2

expect_failure "invalid expected run ID is rejected" "Expected run ID must be a positive integer" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/passed.json" 0 2

expect_failure "invalid expected run attempt is rejected" "Expected run attempt must be a positive integer" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/passed.json" 54321 0

expect_failure "missing result file is rejected" "Smoke result is missing or unreadable" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/missing.json" 54321 2

expect_failure "incorrect argument count is rejected" "Usage:" \
  bash "$SCRIPT" "$WORK/ppd.json" "$WORK/passed.json"

printf 'All smoke-result verification tests passed.\n'
