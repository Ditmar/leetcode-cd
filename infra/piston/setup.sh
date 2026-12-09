#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
ENV_FILE="$SCRIPT_DIR/.env"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

command -v docker >/dev/null 2>&1 ||
  fail "Docker is not installed."

command -v curl >/dev/null 2>&1 ||
  fail "curl is not installed."

docker compose version >/dev/null 2>&1 ||
  fail "Docker Compose is not available."

docker info >/dev/null 2>&1 ||
  fail "Cannot access the Docker daemon."

[[ -f "$ENV_FILE" ]] ||
  fail "Create infra/piston/.env from .env.example."

# Piston requires unified cgroup v2.
[[ -f /sys/fs/cgroup/cgroup.controllers ]] ||
  fail "Piston requires cgroup v2."

# Read the approved image reference without executing .env content.
image_lines="$(grep -c '^PISTON_IMAGE=' "$ENV_FILE" || true)"

[[ "$image_lines" == "1" ]] ||
  fail "The .env file must define PISTON_IMAGE exactly once."

PISTON_IMAGE="$(sed -n 's/^PISTON_IMAGE=//p' "$ENV_FILE")"

[[ "$PISTON_IMAGE" =~ ^ghcr\.io/engineer-man/piston@sha256:[0-9a-f]{64}$ ]] ||
  fail "PISTON_IMAGE must reference the official image by SHA-256 digest."

echo "Validating Piston configuration..."
docker compose --env-file "$ENV_FILE" \
  -f "$COMPOSE_FILE" config --quiet

echo "Starting Piston..."
docker compose --env-file "$ENV_FILE" \
  -f "$COMPOSE_FILE" up -d

echo "Checking local Piston API..."

healthy=false

for ((attempt = 1; attempt <= 15; attempt++)); do
  echo "Checking Piston API (attempt $attempt/15)..."
  if curl --fail --silent --show-error \
    --max-time 3 \
    http://127.0.0.1:2000/api/v2/runtimes \
    >/dev/null 2>&1; then
    healthy=true
    break
  fi

  sleep 2
done

if [[ "$healthy" != "true" ]]; then
  docker compose --env-file "$ENV_FILE" \
    -f "$COMPOSE_FILE" logs --tail=50 piston
  fail "Piston did not become ready."
fi

echo "Piston API is responding locally."
echo "Runtime packages must still be installed."
echo "External access is not configured."