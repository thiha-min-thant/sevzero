#!/usr/bin/env bash
# Enforces file-modification boundaries for sevzero factory agents.
#
# Usage:
#   .github/scripts/factory-guard.sh <builder|reviewer|retro> [base-ref]
#
# Checks BOTH committed changes against base-ref (if given) AND all
# uncommitted (staged, unstaged, untracked) changes in the working tree.
# Exits 0 if clean, 1 on any violation, 2 on invalid invocation.
set -euo pipefail

usage() {
  echo "usage: $0 <builder|reviewer|retro> [base-ref]" >&2
}

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  usage
  exit 2
fi

role=$1
base_ref=${2:-}

case "$role" in
  builder|reviewer|retro) ;;
  *)
    echo "factory-guard: unknown role '$role'" >&2
    usage
    exit 2
    ;;
esac

# Collect all changed, staged, unstaged, and untracked paths relative to repo root.
collect_paths() {
  if [ -n "$base_ref" ]; then
    git -c core.quotepath=false diff --name-only --no-renames "${base_ref}...HEAD"
  fi
  git -c core.quotepath=false diff --cached --name-only --no-renames
  git -c core.quotepath=false diff --name-only --no-renames
  git -c core.quotepath=false ls-files --others --exclude-standard
}

is_always_forbidden() {
  local p=$1
  case "$p" in
    .github/*|internal/policy/*)
      return 0
      ;;
    manifests/chaos-mesh/*|*/manifests/chaos-mesh/*)
      return 0
      ;;
    scenarios/k8s/_addons/*)
      case "$p" in
        *.md) return 1 ;;
        *) return 0 ;;
      esac
      ;;
  esac
  return 1
}

is_retro_allowed() {
  local p=$1
  if [ "$p" = "CLAUDE.md" ] || [ "$p" = ".factory/metrics.jsonl" ]; then
    return 0
  fi
  if [[ "$p" =~ ^\.claude/skills/[^/]+/references/(shortcuts|check-patterns)\.md$ ]]; then
    return 0
  fi
  if [[ "$p" =~ ^\.factory/prompts/[^/]+\.md$ ]]; then
    return 0
  fi
  return 1
}

paths=()
while IFS= read -r line; do
  if [ -n "$line" ]; then
    paths+=("$line")
  fi
done < <(collect_paths | sort -u)

if [ "${#paths[@]}" -eq 0 ]; then
  exit 0
fi

violations=()
for p in "${paths[@]}"; do
  if is_always_forbidden "$p"; then
    violations+=("$p (forbidden path for all factory roles)")
    continue
  fi
  case "$role" in
    reviewer)
      violations+=("$p (reviewer role must not modify or create any repository files)")
      ;;
    retro)
      if ! is_retro_allowed "$p"; then
        violations+=("$p (outside retro role allowlist)")
      fi
      ;;
    builder)
      ;;
  esac
done

if [ "${#violations[@]}" -gt 0 ]; then
  echo "factory-guard: policy violation for role '$role':" >&2
  for v in "${violations[@]}"; do
    echo "  - $v" >&2
  done
  exit 1
fi

exit 0
