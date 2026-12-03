#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT must be set}"

write_no_changes() {
  printf 'has-changes=false\nmatrix=[]\n' >> "$GITHUB_OUTPUT"
}

# Manual dispatch: build the matrix from the supplied inputs.
if [[ "${EVENT_NAME:-}" == "workflow_dispatch" ]]; then
  APP="${APP_NAME:-}"
  ENV="${TARGET_ENVIRONMENT:-}"
  if [[ ! "$APP" =~ ^[a-z0-9-]+$ ]]; then
    echo "Nombre de app inválido: $APP" >&2
    exit 1
  fi
  if [[ ! -d "apps/$APP" || -L "apps/$APP" ]]; then
    echo "Directorio de app no válido: apps/$APP" >&2
    exit 1
  fi
  case "$ENV" in
    ppd|prod) ;;
    *) echo "Ambiente inválido: $ENV" >&2; exit 1 ;;
  esac

  MATRIX=$(jq -cn --arg app "$APP" --arg env "$ENV" \
    --arg file "apps/$APP/$ENV.json" \
    '[{"app": $app, "environment": $env, "config_file": $file}]')
  printf 'matrix=%s\nhas-changes=true\n' "$MATRIX" >> "$GITHUB_OUTPUT"
  exit 0
fi

BEFORE="${GITHUB_BEFORE:-}"
SHA="${GITHUB_SHA:-HEAD}"
if [[ "$BEFORE" =~ ^0+$ || -z "$BEFORE" ]]; then
  # The all-zero before value is used for the first push to a branch.
  BEFORE=$(git hash-object -t tree /dev/null)
fi

CHANGED_FILES=$(git diff --name-only --diff-filter=AM "$BEFORE..$SHA" -- 'apps/**/*.json')
if [[ -z "$CHANGED_FILES" ]]; then
  write_no_changes
  exit 0
fi

# Validate every candidate before converting the complete list in one jq call.
while IFS= read -r file; do
  if [[ ! "$file" =~ ^apps/[a-z0-9-]+/(ppd|prod)\.json$ ]]; then
    echo "Ruta de configuración inválida: $file" >&2
    exit 1
  fi
  APP="${file#apps/}"
  APP="${APP%%/*}"
  if [[ ! -d "apps/$APP" || -L "apps/$APP" ]]; then
    echo "Directorio de app no válido: apps/$APP" >&2
    exit 1
  fi
done <<< "$CHANGED_FILES"

MATRIX=$(printf '%s\n' "$CHANGED_FILES" | jq -R -s '
  split("\n")
  | map(select(length > 0) | capture("^apps/(?<app>[a-z0-9-]+)/(?<env>ppd|prod)\\.json$")
    | {app: .app, environment: .env, config_file: .})
')
printf 'matrix=%s\nhas-changes=true\n' "$MATRIX" >> "$GITHUB_OUTPUT"
