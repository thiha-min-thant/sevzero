#!/usr/bin/env bash
set -euo pipefail

ln -sfn /etc/ledger/releases/v2.0/api.conf /etc/ledger/active/api.conf
ln -sfn /etc/ledger/releases/v2.0/worker.conf /etc/ledger/active/worker.conf
