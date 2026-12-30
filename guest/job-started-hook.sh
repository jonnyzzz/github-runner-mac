#!/bin/bash
# Runs INSIDE the job VM as the runner's ACTIONS_RUNNER_HOOK_JOB_STARTED hook, before
# the first step of the job.
#
# A just-in-time runner can be handed any queued job of its repository whose labels
# match, so this is the last gate. It allows only
#   - runs triggered (GITHUB_TRIGGERING_ACTOR) by someone in RUNNER_ALLOWED_ACTORS, or
#   - fork pull_request runs when the host verified that the repo makes every fork run
#     wait for an allowed actor's approval (RUNNER_ALLOW_APPROVED_FORK_PRS=true),
# and never privileged events (pull_request_target, workflow_run, issue_comment, ...).
#
# A failing hook alone does not stop `if: always()` steps, so a denied job is killed:
# the runner processes are terminated at once and the VM powers off.
# The runner starts hooks with `bash -e -o pipefail`; an unexpected failure must not end
# this script before it reaches the deny path, so errors are handled explicitly.
set +e -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

actor="${GITHUB_TRIGGERING_ACTOR:-}"
event="${GITHUB_EVENT_NAME:-}"
echo "[runner-guard] repo=${GITHUB_REPOSITORY:-?} event=$event actor=$actor"

verdict=""
case "$event" in
  push|pull_request|workflow_dispatch|schedule|merge_group|release|create|delete|repository_dispatch) ;;
  *) verdict="event '$event' runs privileged code for others" ;;
esac

if [[ -z "$verdict" ]]; then
  verdict="actor '$actor' is not allowed"
  for a in ${RUNNER_ALLOWED_ACTORS:-}; do
    [[ -n "$actor" && "$actor" == "$a" ]] && { verdict=""; echo "[runner-guard] allowed: trusted actor"; break; }
  done
fi

if [[ -n "$verdict" && "$event" == "pull_request" && "${RUNNER_ALLOW_APPROVED_FORK_PRS:-false}" == "true" ]]; then
  head_repo="$(jq -r '.pull_request.head.repo.full_name // ""' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)"
  if [[ -n "$head_repo" && "$head_repo" != "${GITHUB_REPOSITORY:-}" ]]; then
    verdict=""
    echo "[runner-guard] allowed: fork PR from $head_repo (repo requires approval for all external contributors)"
  fi
fi

# For the host's build history (the host treats this file as untrusted data).
mkdir -p ~/.runner-guard
jq -n --arg run_id "${GITHUB_RUN_ID:-}" --arg attempt "${GITHUB_RUN_ATTEMPT:-}" \
  --arg workflow "${GITHUB_WORKFLOW:-}" --arg job "${GITHUB_JOB:-}" --arg event "$event" \
  --arg actor "$actor" --arg ref "${GITHUB_REF_NAME:-}" --arg sha "${GITHUB_SHA:-}" \
  --argjson allowed "$([[ -z "$verdict" ]] && echo true || echo false)" \
  '$ARGS.named' > ~/.runner-guard/job.json 2>/dev/null || true

[[ -z "$verdict" ]] && exit 0

echo "::error::Refused by runner-guard: $verdict. This runner only runs jobs of: ${RUNNER_ALLOWED_ACTORS:-nobody}."
sync || true
# Kill the worker first (no further step can start), then the listener, then power off.
# Every command tolerates failure: the runner starts hooks with `bash -e`.
pkill -KILL -f 'Runner.Worker' 2>/dev/null || true
pkill -KILL -f 'Runner.Listener' 2>/dev/null || true
# Synchronous: a backgrounded shutdown would die with this hook's process group.
sudo -n /sbin/shutdown -h now >/dev/null 2>&1 || sudo -n /sbin/halt -q >/dev/null 2>&1
exit 1
