#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; }

new_repo() {
  local repo="$TEMP_DIR/$1"
  mkdir -p "$repo/apps/first-app" "$repo/apps/second-app"
  git -C "$repo" init -q
  git -C "$repo" config user.name "CD-017 tests"
  git -C "$repo" config user.email "cd017-tests@example.invalid"
  printf '%s\n' '{"app":"first-app","environment":"ppd"}' > "$repo/apps/first-app/ppd.json"
  git -C "$repo" add .
  git -C "$repo" commit -qm baseline
  printf '%s' "$repo"
}

run_detection() {
  local repo="$1" before="$2" sha="$3" output="$4"
  (cd "$repo" && GITHUB_OUTPUT="$output" GITHUB_BEFORE="$before" GITHUB_SHA="$sha" \
    EVENT_NAME=push bash "$ROOT/scripts/build-deploy-matrix.sh")
}

REPO=$(new_repo all-cases)
BASE=$(git -C "$REPO" rev-parse HEAD)

# The first of several commits changes a deployment file.
printf '%s\n' '{"app":"first-app","environment":"ppd","version":1}' > "$REPO/apps/first-app/ppd.json"
git -C "$REPO" add . && git -C "$REPO" commit -qm "first config change"
printf '%s\n' one > "$REPO/notes.txt"
git -C "$REPO" add . && git -C "$REPO" commit -qm "middle commit"
printf '%s\n' two > "$REPO/notes.txt"
git -C "$REPO" add . && git -C "$REPO" commit -qm "latest commit"
LATEST=$(git -C "$REPO" rev-parse HEAD)
OUT="$TEMP_DIR/many.out"
run_detection "$REPO" "$BASE" "$LATEST" "$OUT"
grep -Fq 'apps/first-app/ppd.json' "$OUT" || fail "did not include a file changed in the first commit"
pass "finds changes across multiple commits"

# Two apps changed in one push.
printf '%s\n' '{"app":"second-app","environment":"prod"}' > "$REPO/apps/second-app/prod.json"
git -C "$REPO" add . && git -C "$REPO" commit -qm "second app"
LATEST=$(git -C "$REPO" rev-parse HEAD)
OUT="$TEMP_DIR/two-apps.out"
run_detection "$REPO" "$BASE" "$LATEST" "$OUT"
grep -Fq 'apps/first-app/ppd.json' "$OUT" && grep -Fq 'apps/second-app/prod.json' "$OUT" ||
  fail "did not include both apps in one push"
pass "builds one matrix entry per changed app"

# Deleted files are filtered out and do not produce a matrix entry.
git -C "$REPO" rm -q apps/second-app/prod.json
git -C "$REPO" commit -qm "delete second app config"
LATEST=$(git -C "$REPO" rev-parse HEAD)
OUT="$TEMP_DIR/delete.out"
run_detection "$REPO" "$LATEST^" "$LATEST" "$OUT"
grep -Fq 'has-changes=false' "$OUT" || fail "a deleted file produced a deployment entry"
pass "ignores deleted files"

# The all-zero before value is handled as an empty tree.
OUT="$TEMP_DIR/initial.out"
run_detection "$REPO" 0000000000000000000000000000000000000000 "$LATEST" "$OUT"
grep -Fq 'matrix=' "$OUT" || fail "all-zero before value was not handled"
pass "handles the first push all-zero before value"

printf 'All CD-017 tests passed.\n'
