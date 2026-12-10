#!/usr/bin/env bash
# Isolated tests for scripts/update-ppd-image.sh (CD-008).
# Each case runs against a temporary copy of the repo layout; the real
# apps/ files are never touched. Requires bash and jq.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# Builds a fresh fake repo with scripts/ and one app (my-app).
setup() {
  local dir="$WORK/repo-$1"
  mkdir -p "$dir/scripts" "$dir/apps/my-app"
  cp "$ROOT/scripts/update-ppd-image.sh" "$ROOT/scripts/validate-pr-image.sh" "$dir/scripts/"
  cat > "$dir/apps/my-app/ppd.json" <<'JSON'
{
  "app": "my-app",
  "environment": "ppd",
  "image": "owner/my-app:1.0.0",
  "railwayEnvironment": "ppd",
  "deployedAt": "2026-01-01T00:00:00Z",
  "deployedBy": "someone",
  "commitSha": "abc1234",
  "notes": "old notes"
}
JSON
  cat > "$dir/apps/my-app/prod.json" <<'JSON'
{
  "app": "my-app",
  "environment": "prod",
  "image": "owner/my-app:1.0.0",
  "notes": "prod notes"
}
JSON
  cp "$dir/apps/my-app/prod.json" "$dir/prod.before"
  printf '%s' "$dir"
}

run_update() {
  local dir="$1"
  shift
  bash "$dir/scripts/update-ppd-image.sh" "$@" 2>"$dir/stderr"
}

# 1. Valid update without a digest changes only image and notes.
dir="$(setup valid)"
cp "$dir/apps/my-app/ppd.json" "$dir/ppd.before"
if out="$(run_update "$dir" my-app owner/my-app:1.1.0 "release 1.1.0")" &&
  grep -qx 'changed=true' <<< "$out" &&
  grep -qx 'previous_image=owner/my-app:1.0.0' <<< "$out" &&
  grep -qx 'config_file=apps/my-app/ppd.json' <<< "$out"; then
  pass "valid update reports changed=true"
else
  fail "valid update reports changed=true ($(cat "$dir/stderr"))"
fi
if [[ "$(jq -r .image "$dir/apps/my-app/ppd.json")" == "owner/my-app:1.1.0" &&
  "$(jq -r .notes "$dir/apps/my-app/ppd.json")" == "release 1.1.0" ]] &&
  jq -e 'has("imageDigest") | not' "$dir/apps/my-app/ppd.json" >/dev/null; then
  pass "image and notes are written without adding a digest"
else
  fail "image and notes are written without adding a digest"
fi
if [[ "$(jq -S 'del(.image, .notes)' "$dir/ppd.before")" == "$(jq -S 'del(.image, .notes)' "$dir/apps/my-app/ppd.json")" ]]; then
  pass "other ppd fields are unchanged"
else
  fail "other ppd fields are unchanged"
fi
if cmp -s "$dir/prod.before" "$dir/apps/my-app/prod.json"; then
  pass "prod.json is never touched"
else
  fail "prod.json is never touched"
fi

# A new image removes the previous digest, preserving all other fields.
dir="$(setup digest)"
jq '.imageDigest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
  "$dir/apps/my-app/ppd.json" > "$dir/with-digest.json"
mv "$dir/with-digest.json" "$dir/apps/my-app/ppd.json"
cp "$dir/apps/my-app/ppd.json" "$dir/ppd.before"
if out="$(run_update "$dir" my-app owner/my-app:1.1.0 "release 1.1.0")" &&
  grep -qx 'changed=true' <<< "$out" &&
  jq -e '.image == "owner/my-app:1.1.0" and .notes == "release 1.1.0" and
         (has("imageDigest") | not)' "$dir/apps/my-app/ppd.json" >/dev/null; then
  pass "new image removes the previous imageDigest"
else
  fail "new image removes the previous imageDigest"
fi
if [[ "$(jq -S 'del(.image, .notes, .imageDigest)' "$dir/ppd.before")" == \
  "$(jq -S 'del(.image, .notes, .imageDigest)' "$dir/apps/my-app/ppd.json")" ]]; then
  pass "digest removal preserves all other ppd fields"
else
  fail "digest removal preserves all other ppd fields"
fi

# 2. Same image: no change, file identical, including any existing digest.
for digest in absent present; do
  dir="$(setup "same-$digest")"
  if [[ "$digest" == present ]]; then
    jq '.imageDigest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
      "$dir/apps/my-app/ppd.json" > "$dir/with-digest.json"
    mv "$dir/with-digest.json" "$dir/apps/my-app/ppd.json"
  fi
  cp "$dir/apps/my-app/ppd.json" "$dir/ppd.before"
  if out="$(run_update "$dir" my-app owner/my-app:1.0.0 "different notes")" &&
    grep -qx 'changed=false' <<< "$out" &&
    cmp -s "$dir/ppd.before" "$dir/apps/my-app/ppd.json"; then
    pass "same image is a no-op with digest $digest"
  else
    fail "same image is a no-op with digest $digest"
  fi
done

# 3. rc prerelease accepted in ppd (CD-009 ppd policy).
dir="$(setup rc)"
if run_update "$dir" my-app owner/my-app:1.1.0-rc.1 >/dev/null; then
  pass "rc prerelease accepted"
else
  fail "rc prerelease accepted ($(cat "$dir/stderr"))"
fi

# 4. Default notes when none are given.
dir="$(setup default-notes)"
if run_update "$dir" my-app owner/my-app:2.0.0 >/dev/null &&
  [[ "$(jq -r .notes "$dir/apps/my-app/ppd.json")" == "Automatic ppd update to 2.0.0" ]]; then
  pass "default notes"
else
  fail "default notes"
fi

# 5. Notes are sanitized (no newlines) and capped.
dir="$(setup sanitize)"
long="$(printf 'a%.0s' {1..400})"
if run_update "$dir" my-app owner/my-app:2.0.1 $'  line1\nline2\t\x01end  ' >/dev/null &&
  [[ "$(jq -r .notes "$dir/apps/my-app/ppd.json")" == "line1 line2 end" ]]; then
  pass "notes control characters collapsed"
else
  fail "notes control characters collapsed (got: $(jq -r .notes "$dir/apps/my-app/ppd.json"))"
fi
dir="$(setup cap)"
if run_update "$dir" my-app owner/my-app:2.0.1 "$long" >/dev/null &&
  [[ "$(jq -r '.notes | length' "$dir/apps/my-app/ppd.json")" == "300" ]]; then
  pass "notes capped at 300 characters"
else
  fail "notes capped at 300 characters"
fi

# 6. Rejections: the file must stay identical.
expect_reject() {
  local name="$1"
  shift
  local d
  d="$(setup "reject-$name")"
  cp "$d/apps/my-app/ppd.json" "$d/ppd.before"
  if run_update "$d" "$@" >/dev/null; then
    fail "rejects $name"
  elif ! cmp -s "$d/ppd.before" "$d/apps/my-app/ppd.json"; then
    fail "rejects $name (file was modified)"
  else
    pass "rejects $name"
  fi
}

expect_reject latest-tag my-app owner/my-app:latest
expect_reject missing-tag my-app owner/my-app
expect_reject non-semver my-app owner/my-app:v1.2
expect_reject beta-prerelease my-app owner/my-app:1.2.0-beta.1
expect_reject other-repository my-app attacker/my-app:1.2.0
expect_reject other-app-image my-app owner/other-app:1.2.0
expect_reject unknown-app other-app owner/other-app:1.2.0
expect_reject path-traversal ../apps owner/my-app:1.2.0
expect_reject uppercase-app My-App owner/my-app:1.2.0
expect_reject empty-app "" owner/my-app:1.2.0

# 7. Wrong usage exits 2.
dir="$(setup usage)"
run_update "$dir" my-app >/dev/null
if [[ $? -eq 2 ]]; then
  pass "missing image argument exits 2"
else
  fail "missing image argument exits 2"
fi

# 8. A symlinked app folder is rejected.
dir="$(setup symlink)"
if ln -s "$dir/apps/my-app" "$dir/apps/link-app" 2>/dev/null && [[ -L "$dir/apps/link-app" ]]; then
  if run_update "$dir" link-app owner/my-app:1.2.0 >/dev/null; then
    fail "rejects symlinked app folder"
  else
    pass "rejects symlinked app folder"
  fi
else
  echo "SKIP: symlinks not supported here"
fi

# Check production files in every case, including rejected and no-op updates.
for dir in "$WORK"/repo-*; do
  if ! cmp -s "$dir/prod.before" "$dir/apps/my-app/prod.json"; then
    fail "prod.json was modified in ${dir##*/}"
  fi
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ $FAIL -eq 0 ]]
