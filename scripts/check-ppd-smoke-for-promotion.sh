#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PAGE_SIZE=100
readonly MAX_API_PAGES=100

error() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

if (($# != 2)); then
  error "Usage: $0 <ppd-config.json> <expected-image>"
fi

CONFIG_FILE="$1"
EXPECTED_IMAGE="$2"
[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" && -r "$CONFIG_FILE" ]] ||
  error "PPD configuration is missing, unreadable, or a symbolic link"
[[ -n "$EXPECTED_IMAGE" ]] || error "Expected promotion image is empty"
[[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
  error "GITHUB_REPOSITORY is missing or invalid"
[[ -n "${GH_TOKEN:-}" ]] || error "GH_TOKEN is required to inspect GitHub Actions"

for dependency in gh jq; do
  command -v "$dependency" >/dev/null 2>&1 || error "Required tool not found: $dependency"
done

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
CONFIG_IMAGE="$(jq -r '.image' "$CONFIG_FILE")"
[[ "$CONFIG_IMAGE" == "$EXPECTED_IMAGE" ]] ||
  error "PPD image does not match the image selected for promotion"

TEMP_DIR="$(mktemp -d)" || error "Could not create temporary directory"
trap 'rm -rf -- "$TEMP_DIR"' EXIT

fetch_api_page() {
  local endpoint="$1"
  local array_key="$2"
  local page="$3"
  local response_file="$4"
  local records_file="$5"
  local separator="?"

  [[ "$endpoint" != *"?"* ]] || separator="&"
  if ! gh api "${endpoint}${separator}per_page=${PAGE_SIZE}&page=${page}" > "$response_file" 2>/dev/null; then
    error "GitHub API request failed while reading $endpoint"
  fi

  if ! jq -e -s --arg key "$array_key" '
    length == 1
    and (.[0] | type == "object" and (.[$key] | type == "array"))
  ' "$response_file" >/dev/null 2>&1; then
    error "GitHub API returned an invalid $array_key response"
  fi

  jq -c --arg key "$array_key" '.[$key][]' "$response_file" > "$records_file" ||
    error "Could not parse GitHub API $array_key response"
}

fetch_all_api_records() {
  local endpoint="$1"
  local array_key="$2"
  local records_file="$3"
  local page=1
  local page_count

  : > "$records_file"
  while ((page <= MAX_API_PAGES)); do
    fetch_api_page "$endpoint" "$array_key" "$page" \
      "$TEMP_DIR/page.json" "$TEMP_DIR/page-records.jsonl"
    page_count="$(jq -r --arg key "$array_key" '.[$key] | length' "$TEMP_DIR/page.json")"
    cat "$TEMP_DIR/page-records.jsonl" >> "$records_file"
    ((page_count < PAGE_SIZE)) && return 0
    page=$((page + 1))
  done

  error "GitHub API pagination exceeded the safe limit for $endpoint"
}

RUNS_ENDPOINT="repos/$GITHUB_REPOSITORY/actions/workflows/deploy.yml/runs?sort=created&direction=desc"
RUNS_PAGE=1
LATEST_RUN_FOUND=false
RUN_ID=""
RUN_ATTEMPT=""

while ((RUNS_PAGE <= MAX_API_PAGES)); do
  fetch_api_page "$RUNS_ENDPOINT" "workflow_runs" "$RUNS_PAGE" \
    "$TEMP_DIR/runs-page.json" "$TEMP_DIR/runs-page.jsonl"
  RUNS_PAGE_COUNT="$(jq -r '.workflow_runs | length' "$TEMP_DIR/runs-page.json")"

  while IFS= read -r run_record; do
    [[ -n "$run_record" ]] || continue
    if ! jq -e '
      (.id | type == "number" and . > 0 and floor == .)
      and (.run_attempt | type == "number" and . > 0 and floor == .)
      and (.status | type == "string" and length > 0)
      and (
        .status != "completed"
        or (.conclusion | type == "string" and length > 0)
      )
      and (.head_branch | type == "string" and length > 0)
      and (.event | type == "string" and length > 0)
      and (.created_at | type == "string" and length > 0)
    ' <<< "$run_record" >/dev/null 2>&1; then
      error "GitHub returned incomplete deploy run metadata"
    fi

    candidate_run_id="$(jq -r '.id' <<< "$run_record")"
    candidate_attempt="$(jq -r '.run_attempt' <<< "$run_record")"
    candidate_branch="$(jq -r '.head_branch' <<< "$run_record")"
    candidate_event="$(jq -r '.event' <<< "$run_record")"
    candidate_status="$(jq -r '.status' <<< "$run_record")"
    candidate_conclusion="$(jq -r '.conclusion // empty' <<< "$run_record")"
    jobs_endpoint="repos/$GITHUB_REPOSITORY/actions/runs/$candidate_run_id/attempts/$candidate_attempt/jobs"
    fetch_all_api_records "$jobs_endpoint" "jobs" "$TEMP_DIR/jobs.jsonl"

    matching_jobs="$TEMP_DIR/matching-jobs.json"
    jq -s --arg expected_name "Deploy $APP → ppd" \
      '[.[] | select(.name == $expected_name)]' \
      "$TEMP_DIR/jobs.jsonl" > "$matching_jobs" ||
      error "Could not identify the PPD deploy job in run $candidate_run_id"
    matching_count="$(jq -r 'length' "$matching_jobs")"

    if [[ "$matching_count" == "0" ]]; then
      if [[ "$candidate_status" != "completed" ]]; then
        error "Newer deploy workflow run $candidate_run_id is $candidate_status and its matrix target is not identifiable"
      fi
      [[ "$candidate_conclusion" == "success" ]] ||
        error "Newer deploy workflow run $candidate_run_id did not succeed and its matrix target is not identifiable"
      continue
    fi
    [[ "$matching_count" == "1" ]] ||
      error "Run $candidate_run_id contains ambiguous matching PPD deploy jobs"

    [[ "$candidate_branch" == "master" ]] ||
      error "Latest PPD deploy run $candidate_run_id is not from master"
    [[ "$candidate_event" == "push" || "$candidate_event" == "workflow_dispatch" ]] ||
      error "Latest PPD deploy run $candidate_run_id has an unsupported event"

    job_record="$(jq -c '.[0]' "$matching_jobs")"
    job_status="$(jq -r '.status // empty' <<< "$job_record")"
    job_conclusion="$(jq -r '.conclusion // empty' <<< "$job_record")"
    [[ "$job_status" == "completed" && "$job_conclusion" == "success" ]] ||
      error "Latest PPD deploy job for $APP is not successful (status=$job_status conclusion=$job_conclusion)"

    RUN_ID="$candidate_run_id"
    RUN_ATTEMPT="$candidate_attempt"
    LATEST_RUN_FOUND=true
    break
  done < "$TEMP_DIR/runs-page.jsonl"

  [[ "$LATEST_RUN_FOUND" == "true" ]] && break
  ((RUNS_PAGE_COUNT < PAGE_SIZE)) && break
  RUNS_PAGE=$((RUNS_PAGE + 1))
done

[[ "$LATEST_RUN_FOUND" == "true" ]] ||
  error "Could not reliably identify a PPD deploy run for $APP"

ARTIFACT_NAME="smoke-${APP}-ppd-${RUN_ID}-${RUN_ATTEMPT}"
ARTIFACTS_ENDPOINT="repos/$GITHUB_REPOSITORY/actions/runs/$RUN_ID/artifacts"
fetch_all_api_records "$ARTIFACTS_ENDPOINT" "artifacts" "$TEMP_DIR/artifacts.jsonl"

jq -s --arg expected_name "$ARTIFACT_NAME" \
  '[.[] | select(.name == $expected_name)]' \
  "$TEMP_DIR/artifacts.jsonl" > "$TEMP_DIR/matching-artifacts.json" ||
  error "Could not parse artifacts for run $RUN_ID"

artifact_count="$(jq -r 'length' "$TEMP_DIR/matching-artifacts.json")"
[[ "$artifact_count" == "1" ]] ||
  error "Expected exactly one current smoke artifact; found $artifact_count"

artifact_record="$(jq -c '.[0]' "$TEMP_DIR/matching-artifacts.json")"
if ! jq -e --argjson expected_run_id "$RUN_ID" '
  (.id | type == "number" and . > 0 and floor == .)
  and .expired == false
  and (.size_in_bytes | type == "number" and . > 0)
  and (.workflow_run.id == $expected_run_id)
' <<< "$artifact_record" >/dev/null 2>&1; then
  error "Smoke artifact is expired, empty, or not associated with the selected deploy run"
fi

ARTIFACT_DIR="$TEMP_DIR/artifact"
mkdir -p "$ARTIFACT_DIR"
if ! gh run download "$RUN_ID" \
  --repo "$GITHUB_REPOSITORY" \
  --name "$ARTIFACT_NAME" \
  --dir "$ARTIFACT_DIR" >/dev/null 2>&1; then
  error "Could not download the current smoke artifact from run $RUN_ID"
fi

RESULT_FILE="$ARTIFACT_DIR/smoke-result.json"
[[ -f "$RESULT_FILE" && ! -L "$RESULT_FILE" ]] ||
  error "Downloaded smoke artifact does not contain smoke-result.json"
unexpected_file="$(find "$ARTIFACT_DIR" -mindepth 1 -maxdepth 1 ! -name smoke-result.json -print -quit)"
[[ -z "$unexpected_file" ]] || error "Downloaded smoke artifact contains unexpected files"

bash "$SCRIPT_DIR/verify-smoke-result.sh" \
  "$CONFIG_FILE" "$RESULT_FILE" "$RUN_ID" "$RUN_ATTEMPT"

printf 'Verified latest PPD smoke result for %s image %s run %s attempt %s\n' \
  "$APP" "$CONFIG_IMAGE" "$RUN_ID" "$RUN_ATTEMPT"
