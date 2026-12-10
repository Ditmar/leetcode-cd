#!/usr/bin/env bash
# update-ppd-image.sh — CD-008
#
# Updates `image` and `notes` and removes stale `imageDigest` from ppd.json.
# Used by .github/workflows/update-ppd.yml when an app repository asks for a
# new ppd image (repository_dispatch), and can be run locally the same way.
#
# Usage:
#   bash scripts/update-ppd-image.sh <app> <image> [notes]
#
# Rules:
#   - <app> must be an existing folder under apps/ with a ppd.json file.
#   - <image> must keep the Docker repository already used by that ppd.json
#     (an app can only move its own image to a new tag).
#   - <image> tag must follow the ppd policy of scripts/validate-pr-image.sh
#     (X.Y.Z or X.Y.Z-rc.N; never `latest`).
#   - prod.json is never read or written: only promote.yml changes prod.
#
# Output (stdout, key=value, ready for $GITHUB_OUTPUT):
#   changed=true|false
#   config_file=apps/<app>/ppd.json
#   previous_image=<image before the change>
#   image=<new image>
#
# Environment:
#   REPO_ROOT   Repository root (default: the parent folder of this script).
#   MAX_NOTES   Maximum length of notes (default: 300).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
MAX_NOTES="${MAX_NOTES:-300}"

log_error() {
  printf 'ERROR: %s\n' "$*" >&2
}

usage() {
  printf 'Usage: %s <app> <image> [notes]\n' "$0" >&2
}

# Collapse control characters (newlines, tabs, ...) into spaces, trim and cap
# the length, so a payload cannot inject extra lines into the JSON, the commit
# message or the PR body.
sanitize_notes() {
  local raw="$1"
  local clean
  clean="$(printf '%s' "$raw" | tr '[:cntrl:]' ' ' | tr -s ' ')"
  clean="${clean#"${clean%%[![:space:]]*}"}"
  clean="${clean%"${clean##*[![:space:]]}"}"
  printf '%s' "${clean:0:$MAX_NOTES}"
}

main() {
  if [[ $# -lt 2 || $# -gt 3 ]]; then
    usage
    return 2
  fi

  local app="$1"
  local image="$2"
  local notes_raw="${3:-}"

  if ! command -v jq >/dev/null 2>&1; then
    log_error "jq is required."
    return 2
  fi

  if [[ ! "$app" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    log_error "Invalid app name: '$app'."
    return 1
  fi

  local app_dir="$REPO_ROOT/apps/$app"
  local config_rel="apps/$app/ppd.json"
  local config="$REPO_ROOT/$config_rel"
  if [[ ! -d "$app_dir" || -L "$app_dir" ]]; then
    log_error "Unknown app: '$app' (no folder apps/$app)."
    return 1
  fi
  if [[ ! -f "$config" || -L "$config" ]]; then
    log_error "Missing ppd config: $config_rel."
    return 1
  fi

  if ! bash "$SCRIPT_DIR/validate-pr-image.sh" --format-only ppd "$image"; then
    log_error "Image '$image' is not valid for ppd."
    return 1
  fi

  local previous_image
  if ! previous_image="$(jq -er '.image | strings' "$config")"; then
    log_error "$config_rel has no valid image string."
    return 1
  fi

  local previous_repo="${previous_image%:*}"
  local new_repo="${image%:*}"
  if [[ "$new_repo" != "$previous_repo" ]]; then
    log_error "Image repository '$new_repo' does not match '$previous_repo' in $config_rel."
    return 1
  fi

  local notes
  notes="$(sanitize_notes "$notes_raw")"
  if [[ -z "$notes" ]]; then
    notes="Automatic ppd update to ${image##*:}"
  fi

  local changed=false
  if [[ "$image" != "$previous_image" ]]; then
    changed=true
    local tmp
    tmp="$(mktemp)"
    if ! jq --arg img "$image" --arg notes "$notes" \
      '.image = $img | .notes = $notes | del(.imageDigest)' "$config" > "$tmp"; then
      rm -f "$tmp"
      log_error "jq could not update $config_rel."
      return 1
    fi
    mv "$tmp" "$config"
  fi

  printf 'changed=%s\n' "$changed"
  printf 'config_file=%s\n' "$config_rel"
  printf 'previous_image=%s\n' "$previous_image"
  printf 'image=%s\n' "$image"
}

main "$@"
