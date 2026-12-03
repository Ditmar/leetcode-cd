#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

error() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

if (($# != 3)); then
  error "Usage: $0 <config.json> <PASSED|FAILED|BLOCKED> <output.json>"
fi

CONFIG_FILE="$1"
STATUS="$2"
OUTPUT_FILE="$3"

[[ -f "$CONFIG_FILE" && -r "$CONFIG_FILE" ]] || error "Configuration file is missing or unreadable"
[[ -n "$OUTPUT_FILE" ]] || error "Output path must not be empty"
case "$STATUS" in
  PASSED|FAILED|BLOCKED) ;;
  *) error "Status must be PASSED, FAILED, or BLOCKED" ;;
esac

command -v jq >/dev/null 2>&1 || error "jq is required"

if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$CONFIG_FILE" >/dev/null 2>&1; then
  error "Configuration must contain exactly one valid JSON object"
fi

if ! jq -e '
  (.app | type == "string" and test("^[a-z0-9][a-z0-9-]*$"))
  and (.environment | type == "string" and
    (. == "dev" or . == "qa" or . == "ppd" or . == "prod"))
  and (.image | type == "string" and length > 0)
' "$CONFIG_FILE" >/dev/null 2>&1; then
  error "Configuration must contain valid app, environment, and image fields"
fi

APP="$(jq -r '.app' "$CONFIG_FILE")"
ENVIRONMENT="$(jq -r '.environment' "$CONFIG_FILE")"
IMAGE="$(jq -r '.image' "$CONFIG_FILE")"

if ! bash "$SCRIPT_DIR/validate-pr-image.sh" --format-only "$ENVIRONMENT" "$IMAGE"; then
  error "Configuration contains an invalid image reference"
fi

if [[ -e "$OUTPUT_FILE" && "$CONFIG_FILE" -ef "$OUTPUT_FILE" ]]; then
  error "Output path must not overwrite the configuration"
fi
[[ ! -d "$OUTPUT_FILE" ]] || error "Output path must not be a directory"

OUTPUT_DIR="$(dirname -- "$OUTPUT_FILE")"
[[ -d "$OUTPUT_DIR" && -w "$OUTPUT_DIR" ]] || error "Output directory does not exist or is not writable"

RUN_ID="${GITHUB_RUN_ID:-}"
if [[ -n "$RUN_ID" && ! "$RUN_ID" =~ ^[1-9][0-9]*$ ]]; then
  error "GITHUB_RUN_ID must be a positive integer when provided"
fi
RUN_ATTEMPT="${GITHUB_RUN_ATTEMPT:-}"
if [[ -n "$RUN_ID" && ! "$RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]]; then
  error "GITHUB_RUN_ATTEMPT must be a positive integer when GITHUB_RUN_ID is provided"
fi
if [[ -z "$RUN_ID" && -n "$RUN_ATTEMPT" ]]; then
  error "GITHUB_RUN_ATTEMPT cannot be provided without GITHUB_RUN_ID"
fi

TIMESTAMP="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" || error "Could not generate a UTC timestamp"
[[ "$TIMESTAMP" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
  error "Generated timestamp is not valid UTC"

TEMP_FILE="$(mktemp -- "${OUTPUT_FILE}.tmp.XXXXXX")" || error "Could not create temporary result file"
trap 'rm -f -- "$TEMP_FILE"' EXIT

if [[ -n "$RUN_ID" ]]; then
  jq -n \
    --arg app "$APP" \
    --arg environment "$ENVIRONMENT" \
    --arg image "$IMAGE" \
    --arg status "$STATUS" \
    --arg timestamp "$TIMESTAMP" \
    --arg runId "$RUN_ID" \
    --arg runAttempt "$RUN_ATTEMPT" \
    '{app:$app, environment:$environment, image:$image, status:$status, timestamp:$timestamp, runId:$runId, runAttempt:$runAttempt}' \
    > "$TEMP_FILE"
else
  jq -n \
    --arg app "$APP" \
    --arg environment "$ENVIRONMENT" \
    --arg image "$IMAGE" \
    --arg status "$STATUS" \
    --arg timestamp "$TIMESTAMP" \
    '{app:$app, environment:$environment, image:$image, status:$status, timestamp:$timestamp}' \
    > "$TEMP_FILE"
fi

mv -f -- "$TEMP_FILE" "$OUTPUT_FILE" || error "Could not write smoke result"
trap - EXIT
printf 'Wrote smoke result: %s\n' "$OUTPUT_FILE"
