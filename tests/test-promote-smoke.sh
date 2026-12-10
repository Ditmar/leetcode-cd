#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-ppd-smoke-for-promotion.sh"
WORK="$(mktemp -d)"
FIXTURES="$WORK/fixtures"
MOCK_BIN="$WORK/bin"
CONFIG="$WORK/ppd.json"
IMAGE="ditmar/api-leetcode:1.2.3"
readonly ROOT SCRIPT WORK FIXTURES MOCK_BIN CONFIG IMAGE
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

mkdir -p "$FIXTURES" "$MOCK_BIN"
jq -n --arg image "$IMAGE" \
  '{app:"api-leetcode",environment:"ppd",image:$image}' > "$CONFIG"

cat > "$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

command_name="$1"
shift

if [[ "$command_name" == "api" ]]; then
  endpoint="$1"
  printf '%s\n' "$endpoint" >> "$MOCK_GH_REQUESTS"
  [[ "${MOCK_API_FAIL:-false}" != "true" ]] || exit 4
  path="${endpoint%%\?*}"

  if [[ "$path" == */actions/workflows/deploy.yml/runs ]]; then
    cat "$MOCK_RUNS_FILE"
  elif [[ "$path" =~ /actions/runs/([0-9]+)/attempts/([0-9]+)/jobs$ ]]; then
    file="$MOCK_FIXTURES/jobs-${BASH_REMATCH[1]}-${BASH_REMATCH[2]}.json"
    [[ -f "$file" ]] || printf '{"total_count":0,"jobs":[]}\n'
    [[ ! -f "$file" ]] || cat "$file"
  elif [[ "$path" =~ /actions/runs/([0-9]+)/artifacts$ ]]; then
    file="$MOCK_FIXTURES/artifacts-${BASH_REMATCH[1]}.json"
    [[ -f "$file" ]] || printf '{"total_count":0,"artifacts":[]}\n'
    [[ ! -f "$file" ]] || cat "$file"
  else
    printf 'unexpected API endpoint\n' >&2
    exit 2
  fi
elif [[ "$command_name" == "run" && "${1:-}" == "download" ]]; then
  shift
  run_id="$1"
  shift
  name=""
  destination=""
  while (($#)); do
    case "$1" in
      --repo)
        [[ "$2" == "$GITHUB_REPOSITORY" ]] || exit 3
        shift 2
        ;;
      --name)
        name="$2"
        shift 2
        ;;
      --dir)
        destination="$2"
        shift 2
        ;;
      *)
        exit 3
        ;;
    esac
  done
  [[ "${MOCK_DOWNLOAD_FAIL:-false}" != "true" ]] || exit 1
  [[ "$run_id" == "$MOCK_EXPECTED_RUN_ID" ]] || exit 3
  [[ "$name" == "$MOCK_EXPECTED_ARTIFACT" ]] || exit 3
  mkdir -p "$destination"
  [[ "${MOCK_DOWNLOAD_NO_FILE:-false}" == "true" ]] && exit 0
  cp "$MOCK_RESULT_FILE" "$destination/smoke-result.json"
else
  printf 'unexpected gh command\n' >&2
  exit 2
fi
EOF
chmod +x "$MOCK_BIN/gh"

write_run() {
  local output="$1"
  local run_id="$2"
  local attempt="$3"
  local branch="${4:-master}"
  local status="${5:-completed}"
  local conclusion="${6:-}"
  jq -n \
    --argjson id "$run_id" \
    --argjson attempt "$attempt" \
    --arg branch "$branch" \
    --arg status "$status" \
    --arg conclusion "$conclusion" \
    '{
      id:$id,
      run_attempt:$attempt,
      status:$status,
      conclusion:(if $conclusion != "" then $conclusion elif $status == "completed" then "success" else null end),
      head_branch:$branch,
      event:"workflow_dispatch",
      created_at:"2026-12-03T17:00:00Z"
    }' > "$output"
}

write_runs() {
  local output="$1"
  shift
  printf '{"total_count":%s,"workflow_runs":[%s]}\n' "$#" "$(IFS=,; printf '%s' "$*")" > "$output"
}

write_job() {
  local run_id="$1"
  local attempt="$2"
  local name="$3"
  local status="${4:-completed}"
  local conclusion="${5:-success}"
  jq -n \
    --arg name "$name" \
    --arg status "$status" \
    --arg conclusion "$conclusion" \
    '{total_count:1,jobs:[{id:10,name:$name,status:$status,conclusion:$conclusion}]}' \
    > "$FIXTURES/jobs-$run_id-$attempt.json"
}

write_artifact() {
  local run_id="$1"
  local attempt="$2"
  local expired="${3:-false}"
  local artifact_run_id="${4:-$run_id}"
  jq -n \
    --arg name "smoke-api-leetcode-ppd-$run_id-$attempt" \
    --argjson artifact_id 9001 \
    --argjson run_id "$artifact_run_id" \
    --argjson expired "$expired" \
    '{total_count:1,artifacts:[{
      id:$artifact_id,
      name:$name,
      expired:$expired,
      size_in_bytes:256,
      workflow_run:{id:$run_id}
    }]}' > "$FIXTURES/artifacts-$run_id.json"
}

write_result() {
  local file="$1"
  local status="${2:-PASSED}"
  local app="${3:-api-leetcode}"
  local environment="${4:-ppd}"
  local image="${5:-$IMAGE}"
  local run_id="${6:-1001}"
  local attempt="${7:-2}"
  jq -n \
    --arg status "$status" \
    --arg app "$app" \
    --arg environment "$environment" \
    --arg image "$image" \
    --arg run_id "$run_id" \
    --arg attempt "$attempt" \
    '{
      app:$app,
      environment:$environment,
      image:$image,
      status:$status,
      timestamp:"2026-12-03T17:00:00Z",
      runId:$run_id,
      runAttempt:$attempt
    }' > "$file"
}

setup_valid() {
  local run_id="${1:-1001}"
  local attempt="${2:-2}"
  write_run "$FIXTURES/run.json" "$run_id" "$attempt"
  write_runs "$FIXTURES/runs.json" "$(cat "$FIXTURES/run.json")"
  write_job "$run_id" "$attempt" "Deploy api-leetcode → ppd"
  write_artifact "$run_id" "$attempt"
  write_result "$FIXTURES/result.json" PASSED api-leetcode ppd "$IMAGE" "$run_id" "$attempt"
}

run_check() {
  local run_file="$1"
  local result_file="$2"
  local expected_run_id="${3:-1001}"
  local expected_attempt="${4:-2}"
  local api_fail="${5:-false}"
  local download_fail="${6:-false}"
  local no_file="${7:-false}"
  local expected_image="${8:-$IMAGE}"

  PATH="$MOCK_BIN:$PATH" \
    GH_TOKEN=mock-token \
    GITHUB_REPOSITORY=Ditmar/leetcode-cd \
    MOCK_FIXTURES="$FIXTURES" \
    MOCK_RUNS_FILE="$run_file" \
    MOCK_RESULT_FILE="$result_file" \
    MOCK_GH_REQUESTS="$WORK/gh-requests.log" \
    MOCK_EXPECTED_RUN_ID="$expected_run_id" \
    MOCK_EXPECTED_ARTIFACT="smoke-api-leetcode-ppd-$expected_run_id-$expected_attempt" \
    MOCK_API_FAIL="$api_fail" \
    MOCK_DOWNLOAD_FAIL="$download_fail" \
    MOCK_DOWNLOAD_NO_FILE="$no_file" \
    bash "$SCRIPT" "$CONFIG" "$expected_image"
}

expect_check_failure() {
  local description="$1"
  local expected="$2"
  shift 2
  local output

  if output=$(run_check "$@" 2>&1); then
    fail "$description unexpectedly succeeded"
  fi
  [[ "$output" == *"$expected"* ]] || fail "$description did not report '$expected': $output"
  pass "$description"
}

setup_valid
run_check "$FIXTURES/runs.json" "$FIXTURES/result.json" 1001 2 ||
  fail "trusted latest PPD smoke evidence was rejected"
pass "valid current PPD evidence is accepted using the API run and attempt"

for status in FAILED BLOCKED; do
  write_result "$FIXTURES/result-$status.json" "$status"
  expect_check_failure "$status result is rejected" "Smoke result status is not PASSED" \
    "$FIXTURES/runs.json" "$FIXTURES/result-$status.json"
done

write_result "$FIXTURES/result-other-image.json" PASSED api-leetcode ppd ditmar/api-leetcode:1.2.4
expect_check_failure "different image is rejected" "Smoke result image does not match PPD configuration" \
  "$FIXTURES/runs.json" "$FIXTURES/result-other-image.json"

write_result "$FIXTURES/result-other-app.json" PASSED leetcode-spa ppd "$IMAGE"
expect_check_failure "different application is rejected" "Smoke result application does not match PPD configuration" \
  "$FIXTURES/runs.json" "$FIXTURES/result-other-app.json"

write_result "$FIXTURES/result-other-environment.json" PASSED api-leetcode prod "$IMAGE"
expect_check_failure "non-PPD environment is rejected" "Smoke result environment is not ppd" \
  "$FIXTURES/runs.json" "$FIXTURES/result-other-environment.json"

write_result "$FIXTURES/result-other-run.json" PASSED api-leetcode ppd "$IMAGE" 9999 2
expect_check_failure "different result run ID is rejected" "Smoke result runId does not match expected run ID" \
  "$FIXTURES/runs.json" "$FIXTURES/result-other-run.json"

write_result "$FIXTURES/result-other-attempt.json" PASSED api-leetcode ppd "$IMAGE" 1001 3
expect_check_failure "different result attempt is rejected" "Smoke result runAttempt does not match expected run attempt" \
  "$FIXTURES/runs.json" "$FIXTURES/result-other-attempt.json"

write_result "$FIXTURES/result-invalid.json" PASSED
printf '{invalid json\n' > "$FIXTURES/result-invalid.json"
expect_check_failure "invalid artifact JSON is rejected" "Smoke result must contain exactly one valid JSON object" \
  "$FIXTURES/runs.json" "$FIXTURES/result-invalid.json"

jq -n '{total_count:0,artifacts:[]}' > "$FIXTURES/artifacts-1001.json"
expect_check_failure "missing artifact is rejected" "Expected exactly one current smoke artifact" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json"

write_artifact 1001 2 true
expect_check_failure "expired artifact is rejected" "Smoke artifact is expired" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json"

write_artifact 1001 2 false 9999
expect_check_failure "artifact from a different workflow run is rejected" "not associated with the selected deploy run" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json"

write_artifact 1001 2
expect_check_failure "artifact download failure is rejected" "Could not download the current smoke artifact" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json" 1001 2 false true
expect_check_failure "artifact without its result file is rejected" "does not contain smoke-result.json" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json" 1001 2 false false true

expect_check_failure "GitHub API permission failure is rejected" \
  "GitHub API request failed while reading" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json" 1001 2 true

write_job 1001 2 "Deploy api-leetcode → ppd" completed failure
expect_check_failure "latest failed PPD deployment invalidates older evidence" \
  "Latest PPD deploy job for api-leetcode is not successful" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json"

write_job 1001 2 "Deploy api-leetcode → ppd" in_progress
expect_check_failure "latest in-progress PPD deployment is rejected" \
  "Latest PPD deploy job for api-leetcode is not successful" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json"

write_job 1001 2 "Deploy api-leetcode → ppd"
write_run "$FIXTURES/newer-run.json" 1002 1 master completed
write_run "$FIXTURES/older-run.json" 1001 2 master completed
write_runs "$FIXTURES/runs-newer.json" \
  "$(cat "$FIXTURES/newer-run.json")" "$(cat "$FIXTURES/older-run.json")"
write_job 1002 1 "Deploy api-leetcode → ppd" completed failure
expect_check_failure "newer PPD deployment invalidates a prior passed result" \
  "Latest PPD deploy job for api-leetcode is not successful" \
  "$FIXTURES/runs-newer.json" "$FIXTURES/result.json" 1002 1

for unrelated_conclusion in success failure; do
  write_run "$FIXTURES/run-newer-unrelated.json" 1002 1 master completed "$unrelated_conclusion"
  write_runs "$FIXTURES/runs-newer-unrelated.json" \
    "$(cat "$FIXTURES/run-newer-unrelated.json")" "$(cat "$FIXTURES/older-run.json")"
  write_job 1002 1 "Deploy leetcode-spa → ppd" completed "$unrelated_conclusion"
  write_artifact 1001 2
  write_result "$FIXTURES/result.json" PASSED api-leetcode ppd "$IMAGE" 1001 2
  run_check "$FIXTURES/runs-newer-unrelated.json" "$FIXTURES/result.json" 1001 2 ||
    fail "newer unrelated $unrelated_conclusion run incorrectly hid the latest PPD result"
  pass "a completed unrelated $unrelated_conclusion run does not replace this app's PPD evidence"
done

write_run "$FIXTURES/run-newer-unidentifiable.json" 1002 1 master completed failure
write_runs "$FIXTURES/runs-newer-unidentifiable.json" \
  "$(cat "$FIXTURES/run-newer-unidentifiable.json")" \
  "$(cat "$FIXTURES/older-run.json")"
write_artifact 1001 2
write_result "$FIXTURES/result.json" PASSED api-leetcode ppd "$IMAGE" 1001 2
run_check "$FIXTURES/runs-newer-unidentifiable.json" "$FIXTURES/result.json" 1001 2 ||
  fail "completed unrelated failure without a matching job incorrectly blocked promotion"
pass "a completed failure with no matching job is ignored"

write_run "$FIXTURES/run-newer-in-progress.json" 1002 1 master in_progress
write_runs "$FIXTURES/runs-newer-in-progress.json" \
  "$(cat "$FIXTURES/run-newer-in-progress.json")" \
  "$(cat "$FIXTURES/older-run.json")"
expect_check_failure "in-progress run without an identifiable matrix target is rejected" \
  "is in_progress and its matrix target is not identifiable" \
  "$FIXTURES/runs-newer-in-progress.json" "$FIXTURES/result.json"

write_run "$FIXTURES/feature-run.json" 1003 1 feature/candidate completed
write_runs "$FIXTURES/runs-feature.json" "$(cat "$FIXTURES/feature-run.json")"
write_job 1003 1 "Deploy api-leetcode → ppd" completed success
expect_check_failure "PPD evidence from a non-master workflow ref is rejected" \
  "is not from master" \
  "$FIXTURES/runs-feature.json" "$FIXTURES/result.json" 1003 1

write_job 1003 1 "Deploy leetcode-spa → ppd"
expect_check_failure "unknown latest PPD deployment cannot be identified" \
  "Could not reliably identify a PPD deploy run" \
  "$FIXTURES/runs-feature.json" "$FIXTURES/result.json" 1003 1

expect_check_failure "PPD image changed after the source image was read" \
  "PPD image does not match the image selected for promotion" \
  "$FIXTURES/runs.json" "$FIXTURES/result.json" 1001 2 false false false \
  ditmar/api-leetcode:1.2.4

expect_failure "missing GitHub token is rejected" "GH_TOKEN is required" \
  env -u GH_TOKEN PATH="$MOCK_BIN:$PATH" GITHUB_REPOSITORY=Ditmar/leetcode-cd \
  bash "$SCRIPT" "$CONFIG" "$IMAGE"

expect_failure "unexpected run ID argument is rejected" "Usage:" \
  env PATH="$MOCK_BIN:$PATH" GH_TOKEN=mock-token GITHUB_REPOSITORY=Ditmar/leetcode-cd \
  bash "$SCRIPT" "$CONFIG" "$IMAGE" 1001

WORKFLOW="$ROOT/.github/workflows/promote.yml"
workflow_line() {
  local line
  line="$(grep -nF -- "$1" "$WORKFLOW" | cut -d: -f1)"
  [[ "$line" =~ ^[0-9]+$ ]] || fail "promotion workflow is missing '$1'"
  printf '%s\n' "$line"
}

source_line="$(workflow_line '- name: Read source image')"
verify_line="$(workflow_line '- name: Verify latest PPD smoke result')"
update_line="$(workflow_line '- name: Update target environment JSON')"
pr_line="$(workflow_line '- name: Create promotion branch and PR')"
if ! ((source_line < verify_line && verify_line < update_line && update_line < pr_line)); then
  fail "smoke evidence must be verified before the production JSON update and PR"
fi
grep -Fq 'actions: read' "$WORKFLOW" || fail "promotion workflow is missing actions: read"
grep -Fq 'ref: master' "$WORKFLOW" || fail "promotion workflow must check out master"
grep -Fq 'GITHUB_REF' "$WORKFLOW" || fail "promotion workflow must reject runs outside master"
grep -Fq 'CD014_REQUIRE_PPD_SMOKE: ${{ vars.CD014_REQUIRE_PPD_SMOKE }}' "$WORKFLOW" ||
  fail "promotion workflow does not read the opt-in repository variable"
grep -Fq "if: env.CD014_REQUIRE_PPD_SMOKE == 'true' && env.FROM_ENVIRONMENT == 'ppd'" "$WORKFLOW" ||
  fail "PPD evidence gate is not explicitly enabled by the repository variable"
grep -Fq "if: env.CD014_REQUIRE_PPD_SMOKE != 'true' || env.FROM_ENVIRONMENT != 'ppd'" "$WORKFLOW" ||
  fail "promotion workflow does not leave the gate disabled by default"
grep -Fq 'CD014_REQUIRE_PPD_SMOKE debe estar vacío, false o true.' "$WORKFLOW" ||
  fail "promotion workflow does not reject invalid opt-in values"
grep -Fq 'set the repository variable CD014_REQUIRE_PPD_SMOKE to true' "$WORKFLOW" ||
  fail "disabled gate does not explain how to opt in"
pass "workflow gates the JSON update and PR on PPD evidence verification"

# CD-016 compatibility: DEV-to-PPD must bypass the PPD gate.
verify_condition="$(grep -A 1 -F -- '- name: Verify latest PPD smoke result' "$WORKFLOW" | tail -n 1)"
skip_condition="$(grep -A 1 -F -- '- name: Skip PPD smoke promotion gate' "$WORKFLOW" | tail -n 1)"

[[ "$verify_condition" == "        if: env.CD014_REQUIRE_PPD_SMOKE == 'true' && env.FROM_ENVIRONMENT == 'ppd'" ]] ||
  fail "PPD gate must not run for DEV-to-PPD promotions"

[[ "$skip_condition" == "        if: env.CD014_REQUIRE_PPD_SMOKE != 'true' || env.FROM_ENVIRONMENT != 'ppd'" ]] ||
  fail "DEV-to-PPD promotions must skip the PPD gate"

pass "DEV-to-PPD skips the PPD gate even when the opt-in is enabled"

printf 'All promotion smoke-result tests passed.\n'
