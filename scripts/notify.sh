#!/usr/bin/env bash
# notify.sh — Sends a deploy or rollback notification (CD-010) and writes the same
# information in the GitHub job summary.
#
# Usage: bash scripts/notify.sh <event>
#   event: deploy-success | deploy-failure | rollback-success | rollback-failure
#
# This script NEVER fails the pipeline: it always exits 0, even if the webhook is
# missing, invalid or down. A notification is a courtesy, not a deploy step.
#
# Environment (all optional):
#   NOTIFY_WEBHOOK_URL   Incoming webhook URL (workflows pass secrets.SLACK_WEBHOOK).
#                        If empty, no message is sent and only the job summary is written.
#                        Slack works as is. For Discord, add /slack to the end of the webhook URL.
#   APP_NAME             App name, e.g. api-leetcode
#   DEPLOY_ENVIRONMENT   ppd or prod
#   CONFIG_FILE          apps/<app>/<env>.json. Used to read the new image (if NEW_IMAGE is
#                        not set) and the previous one from git (push events only).
#   NEW_IMAGE, OLD_IMAGE Image after and before the change. Set OLD_IMAGE (even to an empty
#                        string) to skip the git lookup.
#   AUTO_ROLLBACK        Result of the automatic rollback, e.g. "TRIGGERED -> image:tag".
#   REASON               Reason of a rollback.
#   NOTIFY_ACTOR         Who started it. Default: GITHUB_ACTOR.
#   RUN_URL              Link to the workflow run. Default: built from GITHUB_* variables.
#   NOTIFY_TIMEOUT       Seconds for each webhook attempt. Default: 10.
#   NOTIFY_RETRY_DELAY   Seconds between attempts. Default: 2.
#
# The webhook URL is a secret: it is never printed, never put in the process
# arguments (it goes to curl through a private config file) and curl errors are hidden.

# No `set -e` on purpose: nothing here may stop the pipeline.
set -o pipefail

EVENT="${1:-}"

info() { printf '[INFO] notify: %s\n' "$*"; }
warn() { printf '[WARN] notify: %s\n' "$*" >&2; }

# One line, no control characters, no backticks (they would break code spans), limited length.
clean() {
  local value max="${2:-300}"
  value=$(printf '%s' "${1:-}" | tr '\r\n\t' '   ' | tr '`' "'" | tr -d '\001-\010\013\014\016-\037\177')
  printf '%s' "${value:0:$max}"
}

# Slack and Markdown treat & < > as special (<!channel> would ping everybody).
escape() {
  printf '%s' "${1:-}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# A value that comes from a person or from a file: clean it, then escape it.
safe() { escape "$(clean "$@")"; }

previous_image_from_git() {
  [[ "${GITHUB_EVENT_NAME:-}" == "push" && -n "${GITHUB_SHA:-}" && -n "${CONFIG_FILE:-}" ]] || return 0
  command -v git >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
  git show "${GITHUB_SHA}^1:${CONFIG_FILE}" 2>/dev/null | jq -r '.image // empty' 2>/dev/null
}

main() {
  local icon title

  case "$EVENT" in
    deploy-success)   icon=":white_check_mark:"; title="Deploy succeeded" ;;
    deploy-failure)   icon=":x:";                title="Deploy FAILED" ;;
    rollback-success) icon=":rewind:";           title="Rollback completed" ;;
    rollback-failure) icon=":x:";                title="Rollback FAILED" ;;
    *)
      warn "unknown event '$(clean "$EVENT" 40)'. Expected: deploy-success, deploy-failure, rollback-success or rollback-failure."
      return 0
      ;;
  esac

  # ── Collect the facts ──────────────────────────────────────────────────────
  local app environment actor new_image old_image auto_rollback reason run_url
  app=$(safe "${APP_NAME:-unknown}" 100)
  environment=$(safe "${DEPLOY_ENVIRONMENT:-unknown}" 50)
  actor=$(safe "${NOTIFY_ACTOR:-${GITHUB_ACTOR:-unknown}}" 100)
  # deploy-railway.sh writes "TRIGGERED -> image". Show a real arrow, so it does not need escaping.
  local raw_auto="${AUTO_ROLLBACK:-}"
  auto_rollback=$(safe "${raw_auto//->/→}" 200)
  reason=$(safe "${REASON:-}" 300)

  local raw_new="${NEW_IMAGE:-}"
  if [[ -z "$raw_new" && -n "${CONFIG_FILE:-}" && -f "${CONFIG_FILE:-}" ]] && command -v jq >/dev/null 2>&1; then
    raw_new=$(jq -r '.image // empty' "$CONFIG_FILE" 2>/dev/null)
  fi
  new_image=$(safe "$raw_new" 200)

  local raw_old
  if [[ -n "${OLD_IMAGE+x}" ]]; then
    raw_old="$OLD_IMAGE"
  else
    raw_old=$(previous_image_from_git)
  fi
  old_image=$(safe "$raw_old" 200)

  run_url="${RUN_URL:-}"
  if [[ -z "$run_url" && -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" && -n "${GITHUB_RUN_ID:-}" ]]; then
    run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  fi
  run_url=$(safe "$run_url" 300)

  # ── Build the message (plain text that Slack and Discord both show well) ───
  local heading="$icon $title: $app → $environment"
  if [[ "$EVENT" == "deploy-failure" && "$auto_rollback" == TRIGGERED* ]]; then
    heading="$icon $title, auto-rollback triggered: $app → $environment"
  fi

  local image_line=""
  if [[ -n "$old_image" && -n "$new_image" ]]; then
    image_line="Image: \`$old_image\` → \`$new_image\`"
  elif [[ -n "$new_image" ]]; then
    image_line="Image: \`$new_image\`"
  fi

  local text="$heading"
  [[ -n "$image_line" ]]    && text="$text"$'\n'"$image_line"
  text="$text"$'\n'"Started by: $actor"
  [[ -n "$auto_rollback" ]] && text="$text"$'\n'"Auto-rollback: $auto_rollback"
  [[ -n "$reason" ]]        && text="$text"$'\n'"Reason: $reason"
  [[ -n "$run_url" ]]       && text="$text"$'\n'"Run: $run_url"

  # ── Send it ────────────────────────────────────────────────────────────────
  local status
  status=$(send_webhook "$text")
  info "$status"

  # ── Job summary (always, even without a webhook) ───────────────────────────
  write_summary "$title" "$app" "$environment" "$old_image" "$new_image" "$actor" \
    "$auto_rollback" "$reason" "$run_url" "$status"
}

# Prints a short status word for the caller. Nothing else goes to stdout.
send_webhook() {
  local text="$1" url="${NOTIFY_WEBHOOK_URL:-}"

  if [[ -z "$url" ]]; then
    echo "skipped (no webhook configured)"
    return 0
  fi
  if [[ "$url" != https://* ]]; then
    warn "the webhook URL must start with https://. Message not sent."
    echo "skipped (webhook is not an https URL)"
    return 0
  fi
  if [[ "$url" =~ [[:space:]\"\\] ]]; then
    warn "the webhook URL has spaces, quotes or backslashes. Message not sent."
    echo "skipped (invalid webhook URL)"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    warn "curl and jq are required to send the message."
    echo "skipped (curl or jq missing)"
    return 0
  fi

  local work cfg payload code rc timeout delay
  timeout="${NOTIFY_TIMEOUT:-10}"
  delay="${NOTIFY_RETRY_DELAY:-2}"
  work=$(umask 077 && mktemp -d) || { warn "could not create a temporary directory."; echo "failed (no temporary directory)"; return 0; }
  cfg="$work/curl.cfg"
  payload="$work/payload.json"

  # The URL goes in a private config file, not in the process arguments.
  (umask 077 && printf 'url = "%s"\n' "$url" > "$cfg")
  if ! jq -nc --arg text "$text" '{text: $text}' > "$payload" 2>/dev/null; then
    rm -rf "$work"
    warn "could not build the message."
    echo "failed (could not build the message)"
    return 0
  fi

  # curl errors can contain the URL, so stderr is dropped. Only the exit code and the HTTP code are shown.
  # The answer goes to a file, not to /dev/null: with --retry, curl fails with exit 23 on a 5xx answer when
  # the output is /dev/null.
  code=$(curl -sS -o "$work/response.txt" -w '%{http_code}' \
    --proto '=https' \
    --max-time "$timeout" \
    --retry 2 --retry-delay "$delay" --retry-max-time $(( timeout * 3 + 5 )) \
    -K "$cfg" \
    -X POST -H 'Content-Type: application/json' \
    --data-binary "@$payload" 2>/dev/null)
  rc=$?
  rm -rf "$work"

  if [[ "$rc" -ne 0 ]]; then
    warn "the webhook could not be reached (curl exit $rc). The pipeline continues."
    echo "failed (curl exit $rc)"
  elif [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    echo "sent"
  else
    warn "the webhook answered HTTP $code. The pipeline continues."
    echo "failed (HTTP $code)"
  fi
  return 0
}

write_summary() {
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || return 0
  local title="$1" app="$2" environment="$3" old_image="$4" new_image="$5" actor="$6"
  local auto_rollback="$7" reason="$8" run_url="$9" status="${10}"

  # In a table cell a pipe would start a new column.
  cell() { printf '%s' "$1" | sed -e 's/|/\\|/g'; }

  {
    printf '### %s — `%s` (`%s`)\n\n' "$title" "$app" "$environment"
    printf '| Field | Value |\n| --- | --- |\n'
    printf '| App | `%s` |\n' "$(cell "$app")"
    printf '| Environment | `%s` |\n' "$(cell "$environment")"
    [[ -n "$old_image" ]]     && printf '| Previous image | `%s` |\n' "$(cell "$old_image")"
    [[ -n "$new_image" ]]     && printf '| Image | `%s` |\n' "$(cell "$new_image")"
    printf '| Started by | %s |\n' "$(cell "$actor")"
    [[ -n "$auto_rollback" ]] && printf '| Auto-rollback | %s |\n' "$(cell "$auto_rollback")"
    [[ -n "$reason" ]]        && printf '| Reason | %s |\n' "$(cell "$reason")"
    [[ -n "$run_url" ]]       && printf '| Run | %s |\n' "$(cell "$run_url")"
    printf '| Notification | %s |\n\n' "$(cell "$status")"
  } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null
  return 0
}

main
exit 0
