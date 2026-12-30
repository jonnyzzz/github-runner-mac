#!/bin/bash
# Runs INSIDE the job VM as the runner's ACTIONS_RUNNER_HOOK_JOB_STARTED hook,
# before the first step of the job. A non-zero exit fails the job, so no job code runs.
#
# A just-in-time runner can be handed any queued job of its repository whose labels
# match, so this is the last gate: allow only
#   - runs triggered by someone in RUNNER_ALLOWED_ACTORS, or
#   - fork pull_request runs (GitHub queued them only after a maintainer's approval).
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

actor="${GITHUB_TRIGGERING_ACTOR:-${GITHUB_ACTOR:-}}"
event="${GITHUB_EVENT_NAME:-}"
echo "[runner-guard] repo=${GITHUB_REPOSITORY:-?} event=$event actor=$actor"

for a in ${RUNNER_ALLOWED_ACTORS:-}; do
  [[ "$actor" == "$a" ]] && { echo "[runner-guard] allowed: trusted actor"; exit 0; }
done

if [[ "${RUNNER_ALLOW_APPROVED_FORK_PRS:-false}" == "true" && "$event" == "pull_request" ]]; then
  head_repo="$(jq -r '.pull_request.head.repo.full_name // ""' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)"
  if [[ -n "$head_repo" && "$head_repo" != "${GITHUB_REPOSITORY:-}" ]]; then
    echo "[runner-guard] allowed: fork PR from $head_repo (approved by a maintainer)"
    exit 0
  fi
fi

echo "::error::This self-hosted runner only runs jobs triggered by: ${RUNNER_ALLOWED_ACTORS:-nobody}. Refusing '$event' by '$actor'."
exit 1
