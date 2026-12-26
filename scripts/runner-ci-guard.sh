#!/bin/bash
# Install a reviewed copy outside the checkout as ACTIONS_RUNNER_HOOK_JOB_STARTED.
# A fork can change the workflow, including its runs-on and if expressions.
set -euo pipefail

deny() {
  echo "Hancho's Mac mini only accepts owner-run CI on trusted branches." >&2
  exit 1
}

[[ "$(/usr/bin/id -un)" == runner-ci && "$GITHUB_ACTOR" == gabriel &&
   "$GITHUB_REPOSITORY" == gabriel/hancho &&
   "$GITHUB_WORKFLOW_REF" == "gabriel/hancho/.github/workflows/ci.yml@$GITHUB_REF" ]] || deny

case "$GITHUB_EVENT_NAME" in
  push) [[ "$GITHUB_REF" == refs/heads/main ]] || deny ;;
  workflow_dispatch) [[ "$GITHUB_REF" == refs/heads/* ]] || deny ;;
  pull_request)
    [[ "$(/usr/bin/plutil -extract pull_request.user.login raw "$GITHUB_EVENT_PATH")" == gabriel &&
       "$(/usr/bin/plutil -extract pull_request.head.repo.full_name raw "$GITHUB_EVENT_PATH")" == gabriel/hancho ]] || deny ;;
  *) deny ;;
esac
