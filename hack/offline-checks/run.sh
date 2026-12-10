#!/usr/bin/env bash
# Runs every offline test of a check.sh. Exit 0 when each state gave the
# verdict and the FAIL line it should.
#
#   hack/offline-checks/run.sh                 all of them
#   hack/offline-checks/run.sh two_and_two     the ones whose test name matches
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
if [ ! -x "$here/jp/jp" ]; then
  "$here/build-jp.sh" || exit 2
fi

cd "$here"
if [ -n "${1:-}" ]; then
  # Normalize underscores to empty so both "two_and_two" and "TwoAndTwo" match.
  pattern="${1//_/}"
  exec go test -v -count=1 -run "(?i)${pattern}" ./...
fi
exec go test -v -count=1 ./...
