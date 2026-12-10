#!/usr/bin/env bash
# test-image-metadata.sh — Pruebas aisladas para scripts/read-image-metadata.sh (CD-013).
# Usa mocks locales de curl (sin red) cubriendo OCI index, manifest simple,
# redirect CDN sin fuga de Authorization, reuso de known_digest (CD-005),
# imágenes legacy sin labels y fallos fail-closed.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/read-image-metadata.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

pass() {
  printf 'PASS: %s\n' "$1"
  PASS=$((PASS + 1))
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  FAIL=$((FAIL + 1))
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected to contain: $needle)"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected NOT to contain: $needle)"
  fi
}

setup_mock_curl() {
  local target="$1"
  cat > "$target" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "$MOCK_ARGS_LOG"

url=""
cfg_file=""
body_file=""
headers_file=""
write_out=""
is_head="false"

args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
    -K|--config)
      i=$((i + 1))
      cfg_file="${args[$i]}"
      ;;
    -o|--output)
      i=$((i + 1))
      body_file="${args[$i]}"
      ;;
    -D|--dump-header)
      i=$((i + 1))
      headers_file="${args[$i]}"
      ;;
    -w|--write-out)
      i=$((i + 1))
      write_out="${args[$i]}"
      ;;
    -I|--head)
      is_head="true"
      ;;
    http://*|https://*)
      url="${args[$i]}"
      ;;
  esac
  i=$((i + 1))
done

cfg_content=""
if [[ -n "$cfg_file" && -f "$cfg_file" ]]; then
  cfg_content="$(cat "$cfg_file")"
  printf '=== %s ===\n%s\n' "$url" "$cfg_content" >> "$MOCK_CFG_LOG"
fi

emit_status() {
  if [[ "$write_out" == *'%{http_code}'* ]]; then
    printf '%s' "$1"
  fi
}

case "$url" in
  https://auth.mock.local/token\?*)
    status="${MOCK_AUTH_STATUS:-200}"
    if [[ -n "$body_file" ]]; then
      if [[ "$status" == "200" ]]; then
        printf '{"token":"mock-bearer-token-xyz"}\n' > "$body_file"
      else
        printf '{"errors":[{"code":"UNAUTHORIZED"}]}\n' > "$body_file"
      fi
    fi
    emit_status "$status"
    exit 0
    ;;
  https://registry.mock.local/v2/*/manifests/*)
    if [[ "$is_head" == "true" ]]; then
      printf 'HEAD %s\n' "$url" >> "$MOCK_HEAD_LOG"
      status="${MOCK_HEAD_STATUS:-200}"
      if [[ -n "$headers_file" ]]; then
        printf 'HTTP/1.1 %s OK\r\n' "$status" > "$headers_file"
        if [[ "$status" == "200" && -n "${MOCK_HEAD_DIGEST:-}" ]]; then
          printf 'Docker-Content-Digest: %s\r\n' "$MOCK_HEAD_DIGEST" >> "$headers_file"
        fi
      fi
      emit_status "$status"
      exit 0
    fi

    if [[ "$url" == *"/${MOCK_CHILD_DIGEST:-none}" ]]; then
      printf '%s\n' "$MOCK_CHILD_MANIFEST_JSON" > "$body_file"
      emit_status "${MOCK_CHILD_STATUS:-200}"
      exit 0
    fi

    printf '%s\n' "$MOCK_MANIFEST_JSON" > "$body_file"
    emit_status "${MOCK_MANIFEST_STATUS:-200}"
    exit 0
    ;;
  https://registry.mock.local/v2/*/blobs/*)
    status="${MOCK_BLOB_STATUS:-200}"
    if [[ -n "$headers_file" ]]; then
      printf 'HTTP/1.1 %s OK\r\n' "$status" > "$headers_file"
      if [[ "$status" == "307" ]]; then
        printf 'Location: https://cdn.mock.local/blob/config.json\r\n' >> "$headers_file"
      fi
    fi
    if [[ "$status" == "200" ]]; then
      printf '%s\n' "$MOCK_CONFIG_JSON" > "$body_file"
    else
      : > "$body_file"
    fi
    emit_status "$status"
    exit 0
    ;;
  https://cdn.mock.local/blob/*)
    printf 'CDN_CALL cfg=%s args=%s\n' "$cfg_content" "$*" >> "$MOCK_CDN_LOG"
    printf '%s\n' "$MOCK_CONFIG_JSON" > "$body_file"
    emit_status "${MOCK_CDN_STATUS:-200}"
    exit 0
    ;;
esac

printf 'Unexpected URL: %s\n' "$url" >&2
exit 99
EOF
  chmod +x "$target"
}

MOCK_CURL="$WORK/mock-curl"
setup_mock_curl "$MOCK_CURL"

INDEX_DIGEST="sha256:1111111111111111111111111111111111111111111111111111111111111111"
CHILD_DIGEST="sha256:2222222222222222222222222222222222222222222222222222222222222222"
CONFIG_DIGEST="sha256:3333333333333333333333333333333333333333333333333333333333333333"

# =============================================================================
# 1. OCI Image Index + redirect 307 a CDN (sin fugar Authorization) + credenciales via -K
# =============================================================================
c1="$WORK/c1"
mkdir -p "$c1"
: > "$c1/args.log"
: > "$c1/cfg.log"
: > "$c1/head.log"
: > "$c1/cdn.log"

OCI_INDEX_JSON="$(cat <<EOF
{
  "mediaType": "application/vnd.oci.image.index.v1+json",
  "manifests": [
    {
      "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "platform": {"os": "unknown", "architecture": "unknown"},
      "annotations": {"vnd.docker.reference.type": "attestation-manifest"}
    },
    {
      "digest": "$CHILD_DIGEST",
      "platform": {"os": "linux", "architecture": "amd64"}
    }
  ]
}
EOF
)"
CHILD_MANIFEST_JSON="{\"config\":{\"digest\":\"$CONFIG_DIGEST\"}}"
CONFIG_WITH_LABELS='{"config":{"Labels":{"org.opencontainers.image.revision":"f8d3058abcd1234","org.opencontainers.image.version":"0.12.0"}}}'

out=$(
  CURL_BIN="$MOCK_CURL" \
  DOCKERHUB_AUTH_URL="https://auth.mock.local" \
  DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  DOCKERHUB_USERNAME="ci-user" \
  DOCKERHUB_TOKEN="super-secret-dh-token" \
  MOCK_ARGS_LOG="$c1/args.log" \
  MOCK_CFG_LOG="$c1/cfg.log" \
  MOCK_HEAD_LOG="$c1/head.log" \
  MOCK_CDN_LOG="$c1/cdn.log" \
  MOCK_HEAD_DIGEST="$INDEX_DIGEST" \
  MOCK_MANIFEST_JSON="$OCI_INDEX_JSON" \
  MOCK_CHILD_DIGEST="$CHILD_DIGEST" \
  MOCK_CHILD_MANIFEST_JSON="$CHILD_MANIFEST_JSON" \
  MOCK_BLOB_STATUS="307" \
  MOCK_CONFIG_JSON="$CONFIG_WITH_LABELS" \
  bash "$SCRIPT" "ditmar/leetcode-spa:0.12.0"
)
rc=$?

assert_eq "$rc" "0" "OCI index with 307 redirect succeeds"
assert_eq "$(printf '%s\n' "$out" | jq -r '.imageDigest' | tr -d '\r')" "$INDEX_DIGEST" "Extracts index digest"
assert_eq "$(printf '%s\n' "$out" | jq -r '.appCommitSha' | tr -d '\r')" "f8d3058abcd1234" "Extracts org.opencontainers.image.revision"
assert_eq "$(printf '%s\n' "$out" | jq -r '.appVersion' | tr -d '\r')" "0.12.0" "Extracts org.opencontainers.image.version"
assert_not_contains "$(cat "$c1/args.log")" "super-secret-dh-token" "Docker Hub token is not leaked in curl argv"
assert_not_contains "$(cat "$c1/args.log")" "mock-bearer-token-xyz" "Registry Bearer token is not leaked in curl argv"
assert_contains "$(cat "$c1/cfg.log")" 'user = "ci-user:super-secret-dh-token"' "Docker Hub credentials are passed via curl -K"
assert_not_contains "$(cat "$c1/cdn.log")" "Authorization" "CDN redirect does not receive Registry Authorization header"

# =============================================================================
# 2. Manifest simple + reuso de known_digest (interoperabilidad con CD-005)
# =============================================================================
c2="$WORK/c2"
mkdir -p "$c2"
: > "$c2/args.log"
: > "$c2/cfg.log"
: > "$c2/head.log"
: > "$c2/cdn.log"

out=$(
  CURL_BIN="$MOCK_CURL" \
  DOCKERHUB_AUTH_URL="https://auth.mock.local" \
  DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c2/args.log" \
  MOCK_CFG_LOG="$c2/cfg.log" \
  MOCK_HEAD_LOG="$c2/head.log" \
  MOCK_CDN_LOG="$c2/cdn.log" \
  MOCK_MANIFEST_JSON="$CHILD_MANIFEST_JSON" \
  MOCK_BLOB_STATUS="200" \
  MOCK_CONFIG_JSON="$CONFIG_WITH_LABELS" \
  bash "$SCRIPT" "ditmar/api-leetcode:0.0.2" "$INDEX_DIGEST"
)
rc=$?

assert_eq "$rc" "0" "Known digest + single manifest succeeds"
assert_eq "$(printf '%s\n' "$out" | jq -r '.imageDigest' | tr -d '\r')" "$INDEX_DIGEST" "Preserves provided known_digest"
if [[ ! -s "$c2/head.log" ]]; then
  pass "Skips HEAD manifest request when known_digest is supplied (CD-005)"
else
  fail "Should skip HEAD request when known_digest is supplied"
fi

# =============================================================================
# 3. Imagen legacy con Labels: null no falla y devuelve digest válido + strings vacíos
# =============================================================================
c3="$WORK/c3"
mkdir -p "$c3"
: > "$c3/args.log"
: > "$c3/cfg.log"
: > "$c3/head.log"
: > "$c3/cdn.log"

out=$(
  CURL_BIN="$MOCK_CURL" \
  DOCKERHUB_AUTH_URL="https://auth.mock.local" \
  DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c3/args.log" \
  MOCK_CFG_LOG="$c3/cfg.log" \
  MOCK_HEAD_LOG="$c3/head.log" \
  MOCK_CDN_LOG="$c3/cdn.log" \
  MOCK_HEAD_DIGEST="$INDEX_DIGEST" \
  MOCK_MANIFEST_JSON="$CHILD_MANIFEST_JSON" \
  MOCK_BLOB_STATUS="200" \
  MOCK_CONFIG_JSON='{"config":{"Labels":null}}' \
  bash "$SCRIPT" "ditmar/api-leetcode:0.0.2"
)
rc=$?

assert_eq "$rc" "0" "Legacy image with null Labels succeeds"
assert_eq "$(printf '%s\n' "$out" | jq -r '.imageDigest' | tr -d '\r')" "$INDEX_DIGEST" "Legacy image still returns valid digest"
assert_eq "$(printf '%s\n' "$out" | jq -r '.appCommitSha' | tr -d '\r')" "" "Legacy image returns empty appCommitSha"
assert_eq "$(printf '%s\n' "$out" | jq -r '.appVersion' | tr -d '\r')" "" "Legacy image returns empty appVersion"

# =============================================================================
# 4. Imagen oficial sin namespace se normaliza a library/<repo>
# =============================================================================
c4="$WORK/c4"
mkdir -p "$c4"
: > "$c4/args.log"
: > "$c4/cfg.log"
: > "$c4/head.log"
: > "$c4/cdn.log"

out=$(
  CURL_BIN="$MOCK_CURL" \
  DOCKERHUB_AUTH_URL="https://auth.mock.local" \
  DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c4/args.log" \
  MOCK_CFG_LOG="$c4/cfg.log" \
  MOCK_HEAD_LOG="$c4/head.log" \
  MOCK_CDN_LOG="$c4/cdn.log" \
  MOCK_HEAD_DIGEST="$INDEX_DIGEST" \
  MOCK_MANIFEST_JSON="$CHILD_MANIFEST_JSON" \
  MOCK_BLOB_STATUS="200" \
  MOCK_CONFIG_JSON='{"config":{"Labels":{}}}' \
  bash "$SCRIPT" "nginx:1.25.0"
)
rc=$?

assert_eq "$rc" "0" "Official image without namespace succeeds"
assert_contains "$(cat "$c4/head.log")" "/v2/library/nginx/manifests/1.25.0" "Official image normalizes to library/<name>"

# =============================================================================
# 5. Casos fail-closed (formato inválido, auth 401, manifest 404, digest ausente)
# =============================================================================
if bash "$SCRIPT" "ditmar/api-leetcode" >/dev/null 2>&1; then
  fail "Image without tag should fail"
else
  pass "Image without tag is rejected"
fi

if bash "$SCRIPT" "ditmar/api-leetcode@$INDEX_DIGEST" >/dev/null 2>&1; then
  fail "Image with @digest should fail"
else
  pass "Image with @digest is rejected"
fi

if bash "$SCRIPT" "ditmar/api-leetcode:0.0.2" "not-a-digest" >/dev/null 2>&1; then
  fail "Invalid known_digest should fail"
else
  pass "Invalid known_digest is rejected"
fi

c5="$WORK/c5"
mkdir -p "$c5"
: > "$c5/args.log"
: > "$c5/cfg.log"
: > "$c5/head.log"
: > "$c5/cdn.log"

if CURL_BIN="$MOCK_CURL" DOCKERHUB_AUTH_URL="https://auth.mock.local" DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c5/args.log" MOCK_CFG_LOG="$c5/cfg.log" MOCK_HEAD_LOG="$c5/head.log" MOCK_CDN_LOG="$c5/cdn.log" \
  MOCK_AUTH_STATUS="401" bash "$SCRIPT" "ditmar/api-leetcode:0.0.2" >/dev/null 2>&1; then
  fail "Auth HTTP 401 should fail"
else
  pass "Auth HTTP 401 fails closed"
fi

if CURL_BIN="$MOCK_CURL" DOCKERHUB_AUTH_URL="https://auth.mock.local" DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c5/args.log" MOCK_CFG_LOG="$c5/cfg.log" MOCK_HEAD_LOG="$c5/head.log" MOCK_CDN_LOG="$c5/cdn.log" \
  MOCK_HEAD_STATUS="404" bash "$SCRIPT" "ditmar/api-leetcode:0.1.0" >/dev/null 2>&1; then
  fail "Manifest HTTP 404 should fail"
else
  pass "Manifest HTTP 404 fails closed"
fi

if CURL_BIN="$MOCK_CURL" DOCKERHUB_AUTH_URL="https://auth.mock.local" DOCKERHUB_REGISTRY_URL="https://registry.mock.local" \
  MOCK_ARGS_LOG="$c5/args.log" MOCK_CFG_LOG="$c5/cfg.log" MOCK_HEAD_LOG="$c5/head.log" MOCK_CDN_LOG="$c5/cdn.log" \
  MOCK_HEAD_STATUS="200" MOCK_HEAD_DIGEST="" bash "$SCRIPT" "ditmar/api-leetcode:0.0.2" >/dev/null 2>&1; then
  fail "Missing Docker-Content-Digest should fail"
else
  pass "Missing Docker-Content-Digest fails closed"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  exit 1
fi
exit 0
