#!/usr/bin/env bash
# read-image-metadata.sh — Lee el digest y las etiquetas OCI de una imagen en Docker Hub.
#
# Uso: ./read-image-metadata.sh <imagen:tag> [digest-conocido]
# Ejemplo: ./read-image-metadata.sh ditmar/leetcode-spa:0.12.0
#          ./read-image-metadata.sh ditmar/leetcode-spa:0.12.0 sha256:...
#
# Salida (stdout, JSON puro):
#   {
#     "image": "ditmar/leetcode-spa:0.12.0",
#     "imageDigest": "sha256:...",
#     "appCommitSha": "f8d3058...",
#     "appVersion": "0.12.0"
#   }
#
# Variables de entorno opcionales:
#   DOCKERHUB_USERNAME      — Usuario de Docker Hub (evita rate limit anónimo)
#   DOCKERHUB_TOKEN         — Token de Docker Hub (pasado solo vía curl -K)
#   DOCKERHUB_AUTH_URL      — Override de auth URL (para tests)
#   DOCKERHUB_REGISTRY_URL  — Override de registry URL (para tests)
#   CURL_BIN                — Override de binario curl (para tests)

set -euo pipefail

readonly ACCEPT_HEADER='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
readonly DIGEST_PATTERN='^sha256:[0-9a-f]{64}$'
readonly AUTH_URL="${DOCKERHUB_AUTH_URL:-https://auth.docker.io}"
readonly REGISTRY_URL="${DOCKERHUB_REGISTRY_URL:-https://registry-1.docker.io}"
readonly CURL_CMD="${CURL_BIN:-curl}"

log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

escape_curl_config_value() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

extract_header_value() {
  local header_file="$1"
  local header_name_lower="$2"
  local line
  local key
  local val

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
      *:*)
        key="$(printf '%s' "${line%%:*}" | tr '[:upper:]' '[:lower:]')"
        if [[ "$key" == "$header_name_lower" ]]; then
          val="${line#*:}"
          val="$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
          printf '%s\n' "$val"
        fi
        ;;
    esac
  done < "$header_file" | tail -n 1
}

if [[ $# -lt 1 || -z "${1:-}" ]]; then
  log_error "Uso: $0 <imagen:tag> [digest-conocido]"
  exit 1
fi

FULL_IMAGE="$1"
KNOWN_DIGEST="${2:-}"

for dep in jq "$CURL_CMD"; do
  if ! command -v "$dep" >/dev/null 2>&1; then
    log_error "Dependencia requerida no encontrada: $dep"
    exit 1
  fi
done

if [[ "$FULL_IMAGE" == *@* ]]; then
  log_error "La referencia de imagen debe usar tag (repo:tag), no '@': $FULL_IMAGE"
  exit 1
fi

if [[ "$FULL_IMAGE" != *:* ]]; then
  log_error "La imagen debe incluir un tag explícito (repo:tag): $FULL_IMAGE"
  exit 1
fi

IMAGE_REPO="${FULL_IMAGE%:*}"
IMAGE_TAG="${FULL_IMAGE##*:}"

if [[ -z "$IMAGE_REPO" || -z "$IMAGE_TAG" ]]; then
  log_error "Referencia de imagen inválida: $FULL_IMAGE"
  exit 1
fi

# Normalizar imágenes oficiales sin namespace (ej: nginx -> library/nginx)
if [[ "$IMAGE_REPO" != */* ]]; then
  REGISTRY_REPO="library/$IMAGE_REPO"
else
  REGISTRY_REPO="$IMAGE_REPO"
fi

if [[ -n "$KNOWN_DIGEST" && ! "$KNOWN_DIGEST" =~ $DIGEST_PATTERN ]]; then
  log_error "El digest proporcionado no tiene formato sha256:<64 hex>: $KNOWN_DIGEST"
  exit 1
fi

TEMP_DIR="$(mktemp -d)"
chmod 700 "$TEMP_DIR"
trap 'rm -rf "$TEMP_DIR"' EXIT

# ── Paso 1: Obtener token Bearer de Docker Hub Registry v2 ───────────────────
AUTH_CFG="$TEMP_DIR/auth.curl"
AUTH_BODY="$TEMP_DIR/auth.json"
: > "$AUTH_CFG"
chmod 600 "$AUTH_CFG"

if [[ -n "${DOCKERHUB_USERNAME:-}" && -n "${DOCKERHUB_TOKEN:-}" ]]; then
  ESCAPED_USER="$(escape_curl_config_value "${DOCKERHUB_USERNAME}:${DOCKERHUB_TOKEN}")"
  printf 'user = "%s"\n' "$ESCAPED_USER" > "$AUTH_CFG"
fi

AUTH_ENDPOINT="${AUTH_URL}/token?service=registry.docker.io&scope=repository:${REGISTRY_REPO}:pull"
AUTH_HTTP_CODE="$("$CURL_CMD" -sS --max-time 20 -K "$AUTH_CFG" -o "$AUTH_BODY" -w '%{http_code}' "$AUTH_ENDPOINT")" || {
  log_error "No se pudo contactar al servicio de autenticación de Docker Hub ($AUTH_URL)."
  exit 1
}

if [[ "$AUTH_HTTP_CODE" != "200" ]]; then
  log_error "Autenticación contra Docker Hub falló (HTTP $AUTH_HTTP_CODE) para $REGISTRY_REPO."
  exit 1
fi

BEARER_TOKEN="$(jq -r '.token // .access_token // empty' "$AUTH_BODY" 2>/dev/null || true)"
if [[ -z "$BEARER_TOKEN" ]]; then
  log_error "Docker Hub no devolvió un token válido para $REGISTRY_REPO."
  exit 1
fi

REG_CFG="$TEMP_DIR/registry.curl"
: > "$REG_CFG"
chmod 600 "$REG_CFG"
ESCAPED_TOKEN="$(escape_curl_config_value "$BEARER_TOKEN")"
printf 'header = "Authorization: Bearer %s"\n' "$ESCAPED_TOKEN" > "$REG_CFG"
printf 'header = "Accept: %s"\n' "$ACCEPT_HEADER" >> "$REG_CFG"

# ── Paso 2: Resolver imageDigest si no fue provisto por CD-005 ───────────────
IMAGE_DIGEST="$KNOWN_DIGEST"
if [[ -z "$IMAGE_DIGEST" ]]; then
  HEAD_HEADERS="$TEMP_DIR/head.headers"
  HEAD_HTTP_CODE="$("$CURL_CMD" -sS --max-time 20 -I -K "$REG_CFG" \
    -D "$HEAD_HEADERS" -o /dev/null -w '%{http_code}' \
    "${REGISTRY_URL}/v2/${REGISTRY_REPO}/manifests/${IMAGE_TAG}")" || {
    log_error "Error de red al consultar el manifest de $FULL_IMAGE."
    exit 1
  }

  if [[ "$HEAD_HTTP_CODE" != "200" ]]; then
    log_error "No se pudo resolver el manifest de $FULL_IMAGE en Docker Hub (HTTP $HEAD_HTTP_CODE)."
    exit 1
  fi

  RAW_DIGEST="$(extract_header_value "$HEAD_HEADERS" "docker-content-digest")"
  IMAGE_DIGEST="$(printf '%s' "$RAW_DIGEST" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "$IMAGE_DIGEST" =~ $DIGEST_PATTERN ]]; then
    log_error "Docker Hub no devolvió un Docker-Content-Digest válido para $FULL_IMAGE."
    exit 1
  fi
fi

# ── Paso 3: Leer manifest y config blob para extraer etiquetas OCI ───────────
APP_COMMIT_SHA=""
APP_VERSION=""

read_oci_labels() {
  local manifest_file="$TEMP_DIR/manifest.json"
  local child_manifest_file="$TEMP_DIR/child-manifest.json"
  local active_manifest="$manifest_file"
  local manifest_http
  local child_digest
  local child_http
  local config_digest
  local blob_headers="$TEMP_DIR/blob.headers"
  local blob_body="$TEMP_DIR/config.json"
  local blob_http
  local redirect_url
  local redirect_http

  manifest_http="$("$CURL_CMD" -sS --max-time 20 -K "$REG_CFG" \
    -o "$manifest_file" -w '%{http_code}' \
    "${REGISTRY_URL}/v2/${REGISTRY_REPO}/manifests/${IMAGE_DIGEST}")" || {
    log_warn "No se pudo descargar el manifest $IMAGE_DIGEST para leer etiquetas OCI."
    return 0
  }

  if [[ "$manifest_http" != "200" ]]; then
    log_warn "Docker Hub devolvió HTTP $manifest_http al leer el manifest $IMAGE_DIGEST; se omiten etiquetas OCI."
    return 0
  fi

  # Si es un OCI Image Index o Docker Manifest List, resolver el manifest linux/amd64
  if jq -e '(.manifests | type) == "array" and (.manifests | length) > 0' "$manifest_file" >/dev/null 2>&1; then
    child_digest="$(jq -r '
      (
        [ .manifests[]
          | select((.annotations["vnd.docker.reference.type"] // "") != "attestation-manifest")
          | select((.platform.os // "") == "linux" and (.platform.architecture // "") == "amd64")
        ][0].digest
      ) // (
        [ .manifests[]
          | select((.annotations["vnd.docker.reference.type"] // "") != "attestation-manifest")
          | select((.platform.os // "") != "unknown")
        ][0].digest
      ) // .manifests[0].digest // empty
    ' "$manifest_file" 2>/dev/null | tr -d '\r' | tr '[:upper:]' '[:lower:]')"

    if [[ ! "$child_digest" =~ $DIGEST_PATTERN ]]; then
      log_warn "No se encontró un manifest hijo válido en el índice de $FULL_IMAGE."
      return 0
    fi

    child_http="$("$CURL_CMD" -sS --max-time 20 -K "$REG_CFG" \
      -o "$child_manifest_file" -w '%{http_code}' \
      "${REGISTRY_URL}/v2/${REGISTRY_REPO}/manifests/${child_digest}")" || {
      log_warn "No se pudo descargar el manifest de plataforma $child_digest."
      return 0
    }

    if [[ "$child_http" != "200" ]]; then
      log_warn "Docker Hub devolvió HTTP $child_http al leer el manifest de plataforma $child_digest."
      return 0
    fi

    active_manifest="$child_manifest_file"
  fi

  config_digest="$(jq -r '.config.digest // empty' "$active_manifest" 2>/dev/null | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
  if [[ ! "$config_digest" =~ $DIGEST_PATTERN ]]; then
    log_warn "El manifest de $FULL_IMAGE no expone un config.digest válido."
    return 0
  fi

  # Descargar config blob sin enviar el Bearer token al CDN en caso de redirect
  blob_http="$("$CURL_CMD" -sS --max-time 20 -K "$REG_CFG" \
    -D "$blob_headers" -o "$blob_body" -w '%{http_code}' \
    "${REGISTRY_URL}/v2/${REGISTRY_REPO}/blobs/${config_digest}")" || {
    log_warn "No se pudo consultar el config blob $config_digest."
    return 0
  }

  case "$blob_http" in
    200)
      ;;
    301|302|303|307|308)
      redirect_url="$(extract_header_value "$blob_headers" "location")"
      if [[ -z "$redirect_url" ]]; then
        log_warn "Redirect HTTP $blob_http sin cabecera Location al leer $config_digest."
        return 0
      fi
      redirect_http="$("$CURL_CMD" -sS --max-time 20 -L --max-redirs 5 \
        -o "$blob_body" -w '%{http_code}' "$redirect_url")" || {
        log_warn "No se pudo descargar el config blob desde la URL de redirect."
        return 0
      }
      if [[ "$redirect_http" != "200" ]]; then
        log_warn "La descarga del config blob devolvió HTTP $redirect_http."
        return 0
      fi
      ;;
    *)
      log_warn "Docker Hub devolvió HTTP $blob_http al consultar el config blob $config_digest."
      return 0
      ;;
  esac

  APP_COMMIT_SHA="$(jq -r '
    if (.config.Labels | type) == "object" then
      .config.Labels["org.opencontainers.image.revision"] // ""
    else
      ""
    end
  ' "$blob_body" 2>/dev/null | tr -d '\r')"

  APP_VERSION="$(jq -r '
    if (.config.Labels | type) == "object" then
      .config.Labels["org.opencontainers.image.version"] // ""
    else
      ""
    end
  ' "$blob_body" 2>/dev/null | tr -d '\r')"
}

read_oci_labels

jq -n \
  --arg image "$FULL_IMAGE" \
  --arg imageDigest "$IMAGE_DIGEST" \
  --arg appCommitSha "$APP_COMMIT_SHA" \
  --arg appVersion "$APP_VERSION" \
  '{
    image: $image,
    imageDigest: $imageDigest,
    appCommitSha: $appCommitSha,
    appVersion: $appVersion
  }'
