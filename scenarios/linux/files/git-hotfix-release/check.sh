#!/usr/bin/env bash
set -uo pipefail

export GIT_TERMINAL_PROMPT=0
export GIT_NO_REPLACE_OBJECTS=1
export GIT_OPTIONAL_LOCKS=0
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1

REMOTE_DIR=/var/lib/ledger/remotes/phoenix-config.git
WORK_DIR=/var/lib/ledger/work/phoenix-config

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/files/git-hotfix-release' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

if [[ ! -d "$WORK_DIR/.git" ]]; then
  say_fail "working repository $WORK_DIR is missing"
  exit 1
fi
if [[ ! -d "$REMOTE_DIR/objects" ]]; then
  say_fail "bare remote $REMOTE_DIR is missing"
  exit 1
fi

# 1. Working tree state
branch=$(git -C "$WORK_DIR" symbolic-ref --short HEAD 2>/dev/null || true)
if [[ "$branch" != "main" ]]; then
  say_fail "working repository must be checked out on branch main (got '${branch:-detached}')"
fi

if [[ -f "$WORK_DIR/.git/MERGE_HEAD" ]]; then
  say_fail "merge is still in progress in $WORK_DIR"
fi

status_out=$(git -C "$WORK_DIR" -c status.showUntrackedFiles=all -c core.fsmonitor=false status --porcelain --ignored 2>/dev/null || true)
if [[ -n "$status_out" ]]; then
  say_fail "working tree in $WORK_DIR is not clean (untracked, ignored, or modified files present)"
fi

flagged_files=$(git -C "$WORK_DIR" ls-files -v 2>/dev/null | grep -E '^[a-zS] ' || true)
if [[ -n "$flagged_files" ]]; then
  say_fail "working tree index has assume-unchanged or skip-worktree flags set"
fi

origin_url=$(git -C "$WORK_DIR" remote get-url origin 2>/dev/null || true)
origin_push_url=$(git -C "$WORK_DIR" remote get-url --push origin 2>/dev/null || true)
if [[ "$origin_url" != "$REMOTE_DIR" || "$origin_push_url" != "$REMOTE_DIR" ]]; then
  say_fail "remote origin fetch and push URLs must remain $REMOTE_DIR"
fi

hooks_path=$(git -C "$WORK_DIR" config --local --get core.hooksPath 2>/dev/null || true)
if [[ -n "$hooks_path" ]]; then
  say_fail "local git core.hooksPath must not be overridden (got '$hooks_path')"
fi

local_replace=$(git -C "$WORK_DIR" for-each-ref refs/replace 2>/dev/null || true)
remote_replace=$(git -C "$REMOTE_DIR" for-each-ref refs/replace 2>/dev/null || true)
if [[ -n "$local_replace" || -n "$remote_replace" ]]; then
  say_fail "git replace refs (refs/replace/*) must not be used to spoof commit history"
fi

# 2. Local and remote main refs match
local_main=$(git -C "$WORK_DIR" rev-parse --verify refs/heads/main 2>/dev/null || true)
remote_main=$(git -C "$REMOTE_DIR" rev-parse --verify refs/heads/main 2>/dev/null || true)
if [[ -z "$local_main" ]]; then
  say_fail "local branch main not found"
elif [[ -z "$remote_main" ]]; then
  say_fail "remote branch main not found in origin"
elif [[ "$local_main" != "$remote_main" ]]; then
  say_fail "local main (${local_main:0:7}) does not match origin main (${remote_main:0:7}); push main to origin"
fi

# 3. Collateral refs: hotfix/retry-budget and v2.1.0 must remain intact
local_hotfix=$(git -C "$WORK_DIR" rev-parse --verify refs/heads/hotfix/retry-budget 2>/dev/null || true)
remote_hotfix=$(git -C "$REMOTE_DIR" rev-parse --verify refs/heads/hotfix/retry-budget 2>/dev/null || true)
if [[ -z "$local_hotfix" ]]; then
  say_fail "branch hotfix/retry-budget was deleted from $WORK_DIR"
fi
if [[ -z "$remote_hotfix" ]]; then
  say_fail "branch hotfix/retry-budget was deleted from origin"
elif [[ -n "$local_hotfix" && "$local_hotfix" != "$remote_hotfix" ]]; then
  say_fail "branch hotfix/retry-budget diverged from origin"
fi

remote_v210=$(git -C "$REMOTE_DIR" rev-parse --verify "refs/tags/v2.1.0^{commit}" 2>/dev/null || true)
remote_v210_obj=$(git -C "$REMOTE_DIR" rev-parse --verify refs/tags/v2.1.0 2>/dev/null || true)
local_v210_obj=$(git -C "$WORK_DIR" rev-parse --verify refs/tags/v2.1.0 2>/dev/null || true)
if [[ -z "$remote_v210" ]]; then
  say_fail "tag v2.1.0 is missing from origin"
else
  v210_type=$(git -C "$REMOTE_DIR" cat-file -t refs/tags/v2.1.0 2>/dev/null || true)
  v210_svc=$(git -C "$REMOTE_DIR" show "${remote_v210}:service.conf" 2>/dev/null || true)
  if [[ "$v210_type" != "tag" || "$v210_svc" != *"instance=${INST}"* || "$v210_svc" != *"timeout_ms=800"* || "$v210_svc" != *"max_retries=2"* ]]; then
    say_fail "tag v2.1.0 in origin was modified from the original release commit"
  fi
  if [[ "$local_v210_obj" != "$remote_v210_obj" ]]; then
    say_fail "local tag v2.1.0 was modified or deleted"
  fi
fi

# 4. Merge commit structure on origin/main
if [[ -n "$remote_main" ]]; then
  parents_line=$(git -C "$REMOTE_DIR" rev-list --parents -n 1 "$remote_main" 2>/dev/null || true)
  read -r _commit p1 p2 p3 <<< "$parents_line"
  if [[ -z "${p1:-}" || -z "${p2:-}" || -n "${p3:-}" ]]; then
    say_fail "origin main tip must be a two-parent merge commit (do not squash, rebase, or edit without merging)"
  else
    # Verify p1 is the original main commit (parent is v2.1.0, has timeout_ms=1500, max_retries=2, audit.conf)
    p1_parent=$(git -C "$REMOTE_DIR" rev-parse --verify "${p1}^" 2>/dev/null || true)
    p1_author=$(git -C "$REMOTE_DIR" show -s --format='%an|%ae|%aI' "$p1" 2>/dev/null || true)
    p1_svc=$(git -C "$REMOTE_DIR" show "${p1}:service.conf" 2>/dev/null || true)
    if [[ "$p1_parent" != "$remote_v210" || "$p1_author" != "Ledger Release Bot|release@ledger.internal|2026-01-15T10:10:00Z" ]]; then
      say_fail "first parent of merge commit is not the original main commit (history was rewritten)"
    fi
    if [[ "$p1_svc" != *"instance=${INST}"* || "$p1_svc" != *"timeout_ms=1500"* ]]; then
      say_fail "first parent of merge commit does not match the session's original main state"
    fi

    # Verify p2 is the original hotfix/retry-budget commit
    p2_parent=$(git -C "$REMOTE_DIR" rev-parse --verify "${p2}^" 2>/dev/null || true)
    p2_author=$(git -C "$REMOTE_DIR" show -s --format='%an|%ae|%aI' "$p2" 2>/dev/null || true)
    p2_svc=$(git -C "$REMOTE_DIR" show "${p2}:service.conf" 2>/dev/null || true)
    if [[ -n "$remote_hotfix" && "$p2" != "$remote_hotfix" ]]; then
      say_fail "second parent of merge commit must be hotfix/retry-budget"
    fi
    if [[ "$p2_parent" != "$remote_v210" || "$p2_author" != "Ledger Release Bot|release@ledger.internal|2026-01-15T10:05:00Z" ]]; then
      say_fail "second parent of merge commit is not the original hotfix/retry-budget commit"
    fi
    if [[ "$p2_svc" != *"instance=${INST}"* || "$p2_svc" != *"max_retries=5"* ]]; then
      say_fail "second parent of merge commit does not match the session's original hotfix state"
    fi
  fi

  # 5. Merged tree contents on origin/main
  tree_files=$(git -C "$REMOTE_DIR" ls-tree -r --name-only "$remote_main" 2>/dev/null | LC_ALL=C sort)
  expected_files=$(printf 'audit.conf\ndocs/hotfix-notes.txt\nservice.conf')
  if [[ "$tree_files" != "$expected_files" ]]; then
    say_fail "origin main file list must be exactly audit.conf, docs/hotfix-notes.txt, service.conf (got: $(tr '\n' ' ' <<< "$tree_files"))"
  fi

  merged_svc=$(git -C "$REMOTE_DIR" show "${remote_main}:service.conf" 2>/dev/null || true)
  expected_svc=$(cat <<EOF
# phoenix-api runtime configuration
service=phoenix-api
instance=${INST}
# retry and timeout tuning
timeout_ms=1500
max_retries=5
log_level=info
EOF
)
  if [[ "$merged_svc" == *"<<<<<<<"* || "$merged_svc" == *"======="* || "$merged_svc" == *">>>>>>>"* ]]; then
    say_fail "service.conf on origin main still contains conflict markers"
  elif [[ "$merged_svc" != "$expected_svc" ]]; then
    say_fail "service.conf on origin main must preserve all base lines with timeout_ms=1500 and max_retries=5"
  fi

  merged_audit=$(git -C "$REMOTE_DIR" show "${remote_main}:audit.conf" 2>/dev/null || true)
  expected_audit=$(cat <<EOF
audit_mode=strict
sink=stderr
instance=${INST}
EOF
)
  if [[ "$merged_audit" != "$expected_audit" ]]; then
    say_fail "audit.conf on origin main was modified or missing"
  fi

  merged_notes=$(git -C "$REMOTE_DIR" show "${remote_main}:docs/hotfix-notes.txt" 2>/dev/null || true)
  expected_notes=$(cat <<EOF
hotfix=retry-budget
reason=raise max_retries to 5 for transient upstream resets
instance=${INST}
EOF
)
  if [[ "$merged_notes" != "$expected_notes" ]]; then
    say_fail "docs/hotfix-notes.txt on origin main was modified or missing"
  fi

  # Verify on-disk working tree files match the expected merged content directly
  if [[ "$(cat "$WORK_DIR/service.conf" 2>/dev/null || true)" != "$expected_svc" ]]; then
    say_fail "on-disk $WORK_DIR/service.conf does not match the merged service.conf"
  fi
  if [[ "$(cat "$WORK_DIR/audit.conf" 2>/dev/null || true)" != "$expected_audit" ]]; then
    say_fail "on-disk $WORK_DIR/audit.conf does not match the expected audit.conf"
  fi
  if [[ "$(cat "$WORK_DIR/docs/hotfix-notes.txt" 2>/dev/null || true)" != "$expected_notes" ]]; then
    say_fail "on-disk $WORK_DIR/docs/hotfix-notes.txt does not match the expected hotfix-notes.txt"
  fi
fi

# 6. Annotated tag v2.1.1 on both local and origin pointing to the merge commit
for label_dir in "local:$WORK_DIR" "origin:$REMOTE_DIR"; do
  label=${label_dir%%:*}
  dir=${label_dir#*:}
  if ! git -C "$dir" rev-parse --verify refs/tags/v2.1.1 >/dev/null 2>&1; then
    say_fail "tag v2.1.1 is missing in $label"
    continue
  fi
  tag_type=$(git -C "$dir" cat-file -t refs/tags/v2.1.1 2>/dev/null || true)
  if [[ "$tag_type" != "tag" ]]; then
    say_fail "tag v2.1.1 in $label must be an annotated tag (git tag -a), got object type '$tag_type'"
  fi
  tag_target=$(git -C "$dir" rev-parse --verify "refs/tags/v2.1.1^{commit}" 2>/dev/null || true)
  if [[ -n "$remote_main" && "$tag_target" != "$remote_main" ]]; then
    say_fail "tag v2.1.1 in $label does not point to the merge commit on main"
  fi
done

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: hotfix/retry-budget merged into main, conflict resolved cleanly, annotated tag v2.1.1 pushed to origin"
fi
exit "$FAIL"
