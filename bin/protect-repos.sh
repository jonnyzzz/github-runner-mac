#!/usr/bin/env bash
# Make GitHub hold every fork-PR workflow run from a non-collaborator until a
# maintainer approves it ("Require approval for all external contributors").
# Until approved, a run sits in `action_required` and is never queued, so it can
# never reach these runners.
#
#   bin/protect-repos.sh          apply to every repo in GITHUB_REPOS
#   bin/protect-repos.sh --check  only show the current policy
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=protect

for repo in $GITHUB_REPOS; do
  path="/repos/$repo/actions/permissions/fork-pr-contributor-approval"
  if [[ "${1:-}" != "--check" ]]; then
    echo '{"approval_policy":"all_external_contributors"}' | gh_api PUT "$path" >/dev/null
  fi
  log "$repo: fork PR approval = $(gh_get "$path" .approval_policy)"
done
