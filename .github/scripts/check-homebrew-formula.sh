#!/usr/bin/env bash
# Fails if packaging/homebrew/sev.rb has an all-zero placeholder sha256,
# mismatched release URL versions, or a version older than the latest v* git tag.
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

explicit_version="$(awk -F'"' '/^[[:space:]]*version[[:space:]]+"/ { print $2; exit }' "$FORMULA")"

url_versions="$(awk '
  /^[[:space:]]*url[[:space:]]+"https:\/\/.*\/releases\/download\/v[^#\/]+\// {
    sub(/.*\/releases\/download\/v/, "")
    sub(/\/.*/, "")
    print
  }
' "$FORMULA")"

url_version=""
if [[ -n "$url_versions" ]]; then
  unique_url_versions="$(printf '%s\n' "$url_versions" | sort -u)"
  url_version_count="$(printf '%s\n' "$unique_url_versions" | wc -l | tr -d ' ')"
  if [[ "$url_version_count" -gt 1 ]]; then
    printf 'FAIL: %s has mismatched versions across release URLs: %s\n' \
      "$FORMULA" "$(printf '%s' "$unique_url_versions" | tr '\n' ' ')" >&2
    failed=1
  fi
  url_version="${unique_url_versions%%$'\n'*}"
fi

formula_version=""
if [[ -n "$explicit_version" && -n "$url_version" && "$explicit_version" != "$url_version" ]]; then
  printf 'FAIL: %s version %s does not match release URL version %s\n' \
    "$FORMULA" "$explicit_version" "$url_version" >&2
  failed=1
  formula_version="$explicit_version"
elif [[ -n "$explicit_version" ]]; then
  formula_version="$explicit_version"
elif [[ -n "$url_version" ]]; then
  formula_version="$url_version"
else
  printf 'FAIL: %s does not declare a version or release download URL\n' "$FORMULA" >&2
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
