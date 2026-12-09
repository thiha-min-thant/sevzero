#!/usr/bin/env bash
# Fails if packaging/homebrew/sev.rb has an all-zero placeholder sha256 or a
# version older than the latest v* git tag.
set -euo pipefail

FORMULA="${1:-packaging/homebrew/sev.rb}"
ZERO_SHA="0000000000000000000000000000000000000000000000000000000000000000"

if [[ ! -f "$FORMULA" ]]; then
  printf 'FAIL: Homebrew formula not found at %s\n' "$FORMULA" >&2
  exit 1
fi

failed=0

if grep -F "$ZERO_SHA" "$FORMULA" >/dev/null; then
  printf 'FAIL: %s contains an all-zero placeholder sha256; run hack/render-homebrew-formula.sh\n' "$FORMULA" >&2
  failed=1
fi

formula_version="$(awk -F'"' '/^[[:space:]]*version[[:space:]]+"/ { print $2; exit }' "$FORMULA")"
if [[ -z "$formula_version" ]]; then
  printf 'FAIL: %s does not declare a version\n' "$FORMULA" >&2
  exit 1
fi

tags="$(git tag -l 'v*' --sort=-v:refname)"
latest_tag="${tags%%$'\n'*}"

version_lt() {
  awk -v a="$1" -v b="$2" '
    BEGIN {
      split(a, ap, "-")
      split(b, bp, "-")
      n1 = split(ap[1], av, ".")
      n2 = split(bp[1], bv, ".")
      n = (n1 > n2 ? n1 : n2)
      for (i = 1; i <= n; i++) {
        x = (i <= n1 ? av[i] + 0 : 0)
        y = (i <= n2 ? bv[i] + 0 : 0)
        if (x < y) exit 0
        if (x > y) exit 1
      }
      if (ap[2] != "" && bp[2] == "") exit 0
      if (ap[2] == "" && bp[2] != "") exit 1
      if (ap[2] < bp[2]) exit 0
      exit 1
    }
  '
}

if [[ -n "$latest_tag" ]]; then
  latest_version="${latest_tag#v}"
  if version_lt "$formula_version" "$latest_version"; then
    printf 'FAIL: %s version %s is older than latest tag %s; run hack/render-homebrew-formula.sh\n' \
      "$FORMULA" "$formula_version" "$latest_tag" >&2
    failed=1
  fi
fi

if [[ "$failed" -ne 0 ]]; then
  exit 1
fi

printf 'homebrew-formula: ok (%s, version %s)\n' "$FORMULA" "$formula_version"
