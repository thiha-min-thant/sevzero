#!/usr/bin/env bash
# Idempotently creates or updates the GitHub labels used by the sevzero
# agent factory workflows.
#
# Usage:
#   .github/scripts/factory-labels.sh [--repo owner/repo]
set -euo pipefail

extra_args=("$@")

create_label() {
  local name=$1
  local color=$2
  local description=$3
  if [ "${#extra_args[@]}" -gt 0 ]; then
    gh label create "$name" \
      --color "$color" \
      --description "$description" \
      --force \
      "${extra_args[@]}"
  else
    gh label create "$name" \
      --color "$color" \
      --description "$description" \
      --force
  fi
}

create_label "factory:proposed" "0E8A16" "Scenario or task proposed by the factory for human approval"
create_label "factory:go"       "1D76DB" "Approved for the factory builder agent to implement"
create_label "factory:stuck"    "D93F0B" "Factory agent hit a blocker and needs human intervention"
create_label "factory:escape"   "B60205" "Bug or grading escape found after merge; feeds factory retro"
create_label "escape:reported"  "FBCA04" "Community-reported grader shortcut pending maintainer triage"
create_label "factory:learning" "5319E7" "Retrospective learning PR updating factory prompts or skills"
create_label "scenario"         "0075CA" "New scenario proposal or scenario change"
