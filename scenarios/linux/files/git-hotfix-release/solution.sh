#!/usr/bin/env bash
set -euo pipefail

export GIT_TERMINAL_PROMPT=0

WORK_DIR=/var/lib/ledger/work/phoenix-config
cd "$WORK_DIR"

git checkout main >/dev/null 2>&1

# Merge will exit non-zero due to the expected conflict in service.conf
git merge hotfix/retry-budget >/dev/null 2>&1 || true

# Preserve the session instance line from HEAD while keeping both tuning updates
inst_line=$(grep '^instance=' "$WORK_DIR/service.conf" | head -n 1)
cat > "$WORK_DIR/service.conf" <<EOF
# phoenix-api runtime configuration
service=phoenix-api
${inst_line}
# retry and timeout tuning
timeout_ms=1500
max_retries=5
log_level=info
EOF

git add service.conf
git commit --no-edit >/dev/null
git tag -a v2.1.1 -m "Release v2.1.1: combine timeout_ms=1500 with retry-budget hotfix"
git push origin main v2.1.1 >/dev/null 2>&1
