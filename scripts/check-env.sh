#!/usr/bin/env bash
# CD-007: Validate required Railway environment variable names.
# Usage: bash scripts/check-env.sh <app> <env>

set +x
set -euo pipefail

fail() {
    printf '[ERROR] %s\n' "$1" >&2
    exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

[[ $# -eq 2 ]] || fail "Usage: $0 <app> <ppd|prod>"

APP="$1"
ENVIRONMENT="$2"

[[ "$APP" =~ ^[a-z0-9-]+$ ]] || fail "Invalid application name."

case "$ENVIRONMENT" in
    ppd|prod) ;;
    *) fail "Invalid environment. Expected ppd or prod." ;;
esac

APP_DIR="$REPO_ROOT/apps/$APP"
CONFIG_FILE="$APP_DIR/$ENVIRONMENT.json"
TEMPLATE="$APP_DIR/variables.example.env"

[[ -d "$APP_DIR" && ! -L "$APP_DIR" ]] ||
    fail "Invalid application directory."

[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] ||
    fail "Deployment configuration not found."

[[ -f "$TEMPLATE" && ! -L "$TEMPLATE" ]] ||
    fail "Environment variable template not found."

for dependency in jq curl; do
    command -v "$dependency" >/dev/null 2>&1 ||
        fail "Missing dependency: $dependency"
done

# Validate the deployment target and Railway identifiers.
if ! jq -e \
    --arg app "$APP" \
    --arg env "$ENVIRONMENT" \
    '
    .app == $app and
    .environment == $env and
    (.railwayProjectId | type == "string" and length > 0) and
    (.railwayEnvironmentId | type == "string" and length > 0) and
    (.railwayServiceId | type == "string" and length > 0)
    ' "$CONFIG_FILE" >/dev/null 2>&1; then
    fail "Invalid deployment configuration."
fi

PROJECT_ID=$(jq -r '.railwayProjectId' "$CONFIG_FILE")
ENVIRONMENT_ID=$(jq -r '.railwayEnvironmentId' "$CONFIG_FILE")
SERVICE_ID=$(jq -r '.railwayServiceId' "$CONFIG_FILE")

# Reuse the repository environment policy.
# shellcheck source=scripts/environment-policy.sh
source "$SCRIPT_DIR/environment-policy.sh"

RAILWAY_ENVIRONMENT=$(jq -r '.railwayEnvironment // empty' "$CONFIG_FILE")

[[ -n "$RAILWAY_ENVIRONMENT" ]] ||
    fail "Missing Railway environment."

resolve_target_env "$ENVIRONMENT" "$RAILWAY_ENVIRONMENT" >/dev/null ||
    fail "Incompatible deployment environments."

# Parse template metadata without executing the template.
declare -A REQUIRED=()
declare -A OPTIONAL=()
declare -A KNOWN=()

classification=""

while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"

    if [[ "$line" =~ ^#[[:space:]]+(required|optional)[[:space:]]+\|[[:space:]]+(secret|public)[[:space:]]+\| ]]; then
        [[ -z "$classification" ]] ||
            fail "Template metadata without a variable."

        classification="${BASH_REMATCH[1]}"

    elif [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]]; then
        name="${BASH_REMATCH[1]}"

        [[ -n "$classification" ]] ||
            fail "Missing metadata for $name."

        [[ -z "${KNOWN[$name]+x}" ]] ||
            fail "Duplicate template variable: $name"

        KNOWN["$name"]=1

        if [[ "$classification" == "required" ]]; then
            REQUIRED["$name"]=1
        else
            OPTIONAL["$name"]=1
        fi

        classification=""

    elif [[ -z "$line" || "$line" == \#* ]]; then
        continue
    else
        fail "Invalid template format."
    fi
done < "$TEMPLATE"

[[ -z "$classification" ]] ||
    fail "Incomplete template metadata."

[[ ${#REQUIRED[@]} -gt 0 ]] ||
    fail "Template has no required variables."

# Authenticate without exposing the token in process arguments.
[[ -n "${RAILWAY_API_TOKEN:-}" ]] ||
    fail "RAILWAY_API_TOKEN is not configured."

[[ "$RAILWAY_API_TOKEN" != *$'\n'* &&
   "$RAILWAY_API_TOKEN" != *$'\r'* ]] ||
    fail "Invalid Railway API token."

umask 077
AUTH_CONFIG=$(mktemp)
trap 'rm -f "$AUTH_CONFIG"' EXIT

escaped_token="${RAILWAY_API_TOKEN//\\/\\\\}"
escaped_token="${escaped_token//\"/\\\"}"

printf 'header = "Authorization: Bearer %s"\n' \
    "$escaped_token" > "$AUTH_CONFIG"

unset escaped_token

QUERY=$(jq -n \
    --arg projectId "$PROJECT_ID" \
    --arg environmentId "$ENVIRONMENT_ID" \
    --arg serviceId "$SERVICE_ID" \
    '{
        query: "query Variables($projectId: String!, $environmentId: String!, $serviceId: String) { variables(projectId: $projectId, environmentId: $environmentId, serviceId: $serviceId) }",
        variables: {
            projectId: $projectId,
            environmentId: $environmentId,
            serviceId: $serviceId
        }
    }')

printf '[INFO] Checking environment variables for %s/%s\n' \
    "$APP" "$ENVIRONMENT"

# Extract only names. Never print raw API responses or errors.
if ! variable_names=$(
    curl -q --silent --fail --max-time 30 \
        --config "$AUTH_CONFIG" \
        --request POST \
        --header "Content-Type: application/json" \
        --data-raw "$QUERY" \
        "https://backboard.railway.app/graphql/v2" 2>/dev/null |
    jq -er '
        if ((.errors // []) != []) then
            error("GraphQL request failed")
        elif (.data.variables | type) != "object" then
            error("Invalid variable response")
        else
            .data.variables | keys |
            if all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$"))
            then join("\n")
            else error("Invalid variable names")
            end
        end
    ' 2>/dev/null
); then
    fail "Unable to retrieve Railway variable names."
fi

declare -A PRESENT=()

while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    PRESENT["$name"]=1
done <<< "$variable_names"

missing=0

for name in "${!REQUIRED[@]}"; do
    if [[ -z "${PRESENT[$name]+x}" ]]; then
        printf '[ERROR] Missing required variable: %s\n' "$name" >&2
        missing=$((missing + 1))
    fi
done

for name in "${!OPTIONAL[@]}"; do
    if [[ -z "${PRESENT[$name]+x}" ]]; then
        printf '[INFO] Optional variable not configured: %s\n' "$name"
    fi
done

for name in "${!PRESENT[@]}"; do
    if [[ -z "${KNOWN[$name]+x}" ]]; then
        printf '[WARN] Variable not listed in template: %s\n' "$name"
    fi
done

if (( missing > 0 )); then
    fail "Deployment blocked: $missing required variable(s) missing."
fi

printf '[OK] All required variables are present for %s/%s.\n' \
    "$APP" "$ENVIRONMENT"
