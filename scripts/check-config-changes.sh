#!/usr/bin/env bash
set -euo pipefail

readonly BASE_SHA="${1:-}"
readonly MUTABLE_FIELDS='del(.image, .imageDigest, .notes, .deployedAt, .deployedBy, .commitSha)'

errors=0
temp_dir=""

error() {
  printf '%s: %s\n' "$1" "$2" >&2
  errors=$((errors + 1))
}

check_changed_config() {
  local file="$1"
  local base_file

  # Check whether the configuration existed in the base commit.
  if ! git ls-tree -r -z "$BASE_SHA" -- ":(literal)$file" > "$temp_dir/base-entry"; then
    error "$file" "could not inspect the base configuration in Git"
    return
  fi

  # Allow new configurations. Structural validation is handled
  # separately by validate-configs.sh.
  if [[ ! -s "$temp_dir/base-entry" ]]; then
    if [[ -f "$file" ]]; then
      return
    fi

    error "$file" "deployment configuration is missing"
    return
  fi

  # Existing configurations must not be deleted.
  if [[ ! -f "$file" ]]; then
    error "$file" "deleting an existing deployment configuration is not allowed"
    return
  fi

  # Read the original configuration from the base commit.
  base_file="${temp_dir}/base-config.json"

  if ! git show "${BASE_SHA}:${file}" > "$base_file"; then
    error "$file" "could not read the base configuration from Git"
    return
  fi

  # Compare both configurations, ignoring only approved mutable fields.
  if jq -e --slurp "
    (.[0] | $MUTABLE_FIELDS) as \$base
    | (.[1] | $MUTABLE_FIELDS) as \$current
    | \$base == \$current
      or (
        (.[0] | has(\"baseUrl\") | not)
        and (.[1].baseUrl == (.[1].healthUrl | capture(\"^(?<origin>https?://[^/]+)\").origin))
        and (\$base == (\$current | del(.baseUrl)))
      )
  " \
    "$base_file" "$file" >/dev/null; then
    return
  fi

  error "$file" "protected infrastructure fields changed; only image, imageDigest, notes, deployedAt, deployedBy, commitSha, and an initial baseUrl matching healthUrl may change"
}

main() {
  local file
  local changed_files

  # jq is required for JSON comparisons.
  if ! command -v jq >/dev/null 2>&1; then
    printf 'ERROR: jq is required to compare deployment configurations.\n' >&2
    return 2
  fi

  # Validate the base commit SHA.
  if [[ -z "$BASE_SHA" || ! "$BASE_SHA" =~ ^[0-9a-fA-F]{40}$ ]] ||
    ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
    printf 'ERROR: pass a fetched, valid base commit SHA as the first argument.\n' >&2
    return 2
  fi

  temp_dir="$(mktemp -d)"
  trap 'rm -rf "$temp_dir"' EXIT

  changed_files="${temp_dir}/changed-files"

  # Collect changed configuration paths.
  if ! git diff --name-only -z "$BASE_SHA" HEAD -- apps > "$changed_files"; then
    printf 'ERROR: git diff failed while collecting changed deployment configurations.\n' >&2
    return 2
  fi

  # Inspect each changed deployment configuration.
  while IFS= read -r -d '' file; do
    [[ "$file" == apps/*/*.json ]] || continue
    check_changed_config "$file"
  done < "$changed_files"

  if ((errors > 0)); then
    printf 'Protected configuration comparison failed with %d error(s).\n' "$errors" >&2
    return 1
  fi

  printf 'No unauthorized protected configuration changes detected.\n'
}

main "$@"
