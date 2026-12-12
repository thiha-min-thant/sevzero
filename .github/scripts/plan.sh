#!/usr/bin/env bash
# Decides what one CI run validates, and deals it over runners.
#
# A scenario costs a container or a cluster and up to a few minutes, so a
# run validates what its change can affect (sev validate --since, rules in
# internal/scenario/affected) and not everything every time:
#
#   pull request   the difference between the base branch and GitHub's merge
#                  of the pull request into it
#   push           the difference between the commit the branch was at and
#                  the one it is at now
#   by hand        everything (gh workflow run ci.yml --ref <branch>)
#
# and everything whenever the difference cannot be established.
#
# Reads   EVENT        github.event_name
#         BEFORE       github.event.before (push)
#         SEV          the built binary (default bin/sev)
#         PER_RUNNER   k8s scenarios one runner validates (default 8: a kind
#                      cluster each, about two minutes, inside the job's
#                      thirty; the linux track fits one runner far longer)
# Writes  count=<n> and matrix=<json> to $GITHUB_OUTPUT, the plan to
#         $GITHUB_STEP_SUMMARY and to standard error.
set -euo pipefail

SEV=${SEV:-bin/sev}
notes=$(mktemp)
trap 'rm -f "$notes"' EXIT

base=""
why=""
case "${EVENT:-}" in
  pull_request)
    # The checkout is the merge commit GitHub made; its first parent is the
    # base branch as it is now, so the difference is the pull request's own.
    if [ "$(git rev-list --parents -n 1 HEAD | wc -w)" -eq 3 ]; then
      base=$(git rev-parse 'HEAD^1')
    else
      why="the checkout is not the merge of a pull request into its base"
    fi
    ;;
  push)
    if [ -z "${BEFORE:-}" ] || [ -z "${BEFORE//0/}" ]; then
      why="the branch is new, there is no commit to compare with"
    elif git fetch -q --no-tags --depth=1 origin "$BEFORE" 2>/dev/null; then
      base=$BEFORE
    else
      why="the commit before this push cannot be fetched (a forced push)"
    fi
    ;;
  *)
    why="a run that was started by hand validates everything"
    ;;
esac

if [ -n "$base" ]; then
  if ! ids=$("$SEV" validate --since "$base" --exclude-runtime vm --list 2>"$notes"); then
    cat "$notes" >&2
    echo "plan: the scenarios to validate could not be listed" >&2
    exit 1
  fi
else
  echo "every scenario: $why" >"$notes"
  ids=$("$SEV" validate --all --exclude-runtime vm --list)
fi
cat "$notes" >&2

count=$(printf '%s\n' "$ids" | grep -c . || true)
# One line per runner: "<name><TAB><ids, space separated>". A track that
# fits one runner is named after the track; otherwise its scenarios are
# dealt round-robin over as many runners as it takes, "k8s 1/3" and so on.
runners=$(printf '%s\n' "$ids" | awk -F/ -v per_k8s="${PER_RUNNER:-8}" '
  NF == 0 { next }
  { n[$1]++; id[$1, n[$1]] = $0 }
  END {
    for (t in n) {
      per = (t == "k8s") ? per_k8s : 60
      parts = int((n[t] + per - 1) / per)
      for (p = 1; p <= parts; p++) {
        line = ""
        for (i = p; i <= n[t]; i += parts) line = line (line == "" ? "" : " ") id[t, i]
        print (parts == 1 ? t : t " " p "/" parts) "\t" line
      }
    }
  }' | sort)
matrix=$(printf '%s\n' "$runners" | jq -R -s -c \
  '{include: [split("\n")[] | select(length > 0) | split("\t") | {shard: .[0], ids: .[1]}]}')

{
  echo "count=$count"
  echo "matrix=$matrix"
} >>"${GITHUB_OUTPUT:-/dev/stdout}"

{
  echo "### What this run validates"
  echo
  if [ "$count" -eq 0 ]; then
    echo "No scenario: nothing this change touches can alter what a scenario does when it runs."
  else
    echo "$count scenario(s) on $(printf '%s\n' "$runners" | grep -c . || true) runner(s)."
  fi
  echo
  echo '```'
  cat "$notes"
  printf '%s\n' "$runners" | awk -F'\t' 'NF { print $1 ": " $2 }'
  echo '```'
} >>"${GITHUB_STEP_SUMMARY:-/dev/stderr}"
