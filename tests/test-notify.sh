#!/usr/bin/env bash
# test-notify.sh — Isolated tests for scripts/notify.sh (CD-010).
# Run: bash tests/test-notify.sh (needs Bash, jq and curl. The real-curl part also needs python3 and openssl,
# and is skipped without them.) No test calls a real service: curl is a mock, or a local HTTPS server.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/notify.sh"
WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0
FAIL=0
ALL_OUTPUT=""

pass() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

assert_contains() {
  if [[ "$1" == *"$2"* ]]; then pass "$3"; else fail "$3 (expected to contain: $2)"; fi
}
assert_not_contains() {
  if [[ "$1" != *"$2"* ]]; then pass "$3"; else fail "$3 (expected NOT to contain: $2)"; fi
}
assert_equals() {
  if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (expected: $2, got: $1)"; fi
}

SECRET_TOKEN="SECRETTOKEN123"
SECRET_URL="https://hooks.example.test/services/T000/B000/$SECRET_TOKEN"

# ── Mock curl: records its arguments, the private config file and the payload ────────────────────
mkdir -p "$WORK/bin"
cat > "$WORK/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG_DIR/argv.log"
cfg=""
payload=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -K) cfg="$2"; shift 2 ;;
    --data-binary) payload="${2#@}"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ -n "$cfg" ]]; then
  cp "$cfg" "$MOCK_LOG_DIR/cfg.copy"
  (stat -c '%a' "$cfg" 2>/dev/null || stat -f '%Lp' "$cfg") > "$MOCK_LOG_DIR/cfg.mode"
fi
[[ -n "$payload" ]] && cp "$payload" "$MOCK_LOG_DIR/payload.json"
printf '%s' "${MOCK_HTTP_CODE:-200}"
exit "${MOCK_CURL_EXIT:-0}"
MOCK
chmod +x "$WORK/bin/curl"

# run_case <name> [VAR=value ...] -- <event>
# Runs notify.sh in a clean environment. Sets OUT (stdout + stderr), RC and CASE (the case folder).
run_case() {
  CASE="$WORK/$1"
  mkdir -p "$CASE"
  shift
  local vars=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    vars+=("$1")
    shift
  done
  shift
  OUT=$(cd "$CASE" && env -i PATH="$WORK/bin:$PATH" HOME="$CASE" \
    MOCK_LOG_DIR="$CASE" GITHUB_STEP_SUMMARY="$CASE/summary.md" \
    ${vars[@]+"${vars[@]}"} bash "$SCRIPT" "$@" 2>&1)
  RC=$?
  ALL_OUTPUT="$ALL_OUTPUT
$OUT"
}

message() { jq -r '.text' "$CASE/payload.json" 2>/dev/null; }
summary() { cat "$CASE/summary.md" 2>/dev/null; }

COMMON=(APP_NAME=api-leetcode DEPLOY_ENVIRONMENT=prod GITHUB_ACTOR=jasel
  OLD_IMAGE=ditmar/api-leetcode:0.1.0 NEW_IMAGE=ditmar/api-leetcode:0.2.0
  RUN_URL=https://github.com/Ditmar/leetcode-cd/actions/runs/42)

bash -n "$SCRIPT" && pass "notify.sh has valid Bash syntax" || fail "notify.sh has a syntax error"

# =============================================================================
# 1. No webhook: no message, job summary still written, exit 0
# =============================================================================
run_case no_webhook "${COMMON[@]}" -- deploy-success
assert_equals "$RC" "0" "No webhook: the script exits 0"
[[ ! -e "$CASE/argv.log" ]] && pass "No webhook: curl is not called" || fail "No webhook: curl must not be called"
assert_contains "$OUT" "skipped (no webhook configured)" "No webhook: the log says it was skipped"
assert_contains "$(summary)" "| Notification | skipped (no webhook configured) |" "No webhook: the job summary says it was skipped"
assert_contains "$(summary)" "### Deploy succeeded — \`api-leetcode\` (\`prod\`)" "No webhook: the job summary has a title"

# =============================================================================
# 2. Deploy success with a webhook
# =============================================================================
run_case success "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" -- deploy-success
assert_equals "$RC" "0" "Success: the script exits 0"
text="$(message)"
assert_contains "$text" ":white_check_mark: Deploy succeeded: api-leetcode → prod" "Success: message has the event, app and environment"
assert_contains "$text" 'Image: `ditmar/api-leetcode:0.1.0` → `ditmar/api-leetcode:0.2.0`' "Success: message has the old and the new image"
assert_contains "$text" "Started by: jasel" "Success: message says who started it"
assert_contains "$text" "Run: https://github.com/Ditmar/leetcode-cd/actions/runs/42" "Success: message has the link to the run"
assert_not_contains "$text" "Auto-rollback" "Success: no auto-rollback line"
assert_equals "$(jq -r 'keys | join(",")' "$CASE/payload.json")" "text" "Success: the payload is a Slack-compatible {text} object"
assert_not_contains "$(cat "$CASE/argv.log")" "$SECRET_TOKEN" "Success: the webhook is not in the curl arguments"
assert_contains "$(cat "$CASE/cfg.copy")" "$SECRET_URL" "Success: the webhook goes to curl in a config file"
assert_equals "$(cat "$CASE/cfg.mode")" "600" "Success: the config file is private (600)"
assert_contains "$(cat "$CASE/argv.log")" "--proto =https" "Success: curl only speaks https"
assert_contains "$(cat "$CASE/argv.log")" "--max-time 10" "Success: curl has a time limit"
assert_contains "$(summary)" "| Notification | sent |" "Success: the job summary says it was sent"
assert_contains "$(summary)" '| Previous image | `ditmar/api-leetcode:0.1.0` |' "Success: the job summary has the previous image"
assert_contains "$(summary)" '| Image | `ditmar/api-leetcode:0.2.0` |' "Success: the job summary has the new image"
assert_contains "$(summary)" "| Run | https://github.com/Ditmar/leetcode-cd/actions/runs/42 |" "Success: the job summary has the run link"

# =============================================================================
# 3. Deploy failure (with and without auto-rollback)
# =============================================================================
run_case failure_rollback "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" \
  AUTO_ROLLBACK="TRIGGERED -> ditmar/api-leetcode:0.1.0" -- deploy-failure
text="$(message)"
assert_equals "$RC" "0" "Failure: the script exits 0"
assert_contains "$text" ":x: Deploy FAILED, auto-rollback triggered: api-leetcode → prod" "Failure with auto-rollback: the title says so"
assert_contains "$text" "Auto-rollback: TRIGGERED → ditmar/api-leetcode:0.1.0" "Failure with auto-rollback: the result is in the message"
assert_contains "$(summary)" "| Auto-rollback | TRIGGERED → ditmar/api-leetcode:0.1.0 |" "Failure with auto-rollback: the job summary has it too"

run_case failure_plain "${COMMON[@]}" DEPLOY_ENVIRONMENT=ppd NOTIFY_WEBHOOK_URL="$SECRET_URL" -- deploy-failure
text="$(message)"
assert_contains "$text" ":x: Deploy FAILED: api-leetcode → ppd" "Failure in ppd: the title says FAILED"
assert_not_contains "$text" "Auto-rollback" "Failure in ppd: no auto-rollback line"

run_case failure_failed_rollback "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" \
  AUTO_ROLLBACK="FAILED (ditmar/api-leetcode:0.1.0)" -- deploy-failure
assert_contains "$(message)" ":x: Deploy FAILED: api-leetcode → prod" "Failed auto-rollback: the title does not say it was triggered"
assert_contains "$(message)" "Auto-rollback: FAILED (ditmar/api-leetcode:0.1.0)" "Failed auto-rollback: the result is in the message"

# =============================================================================
# 4. Rollback workflow (success and failure)
# =============================================================================
run_case rollback_ok "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" \
  REASON="Login returns 500 after 0.2.0" OLD_IMAGE=ditmar/api-leetcode:0.2.0 NEW_IMAGE=ditmar/api-leetcode:0.1.0 -- rollback-success
text="$(message)"
assert_contains "$text" ":rewind: Rollback completed: api-leetcode → prod" "Rollback: the title says completed"
assert_contains "$text" 'Image: `ditmar/api-leetcode:0.2.0` → `ditmar/api-leetcode:0.1.0`' "Rollback: message has the image that was replaced and the restored one"
assert_contains "$text" "Reason: Login returns 500 after 0.2.0" "Rollback: message has the reason"

run_case rollback_fail "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" OLD_IMAGE= NEW_IMAGE= REASON="x" -- rollback-failure
text="$(message)"
assert_contains "$text" ":x: Rollback FAILED: api-leetcode → prod" "Rollback failure: the title says FAILED"
assert_not_contains "$text" "Image:" "Rollback failure before the images are known: no image line"

# =============================================================================
# 5. Untrusted text (rollback reason): no mentions, no new lines, no broken tables, limited length
# =============================================================================
run_case escaping "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" \
  REASON=$'<!channel> look & `rm -rf`\nsecond line | pipe' -- rollback-success
text="$(message)"
assert_not_contains "$text" "<!channel>" "Escaping: <!channel> can not ping a channel"
assert_contains "$text" "Reason: &lt;!channel&gt; look &amp; 'rm -rf' second line | pipe" "Escaping: special characters are escaped, the reason is on one line"
assert_contains "$(summary)" "| Reason | &lt;!channel&gt; look &amp; 'rm -rf' second line \\| pipe |" "Escaping: the job summary table does not break"

long_reason=$(printf 'a%.0s' $(seq 1 1000))
run_case long_reason "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" REASON="$long_reason" -- rollback-success
reason_line=$(message | grep '^Reason: ')
if [[ "${#reason_line}" -le 308 ]]; then
  pass "Long reason: it is cut to 300 characters"
else
  fail "Long reason: expected at most 308 characters in the line, got ${#reason_line}"
fi

# =============================================================================
# 6. The notification can never break the pipeline, and never shows the secret
# =============================================================================
run_case http_500 "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" MOCK_HTTP_CODE=500 -- deploy-failure
assert_equals "$RC" "0" "HTTP 500: the script still exits 0"
assert_contains "$OUT" "answered HTTP 500" "HTTP 500: the log explains what happened"
assert_contains "$(summary)" "| Notification | failed (HTTP 500) |" "HTTP 500: the job summary says it failed"

run_case curl_timeout "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" MOCK_HTTP_CODE=000 MOCK_CURL_EXIT=28 -- deploy-failure
assert_equals "$RC" "0" "curl timeout: the script still exits 0"
assert_contains "$OUT" "curl exit 28" "curl timeout: the log shows the curl exit code"

run_case http_url "${COMMON[@]}" NOTIFY_WEBHOOK_URL="http://hooks.example.test/x/$SECRET_TOKEN" -- deploy-success
assert_equals "$RC" "0" "http:// webhook: the script exits 0"
[[ ! -e "$CASE/argv.log" ]] && pass "http:// webhook: nothing is sent" || fail "http:// webhook: nothing must be sent"
assert_contains "$OUT" "must start with https://" "http:// webhook: the log explains why"

run_case bad_url "${COMMON[@]}" NOTIFY_WEBHOOK_URL="https://hooks.example.test/x\" --next $SECRET_TOKEN" -- deploy-success
assert_equals "$RC" "0" "Webhook with quotes or spaces: the script exits 0"
[[ ! -e "$CASE/argv.log" ]] && pass "Webhook with quotes or spaces: nothing is sent" || fail "Webhook with quotes or spaces: nothing must be sent"

run_case unknown_event "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" -- party-time
assert_equals "$RC" "0" "Unknown event: the script exits 0"
assert_contains "$OUT" "unknown event" "Unknown event: the log explains it"
[[ ! -e "$CASE/argv.log" ]] && pass "Unknown event: nothing is sent" || fail "Unknown event: nothing must be sent"

run_case no_event "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$SECRET_URL" --
assert_equals "$RC" "0" "No event: the script exits 0"

run_case bad_summary_path "${COMMON[@]}" GITHUB_STEP_SUMMARY=/nonexistent-folder/summary.md -- deploy-success
assert_equals "$RC" "0" "Job summary that can not be written: the script exits 0"

# =============================================================================
# 7. Facts from the config file, from git and from GitHub variables
# =============================================================================
GIT_DIR_CASE="$WORK/git_case"
mkdir -p "$GIT_DIR_CASE/apps/api-leetcode"
(
  cd "$GIT_DIR_CASE" || exit 1
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  git init -q .
  printf '{"image":"ditmar/api-leetcode:0.1.0"}\n' > apps/api-leetcode/prod.json
  git add -A
  git -c user.name=t -c user.email=t@example.test -c commit.gpgsign=false commit -qm one
  printf '{"image":"ditmar/api-leetcode:0.2.0"}\n' > apps/api-leetcode/prod.json
  git -c user.name=t -c user.email=t@example.test -c commit.gpgsign=false commit -qam two
)
GIT_SHA=$(git -C "$GIT_DIR_CASE" rev-parse HEAD)

run_from_repo() { # run_from_repo <name> [VAR=value ...] -- <event>   (runs inside the small git repository)
  local name="$1"
  shift
  local vars=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    vars+=("$1")
    shift
  done
  shift
  CASE="$WORK/$name"
  mkdir -p "$CASE"
  OUT=$(cd "$GIT_DIR_CASE" && env -i PATH="$WORK/bin:$PATH" HOME="$CASE" \
    MOCK_LOG_DIR="$CASE" GITHUB_STEP_SUMMARY="$CASE/summary.md" \
    APP_NAME=api-leetcode DEPLOY_ENVIRONMENT=prod GITHUB_ACTOR=jasel \
    NOTIFY_WEBHOOK_URL="$SECRET_URL" CONFIG_FILE=apps/api-leetcode/prod.json \
    ${vars[@]+"${vars[@]}"} bash "$SCRIPT" "$@" 2>&1)
  RC=$?
  ALL_OUTPUT="$ALL_OUTPUT
$OUT"
}

run_from_repo from_push GITHUB_EVENT_NAME=push GITHUB_SHA="$GIT_SHA" -- deploy-success
assert_contains "$(message)" 'Image: `ditmar/api-leetcode:0.1.0` → `ditmar/api-leetcode:0.2.0`' "Push event: old image from git, new image from the config file"

run_from_repo from_dispatch GITHUB_EVENT_NAME=workflow_dispatch GITHUB_SHA="$GIT_SHA" -- deploy-success
assert_contains "$(message)" 'Image: `ditmar/api-leetcode:0.2.0`' "Manual run: only the image from the config file"
assert_not_contains "$(message)" "0.1.0" "Manual run: no old image is invented"

run_from_repo old_image_empty GITHUB_EVENT_NAME=push GITHUB_SHA="$GIT_SHA" OLD_IMAGE= -- deploy-success
assert_not_contains "$(message)" "0.1.0" "OLD_IMAGE set but empty: git is not used"

run_from_repo bad_sha GITHUB_EVENT_NAME=push GITHUB_SHA=0000000000000000000000000000000000000000 -- deploy-success
assert_equals "$RC" "0" "Unknown commit: the script exits 0"
assert_contains "$(message)" 'Image: `ditmar/api-leetcode:0.2.0`' "Unknown commit: the message still has the new image"

run_case run_url_fallback APP_NAME=api-leetcode DEPLOY_ENVIRONMENT=ppd NOTIFY_WEBHOOK_URL="$SECRET_URL" \
  GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=Ditmar/leetcode-cd GITHUB_RUN_ID=777 GITHUB_ACTOR=jasel -- deploy-failure
assert_contains "$(message)" "Run: https://github.com/Ditmar/leetcode-cd/actions/runs/777" "The run link is built from the GitHub variables"

# =============================================================================
# 8. Real curl against a local HTTPS server (skipped if python3 or openssl are missing)
# =============================================================================
if command -v python3 >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  TLS="$WORK/tls"
  mkdir -p "$TLS"
  if openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TLS/key.pem" -out "$TLS/cert.pem" -days 1 \
    -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1; then
    cat > "$TLS/server.py" <<'PY'
import http.server, ssl, sys

port_file, log_file, code_file, cert, key = sys.argv[1:6]

class Handler(http.server.BaseHTTPRequestHandler):
    # Behave like a real webhook: HTTP/1.1, a Content-Length, and the connection closed after the answer.
    # Without a Content-Length the client has to wait for the end of the TLS connection, and how that end
    # looks (close_notify or not) depends on the machine, which made this test fail on GitHub's runners.
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(log_file, "ab") as f:
            f.write(self.path.encode() + b"\n" + self.headers.get("Content-Type", "").encode() + b"\n" + body + b"\n")
        code = int(open(code_file).read().strip() or 200)
        answer = b"ok"
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(answer)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(answer)
        self.wfile.flush()
        self.close_connection = True

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
    printf '200' > "$TLS/code"
    : > "$TLS/requests.log"
    python3 "$TLS/server.py" "$TLS/port" "$TLS/requests.log" "$TLS/code" "$TLS/cert.pem" "$TLS/key.pem" &
    SERVER_PID=$!
    for _ in $(seq 1 50); do
      [[ -s "$TLS/port" ]] && break
      sleep 0.1
    done

    if [[ -s "$TLS/port" ]]; then
      PORT=$(cat "$TLS/port")
      REAL_URL="https://127.0.0.1:$PORT/services/T000/B000/$SECRET_TOKEN"
      # The real curl, not the mock: PATH without the mock folder. The test certificate is trusted by CURL_CA_BUNDLE.
      real_curl_case() { # real_curl_case <name> <url> [VAR=value ...]
        local name="$1" url="$2"
        CASE="$WORK/$name"
        mkdir -p "$CASE"
        shift 2
        OUT=$(cd "$CASE" && env -i PATH="$PATH" HOME="$CASE" CURL_CA_BUNDLE="$TLS/cert.pem" \
          GITHUB_STEP_SUMMARY="$CASE/summary.md" "${COMMON[@]}" NOTIFY_WEBHOOK_URL="$url" \
          NOTIFY_RETRY_DELAY=0 NOTIFY_TIMEOUT=5 "$@" bash "$SCRIPT" deploy-failure 2>&1)
        RC=$?
        ALL_OUTPUT="$ALL_OUTPUT
$OUT"
        # Shows what the script reported, so a failure in another environment can be understood from the log.
        printf 'INFO: %s: exit %s, %s\n' "$name" "$RC" "$(summary | grep '| Notification |')"
      }

      real_curl_case real_ok "$REAL_URL"
      assert_equals "$RC" "0" "Real curl, HTTP 200: the script exits 0"
      assert_contains "$(summary)" "| Notification | sent |" "Real curl, HTTP 200: the message was sent"
      request_log=$(cat "$TLS/requests.log")
      assert_contains "$request_log" "/services/T000/B000/$SECRET_TOKEN" "Real curl: the server received the request on the webhook path"
      assert_contains "$request_log" "application/json" "Real curl: the content type is JSON"
      assert_equals "$(sed -n '3p' "$TLS/requests.log" | jq -r '.text | split("\n")[0]')" ":x: Deploy FAILED: api-leetcode → prod" "Real curl: the body is valid JSON with the message"

      printf '500' > "$TLS/code"
      requests_before=$(grep -c '^/services/' "$TLS/requests.log")
      real_curl_case real_500 "$REAL_URL"
      requests_after=$(grep -c '^/services/' "$TLS/requests.log")
      assert_equals "$RC" "0" "Real curl, HTTP 500: the script exits 0"
      assert_contains "$(summary)" "| Notification | failed (HTTP 500) |" "Real curl, HTTP 500: the failure is reported"
      if (( requests_after - requests_before >= 2 )); then
        pass "Real curl, HTTP 500: the message is tried again"
      else
        fail "Real curl, HTTP 500: expected a retry, requests sent: $(( requests_after - requests_before ))"
      fi

      real_curl_case real_closed "https://127.0.0.1:1/services/$SECRET_TOKEN"
      assert_equals "$RC" "0" "Real curl, closed port: the script exits 0"
      assert_contains "$(summary)" "| Notification | failed (curl exit " "Real curl, closed port: the failure is reported"
    else
      pass "SKIP: the local HTTPS server did not start, real curl tests skipped"
    fi
  else
    pass "SKIP: openssl could not create a test certificate, real curl tests skipped"
  fi
else
  pass "SKIP: python3, openssl or curl not found, real curl tests skipped"
fi

# =============================================================================
# 9. The workflows call the script (the wiring is the part a refactor breaks first)
# =============================================================================
DEPLOY_YML="$(cat "$ROOT/.github/workflows/deploy.yml")"
ROLLBACK_YML="$(cat "$ROOT/.github/workflows/rollback.yml")"
assert_contains "$DEPLOY_YML" "bash scripts/notify.sh deploy-success" "deploy.yml sends the success notification"
assert_contains "$DEPLOY_YML" "bash scripts/notify.sh deploy-failure" "deploy.yml sends the failure notification"
assert_contains "$DEPLOY_YML" 'AUTO_ROLLBACK: ${{ steps.deploy.outputs.auto_rollback }}' "deploy.yml passes the auto-rollback result to the notification"
assert_contains "$DEPLOY_YML" "id: deploy" "deploy.yml gives the deploy step the id the notification reads"
assert_contains "$DEPLOY_YML" 'NOTIFY_WEBHOOK_URL: ${{ secrets.SLACK_WEBHOOK }}' "deploy.yml reads the webhook from the SLACK_WEBHOOK secret"
assert_contains "$ROLLBACK_YML" "bash scripts/notify.sh rollback-success" "rollback.yml sends the success notification"
assert_contains "$ROLLBACK_YML" "bash scripts/notify.sh rollback-failure" "rollback.yml sends the failure notification"
assert_contains "$ROLLBACK_YML" 'NOTIFY_WEBHOOK_URL: ${{ secrets.SLACK_WEBHOOK }}' "rollback.yml reads the webhook from the SLACK_WEBHOOK secret"
assert_contains "$ROLLBACK_YML" 'REASON: ${{ inputs.reason }}' "rollback.yml passes the reason as an environment variable (never inside the script text)"
# Each workflow has three of these steps: the success message, the fallback checkout and the failure message.
if [[ "$(grep -c 'continue-on-error: true' "$ROOT/.github/workflows/deploy.yml")" == "3" && "$(grep -c 'continue-on-error: true' "$ROOT/.github/workflows/rollback.yml")" == "3" ]]; then
  pass "The notification steps and the fallback checkout can not fail the job (continue-on-error)"
else
  fail "Expected continue-on-error: true on the three notification steps of each workflow"
fi

# A failure before the checkout (for example the checkout itself failed) leaves no scripts/notify.sh in the workspace.
# Both workflows need an id on the main checkout and a fallback checkout that runs only in that case,
# placed before the failure message.
for wf in deploy rollback; do
  yml="$(cat "$ROOT/.github/workflows/$wf.yml")"
  assert_contains "$yml" "- id: checkout" "$wf.yml gives the main checkout an id"
  assert_contains "$yml" "if: failure() && steps.checkout.outcome != 'success'" "$wf.yml checks out the scripts only when the main checkout did not succeed"
  assert_contains "$yml" "sparse-checkout:" "$wf.yml fallback checkout gets only what the message needs"
  fallback_line=$(grep -n "Check out scripts for the failure notification" "$ROOT/.github/workflows/$wf.yml" | head -1 | cut -d: -f1)
  notify_line=$(grep -n "bash scripts/notify.sh $wf-failure" "$ROOT/.github/workflows/$wf.yml" | head -1 | cut -d: -f1)
  if [[ -n "$fallback_line" && -n "$notify_line" ]] && (( fallback_line < notify_line )); then
    pass "$wf.yml runs the fallback checkout before the failure message"
  else
    fail "$wf.yml: the fallback checkout must come before the failure message"
  fi
done
assert_contains "$ROLLBACK_YML" "id: deploy" "rollback.yml gives the deploy step the id the failure message reads"
assert_contains "$ROLLBACK_YML" 'AUTO_ROLLBACK: ${{ steps.deploy.outputs.auto_rollback }}' "rollback.yml passes the auto-rollback result to the failure message"

# =============================================================================
# The secret must not appear anywhere in the output of any case
# =============================================================================
assert_not_contains "$ALL_OUTPUT" "$SECRET_TOKEN" "No case prints the webhook secret"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  exit 1
fi
exit 0
