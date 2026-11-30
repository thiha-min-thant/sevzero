#!/usr/bin/env bash
# Runs every offline test of a check.sh. Exit 0 when each state gave the
# verdict and the FAIL line it should.
#
#   hack/offline-checks/run.sh                 all of them
#   hack/offline-checks/run.sh two_and_two     the ones whose file name matches
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
if [ ! -x "$here/jp/jp" ]; then
  "$here/build-jp.sh" || exit 2
fi
failed=0
ran=0
for test in "$here"/tests/test_*.py; do
  case "$test" in *"${1:-}"*) ;; *) continue ;; esac
  ran=$(( ran + 1 ))
  python3 "$test" || failed=1
done
if [ "$ran" -eq 0 ]; then
  echo "no test matches '${1:-}'" >&2
  exit 2
fi
exit "$failed"
