#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/run-smoke-tests-and-record.sh"
WORK="$(mktemp -d)"
CONFIG="$ROOT/apps/api-leetcode/ppd.json"
readonly ROOT SCRIPT WORK CONFIG
trap 'rm -rf "$WORK"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
}

command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v bash >/dev/null 2>&1 || fail "bash is required"

mkdir -p "$WORK/bin"
cat > "$WORK/bin/timeout" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$@" > "$MOCK_TIMEOUT_ARGS"
[[ "$#" -eq 6 ]] || exit 90
[[ "$1" == "--signal=TERM" ]] || exit 90
[[ "$2" == "--kill-after=2s" ]] || exit 90
[[ "$3" == "105s" ]] || exit 90
[[ "$4" == "bash" ]] || exit 90
[[ "$5" == "$EXPECTED_SMOKE_SCRIPT" ]] || exit 90
[[ "$6" == "$EXPECTED_CONFIG" ]] || exit 90
exit "$MOCK_SMOKE_EXIT"
EOF
chmod +x "$WORK/bin/timeout"

run_case() {
  local name="$1"
  local mock_exit="$2"
  local expected_exit="$3"
  local expected_status="$4"
  local result="$WORK/$name.json"
  local output
  local actual_exit

  if output=$(
    PATH="$WORK/bin:$PATH" \
    MOCK_TIMEOUT_ARGS="$WORK/$name.timeout-args" \
    MOCK_SMOKE_EXIT="$mock_exit" \
    EXPECTED_SMOKE_SCRIPT="$ROOT/scripts/smoke-tests.sh" \
    EXPECTED_CONFIG="$CONFIG" \
    GITHUB_RUN_ID=98765 \
    GITHUB_RUN_ATTEMPT=3 \
      bash "$SCRIPT" "$CONFIG" "$result" 2>&1
  ); then
    actual_exit=0
  else
    actual_exit=$?
  fi

  [[ "$actual_exit" == "$expected_exit" ]] ||
    fail "$name returned $actual_exit; expected $expected_exit: $output"
  if [[ "$expected_status" == "BLOCKED" ]]; then
    [[ "$output" == *"::warning::Smoke tests BLOCKED;"* ]] ||
      fail "$name did not emit a GitHub Actions warning: $output"
  fi
  [[ -f "$result" ]] || fail "$name did not write its result JSON"
  jq -e \
    --arg status "$expected_status" \
    --arg app "api-leetcode" \
    --arg image "$(jq -r '.image' "$CONFIG")" '
      .status == $status
      and .app == $app
      and .environment == "ppd"
      and .image == $image
      and .runId == "98765"
      and .runAttempt == "3"
      and (.timestamp | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    ' "$result" >/dev/null || fail "$name wrote incorrect result JSON"

  pass "$name records $expected_status and propagates exit $expected_exit"
}

run_case passed 0 0 PASSED
run_case failed 1 1 FAILED
run_case blocked 2 0 BLOCKED
run_case timeout 124 1 FAILED
pass "timeout mock checks 105s plus 2s kill-after configuration; it does not measure elapsed time"
run_case unexpected 99 1 FAILED
run_case not_started 127 1 FAILED

for missing_metadata in run-id run-attempt; do
  if [[ "$missing_metadata" == "run-id" ]]; then
    metadata_env=(env -u GITHUB_RUN_ID -u GITHUB_RUN_ATTEMPT)
  else
    metadata_env=(env -u GITHUB_RUN_ATTEMPT GITHUB_RUN_ID=98765)
  fi

  if output=$(
    "${metadata_env[@]}" \
      PATH="$WORK/bin:$PATH" \
      MOCK_TIMEOUT_ARGS="$WORK/no-$missing_metadata.timeout-args" \
      MOCK_SMOKE_EXIT=0 \
      EXPECTED_SMOKE_SCRIPT="$ROOT/scripts/smoke-tests.sh" \
      EXPECTED_CONFIG="$CONFIG" \
        bash "$SCRIPT" "$CONFIG" "$WORK/no-$missing_metadata.json" 2>&1
  ); then
    fail "result creation without $missing_metadata unexpectedly succeeded"
  fi
  [[ ! -e "$WORK/no-$missing_metadata.json" ]] ||
    fail "missing $missing_metadata produced a result"
  [[ ! -e "$WORK/no-$missing_metadata.timeout-args" ]] ||
    fail "smoke tests ran without required $missing_metadata metadata"
done
pass "missing run metadata prevents smoke execution and false PASSED results"

WORKFLOW="$ROOT/.github/workflows/deploy.yml"
smoke_step="$(awk '
  /^      - name: Run smoke tests$/ { capture=1 }
  capture && /^      - name: / && !/Run smoke tests/ { exit }
  capture { print }
' "$WORKFLOW")"
[[ "$smoke_step" == *'bash scripts/run-smoke-tests-and-record.sh "$CONFIG_FILE" "$RUNNER_TEMP/smoke-result.json"'* ]] ||
  fail "Run smoke tests does not execute the result-recording wrapper"
[[ "$smoke_step" == *'CONFIG_FILE: ${{ matrix.config_file }}'* ]] ||
  fail "smoke tests do not receive the current matrix configuration"
[[ "$smoke_step" == *"SMOKE_TEST_AUTOMATION_TOKEN: \${{ matrix.app == 'api-leetcode' && matrix.environment == 'ppd' && secrets.SMOKE_TEST_AUTOMATION_TOKEN || '' }}"* ]] ||
  fail "smoke tests do not receive the API automation secret only for API PPD"
[[ "$smoke_step" == *"SMOKE_DIAGNOSTICS_TOKEN: \${{ matrix.app == 'leetcode-spa' && matrix.environment == 'ppd' && secrets.SMOKE_DIAGNOSTICS_TOKEN || '' }}"* ]] ||
  fail "smoke tests do not receive the SPA diagnostics secret only for SPA PPD"
[[ "$smoke_step" == *"EXPECTED_SPA_VERSION: \${{ matrix.app == 'leetcode-spa' && matrix.environment == 'ppd' && steps.spa-image-version.outputs.version || '' }}"* ]] ||
  fail "smoke tests do not receive expected version metadata only for SPA PPD"

version_step="$(awk '
  /^      - name: Read expected SPA version from image metadata$/ { capture=1 }
  capture && /^      - name: / && !/Read expected SPA version from image metadata/ { exit }
  capture { print }
' "$WORKFLOW")"
[[ "$version_step" == *"if: matrix.app == 'leetcode-spa'"* ]] ||
  fail "SPA image metadata is not scoped to the SPA matrix entry"
[[ "$version_step" == *"matrix.environment == 'ppd'"* ]] ||
  fail "SPA image metadata is inspected for environments where the version check is skipped"
[[ "$version_step" == *'docker image inspect --format='*'org.opencontainers.image.version'* ]] ||
  fail "expected SPA version is not read from the exact Docker image label"
[[ "$version_step" == *'docker pull "$IMAGE"'* ]] ||
  fail "configured SPA image is not pulled before its label is inspected"

artifact_step="$(awk '
  /^      - name: Publish smoke result$/ { capture=1 }
  capture && /^      - name: / && !/Publish smoke result/ { exit }
  capture { print }
' "$WORKFLOW")"
[[ "$artifact_step" == *"if: always()"* ]] ||
  fail "artifact upload is not configured to run after smoke failure"
[[ "$artifact_step" == *"uses: actions/upload-artifact@v4"* ]] ||
  fail "smoke result is not uploaded as an artifact"
[[ "$artifact_step" == *'name: smoke-${{ matrix.app }}-${{ matrix.environment }}-${{ github.run_id }}-${{ github.run_attempt }}'* ]] ||
  fail "artifact name is not unique per app, environment, run, and attempt"
[[ "$artifact_step" == *'path: ${{ runner.temp }}/smoke-result.json'* ]] ||
  fail "artifact does not upload the generated smoke result"

metadata_step="$(awk '
  /^      - name: Update metadata in config file$/ { capture=1 }
  capture && /^      - name: / && !/Update metadata in config file/ { exit }
  capture { print }
' "$WORKFLOW")"
[[ "$metadata_step" == *"if: success()"* ]] ||
  fail "metadata updates are not gated on successful smoke tests and artifact upload"

deploy_line="$(grep -n '^      - name: Deploy to Railway$' "$WORKFLOW" | cut -d: -f1)"
version_line="$(grep -n '^      - name: Read expected SPA version from image metadata$' "$WORKFLOW" | cut -d: -f1)"
smoke_line="$(grep -n '^      - name: Run smoke tests$' "$WORKFLOW" | cut -d: -f1)"
artifact_line="$(grep -n '^      - name: Publish smoke result$' "$WORKFLOW" | cut -d: -f1)"
metadata_line="$(grep -n '^      - name: Update metadata in config file$' "$WORKFLOW" | cut -d: -f1)"
((version_line < deploy_line && deploy_line < smoke_line && smoke_line < artifact_line && artifact_line < metadata_line)) ||
  fail "image metadata, deploy, smoke, artifact, and metadata steps are not in the required order"
pass "workflow reads the image version, runs smoke, publishes results, then gates metadata updates"

printf 'All deploy smoke integration tests passed.\n'
