#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

error() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

if (($# != 4)); then
  error "Usage: $0 <ppd-config.json> <result.json> <expected-run-id> <expected-run-attempt>"
fi

CONFIG_FILE="$1"
RESULT_FILE="$2"
EXPECTED_RUN_ID="$3"
EXPECTED_RUN_ATTEMPT="$4"

[[ -f "$CONFIG_FILE" && -r "$CONFIG_FILE" ]] || error "PPD configuration is missing or unreadable"
[[ -f "$RESULT_FILE" && -r "$RESULT_FILE" ]] || error "Smoke result is missing or unreadable"
[[ "$EXPECTED_RUN_ID" =~ ^[1-9][0-9]*$ ]] || error "Expected run ID must be a positive integer"
[[ "$EXPECTED_RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]] || error "Expected run attempt must be a positive integer"
command -v jq >/dev/null 2>&1 || error "jq is required"

if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$CONFIG_FILE" >/dev/null 2>&1; then
  error "PPD configuration must contain exactly one valid JSON object"
fi

if ! jq -e '
  (.app | type == "string" and test("^[a-z0-9][a-z0-9-]*$"))
  and .environment == "ppd"
  and (.image | type == "string" and length > 0)
' "$CONFIG_FILE" >/dev/null 2>&1; then
  error "Configuration must contain a valid app, environment ppd, and image"
fi

APP="$(jq -r '.app' "$CONFIG_FILE")"
IMAGE="$(jq -r '.image' "$CONFIG_FILE")"
if ! bash "$SCRIPT_DIR/validate-pr-image.sh" --format-only ppd "$IMAGE"; then
  error "PPD configuration image is invalid"
fi

if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$RESULT_FILE" >/dev/null 2>&1; then
  error "Smoke result must contain exactly one valid JSON object"
fi

if ! jq -e '
  (.app | type == "string" and length > 0)
  and (.environment | type == "string" and length > 0)
  and (.image | type == "string" and length > 0)
  and (.status | type == "string")
  and (.timestamp | type == "string")
  and (.runId | type == "string" and test("^[1-9][0-9]*$"))
  and (.runAttempt | type == "string" and test("^[1-9][0-9]*$"))
' "$RESULT_FILE" >/dev/null 2>&1; then
  error "Smoke result fields are missing or invalid"
fi

if ! jq -e '
  .timestamp as $timestamp
  | ($timestamp | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    and (try (($timestamp | fromdateiso8601 | todateiso8601) == $timestamp) catch false)
' "$RESULT_FILE" >/dev/null 2>&1; then
  error "Smoke result timestamp must be a valid UTC timestamp"
fi

[[ "$(jq -r '.status' "$RESULT_FILE")" == "PASSED" ]] || error "Smoke result status is not PASSED"
[[ "$(jq -r '.app' "$RESULT_FILE")" == "$APP" ]] || error "Smoke result application does not match PPD configuration"
[[ "$(jq -r '.environment' "$RESULT_FILE")" == "ppd" ]] || error "Smoke result environment is not ppd"
[[ "$(jq -r '.image' "$RESULT_FILE")" == "$IMAGE" ]] || error "Smoke result image does not match PPD configuration"
[[ "$(jq -r '.runId' "$RESULT_FILE")" == "$EXPECTED_RUN_ID" ]] || error "Smoke result runId does not match expected run ID"
[[ "$(jq -r '.runAttempt' "$RESULT_FILE")" == "$EXPECTED_RUN_ATTEMPT" ]] || error "Smoke result runAttempt does not match expected run attempt"

printf 'Smoke result verified for %s image %s runId %s attempt %s\n' \
  "$APP" "$IMAGE" "$EXPECTED_RUN_ID" "$EXPECTED_RUN_ATTEMPT"
