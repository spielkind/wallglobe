#!/usr/bin/env bash
# Recheck for each publication attempt, including a re-run of only the failed release job.
set -euo pipefail

conclusion=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs?head_sha=$GITHUB_SHA&event=push&branch=main&status=completed&per_page=100" \
  | jq -r --arg sha "$GITHUB_SHA" '[.workflow_runs[] | select(.head_sha == $sha)] | sort_by(.created_at) | last | .conclusion // "missing"')
if [[ "$conclusion" != success ]]; then
  echo "::error::The latest completed CI run on main for $GITHUB_SHA is '$conclusion' – wait for CI on main, then re-run this workflow"
  exit 1
fi
