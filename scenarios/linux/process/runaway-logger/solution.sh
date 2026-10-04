#!/usr/bin/env bash
# Reference fix: stop the supervisor first so it cannot respawn the agent,
# then the agent. The log is left untouched.
set -euo pipefail

pkill -TERM -f wren-supervise || true
pkill -TERM -f wren-agent || true
sleep 1
pkill -KILL -f wren-supervise 2>/dev/null || true
pkill -KILL -f wren-agent 2>/dev/null || true
sleep 1

if pgrep -f 'wren-(agent|supervise)' >/dev/null; then
  echo "solution: processes survived" >&2
  exit 1
fi
