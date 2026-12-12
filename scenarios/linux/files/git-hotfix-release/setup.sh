#!/usr/bin/env bash
set -euo pipefail

export GIT_TERMINAL_PROMPT=0

REMOTE_DIR=/var/lib/ledger/remotes/phoenix-config.git
WORK_DIR=/var/lib/ledger/work/phoenix-config

instance_of() {
  printf '%s:linux/files/git-hotfix-release' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

rm -rf "$REMOTE_DIR" "$WORK_DIR"
mkdir -p "$(dirname "$REMOTE_DIR")" "$(dirname "$WORK_DIR")"

git init --bare --initial-branch=main "$REMOTE_DIR" >/dev/null
git clone "$REMOTE_DIR" "$WORK_DIR" >/dev/null 2>&1

git -C "$WORK_DIR" config user.name "Ledger Release Bot"
git -C "$WORK_DIR" config user.email "release@ledger.internal"

# Base commit: v2.1.0
cat > "$WORK_DIR/service.conf" <<EOF
# phoenix-api runtime configuration
service=phoenix-api
instance=${INST}
# retry and timeout tuning
timeout_ms=800
max_retries=2
log_level=info
EOF

git -C "$WORK_DIR" add service.conf
GIT_AUTHOR_DATE="2026-01-15T10:00:00Z" \
GIT_COMMITTER_DATE="2026-01-15T10:00:00Z" \
  git -C "$WORK_DIR" commit -m "chore: initial phoenix-api v2.1.0 config" >/dev/null
GIT_COMMITTER_DATE="2026-01-15T10:00:00Z" \
  git -C "$WORK_DIR" tag -a v2.1.0 -m "Release v2.1.0"

# Divergent hotfix branch
git -C "$WORK_DIR" checkout -b hotfix/retry-budget >/dev/null 2>&1
mkdir -p "$WORK_DIR/docs"
cat > "$WORK_DIR/service.conf" <<EOF
# phoenix-api runtime configuration
service=phoenix-api
instance=${INST}
# retry and timeout tuning
timeout_ms=800
max_retries=5
log_level=info
EOF
cat > "$WORK_DIR/docs/hotfix-notes.txt" <<EOF
hotfix=retry-budget
reason=raise max_retries to 5 for transient upstream resets
instance=${INST}
EOF

git -C "$WORK_DIR" add service.conf docs/hotfix-notes.txt
GIT_AUTHOR_DATE="2026-01-15T10:05:00Z" \
GIT_COMMITTER_DATE="2026-01-15T10:05:00Z" \
  git -C "$WORK_DIR" commit -m "fix: increase max_retries to 5 for transient resets" >/dev/null

# Divergent main branch (modifies adjacent line in service.conf to create a conflict)
git -C "$WORK_DIR" checkout main >/dev/null 2>&1
cat > "$WORK_DIR/service.conf" <<EOF
# phoenix-api runtime configuration
service=phoenix-api
instance=${INST}
# retry and timeout tuning
timeout_ms=1500
max_retries=2
log_level=info
EOF
cat > "$WORK_DIR/audit.conf" <<EOF
audit_mode=strict
sink=stderr
instance=${INST}
EOF

git -C "$WORK_DIR" add service.conf audit.conf
GIT_AUTHOR_DATE="2026-01-15T10:10:00Z" \
GIT_COMMITTER_DATE="2026-01-15T10:10:00Z" \
  git -C "$WORK_DIR" commit -m "feat: raise timeout_ms to 1500 and enable strict audit" >/dev/null

# Push initial branches and tag to bare origin
git -C "$WORK_DIR" push -u origin main >/dev/null 2>&1
git -C "$WORK_DIR" push origin hotfix/retry-budget >/dev/null 2>&1
git -C "$WORK_DIR" push origin v2.1.0 >/dev/null 2>&1

# Configure git identity for the trainee so commits work out of the box
git -C "$WORK_DIR" config user.name "On-Call Engineer"
git -C "$WORK_DIR" config user.email "oncall@ledger.internal"
