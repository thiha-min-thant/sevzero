#!/usr/bin/env bash
# Offline test suite for .github/scripts/factory-guard.sh.
# Creates an isolated temporary git repository and verifies builder, reviewer,
# and retro guard policies across uncommitted and committed changes.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
guard="$repo_root/.github/scripts/factory-guard.sh"

if [ ! -x "$guard" ]; then
  echo "FAIL: $guard is missing or not executable" >&2
  exit 1
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

failed=0
passed=0

new_repo() {
  local dir=$1
  rm -rf "$dir"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.name "Factory Guard Test"
  git -C "$dir" config user.email "guard-test@example.invalid"
  git -C "$dir" config commit.gpgsign false
  mkdir -p \
    "$dir/.github/workflows" \
    "$dir/internal/policy" \
    "$dir/scenarios/k8s/x/y/manifests/chaos-mesh" \
    "$dir/scenarios/k8s/_addons/cilium" \
    "$dir/scenarios/linux/process/foo" \
    "$dir/docs" \
    "$dir/cmd/sev" \
    "$dir/.claude/skills/new-k8s-scenario/references" \
    "$dir/.factory/prompts"
  printf 'initial\n' >"$dir/CLAUDE.md"
  printf 'initial\n' >"$dir/.github/workflows/ci.yml"
  printf 'initial\n' >"$dir/internal/policy/policy.go"
  printf 'initial\n' >"$dir/docs/scenarios.md"
  printf 'initial\n' >"$dir/cmd/sev/root.go"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m "initial commit"
}

assert_pass() {
  local name=$1
  local dir=$2
  shift 2
  local output
  if output=$(cd "$dir" && "$guard" "$@" 2>&1); then
    passed=$(( passed + 1 ))
    echo "PASS: $name"
  else
    failed=$(( failed + 1 ))
    echo "FAIL: $name (expected pass, got failure)" >&2
    echo "$output" >&2
  fi
}

assert_fail() {
  local name=$1
  local dir=$2
  shift 2
  local output
  if output=$(cd "$dir" && "$guard" "$@" 2>&1); then
    failed=$(( failed + 1 ))
    echo "FAIL: $name (expected failure, got pass)" >&2
  else
    passed=$(( passed + 1 ))
    echo "PASS: $name"
  fi
}

r="$tmp_dir/repo"

# --- Builder forbidden paths ---
for forbidden in \
  ".github/workflows/ci.yml" \
  "internal/policy/policy.go" \
  "scenarios/k8s/x/y/manifests/chaos-mesh/a.yaml" \
  "scenarios/k8s/_addons/cilium/10-cilium.yaml"
do
  new_repo "$r"
  mkdir -p "$r/$(dirname "$forbidden")"
  printf 'modified\n' >>"$r/$forbidden"
  assert_fail "builder rejects uncommitted $forbidden" "$r" builder

  git -C "$r" add -A
  git -C "$r" commit -q -m "touch $forbidden"
  assert_fail "builder rejects committed $forbidden against main~1" "$r" builder "HEAD~1"
done

# --- Builder allowed paths ---
new_repo "$r"
printf '#!/usr/bin/env bash\n' >"$r/scenarios/linux/process/foo/check.sh"
printf 'updated\n' >>"$r/docs/scenarios.md"
printf '# Cilium\n' >"$r/scenarios/k8s/_addons/cilium/README.md"
assert_pass "builder allows scenario check.sh, docs/scenarios.md, and addon README.md" "$r" builder

git -C "$r" add -A
git -C "$r" commit -q -m "allowed builder changes"
assert_pass "builder allows committed scenario and doc changes" "$r" builder "HEAD~1"

# --- Reviewer role ---
new_repo "$r"
assert_pass "reviewer passes on clean working tree" "$r" reviewer

printf 'edit\n' >>"$r/docs/scenarios.md"
assert_fail "reviewer rejects modified tracked file" "$r" reviewer

new_repo "$r"
printf 'untracked\n' >"$r/tmp-note.txt"
assert_fail "reviewer rejects untracked file" "$r" reviewer

# --- Retro forbidden paths ---
for forbidden in \
  "cmd/sev/root.go" \
  "scenarios/foo/bar/baz/check.sh" \
  ".github/CODEOWNERS"
do
  new_repo "$r"
  mkdir -p "$r/$(dirname "$forbidden")"
  printf 'modified\n' >>"$r/$forbidden"
  assert_fail "retro rejects uncommitted $forbidden" "$r" retro

  git -C "$r" add -A
  git -C "$r" commit -q -m "touch $forbidden"
  assert_fail "retro rejects committed $forbidden against HEAD~1" "$r" retro "HEAD~1"
done

# --- Retro allowed paths ---
new_repo "$r"
printf 'learned rule\n' >>"$r/CLAUDE.md"
printf 'shortcut\n' >"$r/.claude/skills/new-k8s-scenario/references/shortcuts.md"
printf '{"ok":true}\n' >"$r/.factory/metrics.jsonl"
printf '# retro\n' >"$r/.factory/prompts/retro.md"
assert_pass "retro allows CLAUDE.md, shortcuts.md, metrics.jsonl, prompts/*.md" "$r" retro

git -C "$r" add -A
git -C "$r" commit -q -m "allowed retro changes"
assert_pass "retro allows committed allowlist changes against HEAD~1" "$r" retro "HEAD~1"

# --- Retro rejects mixed allowed + forbidden ---
printf 'bad\n' >>"$r/cmd/sev/root.go"
assert_fail "retro rejects working-tree violation on top of clean commits" "$r" retro "HEAD~1"

echo "Summary: $passed passed, $failed failed"
if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
