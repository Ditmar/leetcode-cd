#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s <app> <env>\n' "$0" >&2
  exit 2
}

[[ $# -eq 2 ]] || usage
APP="$1"
TARGET_ENV="$2"

if [[ ! "$APP" =~ ^[a-z0-9-]+$ ]]; then
  printf 'ERROR: invalid app name: %s\n' "$APP" >&2
  exit 2
fi
case "$TARGET_ENV" in
  ppd|prod) ;;
  *) printf 'ERROR: invalid environment: %s\n' "$TARGET_ENV" >&2; exit 2 ;;
esac

CONFIG_FILE="apps/$APP/$TARGET_ENV.json"
TEMPLATE_FILE="apps/$APP/variables.example.env"
[[ -f "$CONFIG_FILE" ]] || { printf 'ERROR: config file not found: %s\n' "$CONFIG_FILE" >&2; exit 2; }
[[ -f "$TEMPLATE_FILE" ]] || { printf 'ERROR: environment template not found: %s\n' "$TEMPLATE_FILE" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { printf 'ERROR: curl is required.\n' >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { printf 'ERROR: jq is required.\n' >&2; exit 2; }

: "${RAILWAY_API_TOKEN:?ERROR: RAILWAY_API_TOKEN is required}"
if [[ "$RAILWAY_API_TOKEN" == *$'\n'* || "$RAILWAY_API_TOKEN" == *$'\r'* ]]; then
  printf 'ERROR: RAILWAY_API_TOKEN contains invalid line breaks.\n' >&2
  exit 2
fi
RAILWAY_API="${RAILWAY_API:-https://backboard.railway.com/graphql/v2}"
RAILWAY_API_TIMEOUT="${RAILWAY_API_TIMEOUT:-30}"
PROJECT_ID=$(jq -er '.railwayProjectId' "$CONFIG_FILE")
ENVIRONMENT_ID=$(jq -er '.railwayEnvironmentId' "$CONFIG_FILE")
SERVICE_ID=$(jq -er '.railwayServiceId' "$CONFIG_FILE")

TEMP_AUTH=$(mktemp)
TEMP_TEMPLATE=$(mktemp)
TEMP_RAILWAY=$(mktemp)
trap 'rm -f "$TEMP_AUTH" "$TEMP_TEMPLATE" "$TEMP_RAILWAY"' EXIT
chmod 600 "$TEMP_AUTH"
ESCAPED_TOKEN="${RAILWAY_API_TOKEN//\\/\\\\}"
ESCAPED_TOKEN="${ESCAPED_TOKEN//\"/\\\"}"
printf 'header = "Authorization: Bearer %s"\n' "$ESCAPED_TOKEN" > "$TEMP_AUTH"

QUERY=$(jq -cn \
  --arg projectId "$PROJECT_ID" \
  --arg environmentId "$ENVIRONMENT_ID" \
  --arg serviceId "$SERVICE_ID" \
  '{query: "query Variables($projectId: String!, $environmentId: String!, $serviceId: String) { variables(projectId: $projectId, environmentId: $environmentId, serviceId: $serviceId) }", variables: {projectId: $projectId, environmentId: $environmentId, serviceId: $serviceId}}')

if ! curl_response=$(curl -sS --fail-with-body --max-time "$RAILWAY_API_TIMEOUT" \
  -X POST "$RAILWAY_API" -K "$TEMP_AUTH" \
  -H 'Content-Type: application/json' --data-raw "$QUERY" 2>&1); then
  printf 'ERROR: Railway API request failed.\n' >&2
  exit 1
fi

if ! printf '%s\n' "$curl_response" | jq -e '.errors == null or .errors == []' >/dev/null; then
  printf 'ERROR: Railway API returned a GraphQL error: %s\n' \
    "$(printf '%s\n' "$curl_response" | jq -r '.errors[]?.message // "unknown error"' | paste -sd '; ' -)" >&2
  exit 1
fi
if ! printf '%s\n' "$curl_response" | jq -e '.data.variables | type == "object"' >/dev/null; then
  printf 'ERROR: Railway API response did not contain service variables.\n' >&2
  exit 1
fi

# Store names only. Variable values are deliberately never written to output.
printf '%s\n' "$curl_response" | jq -r '.data.variables | keys[]' | sort -u > "$TEMP_RAILWAY"
awk '
  /^[[:space:]]*# Required:/ { required = ($0 ~ /Required:[[:space:]]+yes/); next }
  /^[A-Z_][A-Z0-9_]*=/ {
    name = $0; sub(/=.*/, "", name); print name "|" (required ? "yes" : "no"); required = 0
  }
' "$TEMPLATE_FILE" | sort -u > "$TEMP_TEMPLATE"

MISSING=$(comm -23 <(cut -d'|' -f1 "$TEMP_TEMPLATE") "$TEMP_RAILWAY")
MISSING_REQUIRED=$(comm -23 <(awk -F'|' '$2 == "yes" { print $1 }' "$TEMP_TEMPLATE") "$TEMP_RAILWAY")
EXTRA=$(comm -13 <(cut -d'|' -f1 "$TEMP_TEMPLATE") "$TEMP_RAILWAY")

if [[ -n "$MISSING_REQUIRED" ]]; then
  printf 'ERROR: required Railway variables missing for %s/%s:\n%s\n' \
    "$APP" "$TARGET_ENV" "$MISSING_REQUIRED" >&2
  exit 1
fi
if [[ -n "$MISSING" ]]; then
  printf 'WARNING: optional Railway variables not set for %s/%s:\n%s\n' \
    "$APP" "$TARGET_ENV" "$MISSING" >&2
fi
if [[ -n "$EXTRA" ]]; then
  printf 'WARNING: Railway variables not documented in %s:\n%s\n' \
    "$TEMPLATE_FILE" "$EXTRA" >&2
fi

printf 'Environment variables verified for %s/%s (%s documented names).\n' \
  "$APP" "$TARGET_ENV" "$(wc -l < "$TEMP_TEMPLATE" | tr -d ' ')"
