#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

error() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

if (($# != 2)); then
  error "Usage: $0 <config.json> <result.json>"
fi

CONFIG_FILE="$1"
RESULT_FILE="$2"
SMOKE_STATUS="FAILED"
SMOKE_EXIT=0

if [[ -z "${GITHUB_RUN_ID:-}" || -z "${GITHUB_RUN_ATTEMPT:-}" ]]; then
  error "GITHUB_RUN_ID and GITHUB_RUN_ATTEMPT are required"
fi

if timeout --signal=TERM --kill-after=2s 105s \
  bash "$SCRIPT_DIR/smoke-tests.sh" "$CONFIG_FILE"; then
  SMOKE_EXIT=0
else
  SMOKE_EXIT=$?
fi

case "$SMOKE_EXIT" in
  0) SMOKE_STATUS="PASSED" ;;
  2) SMOKE_STATUS="BLOCKED" ;;
  *) SMOKE_STATUS="FAILED" ;;
esac

bash "$SCRIPT_DIR/write-smoke-result.sh" "$CONFIG_FILE" "$SMOKE_STATUS" "$RESULT_FILE"

case "$SMOKE_STATUS" in
  PASSED)
    printf 'Smoke tests PASSED; result recorded at %s\n' "$RESULT_FILE"
    exit 0
    ;;
  FAILED)
    printf 'Smoke tests FAILED (exit %s); result recorded at %s\n' "$SMOKE_EXIT" "$RESULT_FILE" >&2
    exit 1
    ;;
  BLOCKED)
    printf '::warning::Smoke tests BLOCKED; deployment will continue and the result remains BLOCKED.\n'
    printf 'Smoke tests BLOCKED; result recorded at %s\n' "$RESULT_FILE"
    exit 0
    ;;
esac
