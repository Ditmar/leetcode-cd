#!/usr/bin/env bash
set -Eeuo pipefail

API_URL="http://127.0.0.1:2000/api/v2"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <node-version> <python-version>"
  echo "Example: $0 18.15.0 3.11.3"
  exit 1
fi

NODE_VERSION="$1"
PYTHON_VERSION="$2"

for version in "$NODE_VERSION" "$PYTHON_VERSION"; do
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    fail "Use an explicit three-part runtime version."
done

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 ||
    fail "$tool is required."
done

echo "Checking local Piston API..."

curl --fail --silent --show-error \
  --max-time 10 \
  "$API_URL/packages" > /dev/null ||
  fail "Piston is not available on localhost."

install_runtime() {
  local language="$1"
  local version="$2"
  local catalog
  local payload

  echo "Checking $language $version..."

  catalog="$(curl --fail --silent --show-error \
    --max-time 15 "$API_URL/packages")"

  jq -e \
    --arg lang "$language" \
    --arg ver "$version" \
    'any(.[]; .language == $lang and .language_version == $ver)' \
    <<< "$catalog" >/dev/null ||
    fail "$language $version is not available in the package catalog."

  if jq -e \
    --arg lang "$language" \
    --arg ver "$version" \
    'any(.[];
      .language == $lang and
      .language_version == $ver and
      .installed == true
    )' <<< "$catalog" >/dev/null; then
    echo "$language $version is already installed."
    return
  fi

  echo "Installing $language $version..."

  payload="$(jq -n \
    --arg language "$language" \
    --arg version "$version" \
    '{language: $language, version: $version}')"

  curl --fail --silent --show-error \
    --max-time 600 \
    -X POST \
    -H "Content-Type: application/json" \
    --data "$payload" \
    "$API_URL/packages" > /dev/null ||
    fail "Failed to install $language $version."

  catalog="$(curl --fail --silent --show-error \
    "$API_URL/packages")"

  jq -e \
    --arg lang "$language" \
    --arg ver "$version" \
    'any(.[];
      .language == $lang and
      .language_version == $ver and
      .installed == true
    )' <<< "$catalog" >/dev/null ||
    fail "Installation could not be verified."

  echo "$language $version installed successfully."
}

install_runtime "node" "$NODE_VERSION"
install_runtime "python" "$PYTHON_VERSION"

echo "Installed runtimes:"
curl --fail --silent --show-error \
  "$API_URL/runtimes" | jq .