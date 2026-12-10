#!/usr/bin/env bash
# Reference solution for linux/permissions/read-only-exports.
set -euo pipefail

EXPORTS=/var/lib/ledger/exports

# Existing exports and the directory itself.
setfacl -R -m u:auditor:rX "$EXPORTS"
# Exports written later inherit the same entry.
setfacl -d -m u:auditor:rX "$EXPORTS"
