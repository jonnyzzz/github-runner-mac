# shellcheck shell=bash
# Shared helpers. Source from bin/*.sh.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/config.env}"
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Missing $CONFIG_FILE (copy config.env.example and edit it)" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

: "${GITHUB_REPOS:?set GITHUB_REPOS in config.env}"
: "${RUNNER_LABELS:=self-hosted,macOS,ARM64,tart}"
: "${RUNNER_GROUP_ID:=1}"
: "${RUNNER_NAME_PREFIX:=tart}"
: "${BASE_IMAGE:=ghcr.io/cirruslabs/macos-golden-gate-base:latest}"
: "${GOLDEN_VM:=gh-runner-golden}"
: "${VM_CPU:=4}"
: "${VM_MEMORY_MB:=16384}"
: "${VM_DISK_GB:=}"
: "${RUNNER_COUNT:=2}"
: "${POLL_INTERVAL:=20}"
: "${IDLE_TIMEOUT:=600}"
: "${ALLOWED_ACTORS:?set ALLOWED_ACTORS in config.env}"
: "${ALLOW_APPROVED_FORK_PRS:=true}"
: "${NET_MODE:=nat}"
: "${GUEST_RUNNER_DIR:=/Users/admin/actions-runner}"
: "${BOOT_TIMEOUT:=300}"

LOG_DIR="${LOG_DIR:-$ROOT_DIR/logs}"
mkdir -p "$LOG_DIR"

log() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_TAG:-runner}" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

require_tools() {
  [[ "$(uname -m)" == "arm64" ]] || die "Apple Silicon host required"
  command -v tart >/dev/null || die "tart not found: run bin/setup-host.sh"
  command -v jq   >/dev/null || die "jq not found"
  command -v gh   >/dev/null || [[ -n "${GITHUB_TOKEN:-}" ]] || die "need gh CLI or GITHUB_TOKEN"
}

github_token() { if [[ -n "${GITHUB_TOKEN:-}" ]]; then echo "$GITHUB_TOKEN"; else gh auth token; fi; }

# GitHub API call with a JSON body on stdin: gh_api METHOD PATH [jq-filter] < body
gh_api() {
  local method="$1" path="$2" filter="${3:-.}"
  GH_TOKEN="$(github_token)" gh api -X "$method" "$path" --input - --jq "$filter"
}

# GitHub API GET: gh_get PATH [jq-filter]
gh_get() {
  GH_TOKEN="$(github_token)" gh api "$1" --jq "${2:-.}"
}

# Runs in REPO we may serve:
#   - triggered by someone in ALLOWED_ACTORS, or
#   - fork `pull_request` runs, which GitHub only queues after a maintainer approved
#     them (fork-PR policy "all_external_contributors"; see bin/protect-repos.sh).
# Everything else (pull_request_target/issue_comment/... by others) is ignored.
allowed_run_ids() {
  local repo="$1" status
  for status in queued in_progress; do
    gh_get "/repos/$repo/actions/runs?status=$status&per_page=50" \
      ".workflow_runs[] | (.triggering_actor.login // \"\") as \$who | select(
         any(\"$ALLOWED_ACTORS\" | split(\" \")[]; . == \$who)
         or (\"$ALLOW_APPROVED_FORK_PRS\" == \"true\" and .event == \"pull_request\"
             and .head_repository.full_name != .repository.full_name)
       ) | .id" || return 1
  done
}

# Number of queued jobs in REPO that this runner may take: the run is allowed (above)
# and every `runs-on` label of the job is in RUNNER_LABELS (case-insensitive).
queued_jobs() {
  local repo="$1" run_ids id
  run_ids="$(allowed_run_ids "$repo")" || return 1
  for id in $run_ids; do
    gh_get "/repos/$repo/actions/runs/$id/jobs?filter=latest&per_page=100" \
      "[.jobs[] | select(.status == \"queued\" and (.labels | length) > 0
         and ((.labels | map(ascii_downcase)) - (\"$RUNNER_LABELS\" | ascii_downcase | split(\",\")) | length) == 0)] | length"
  done | awk '{s+=$1} END {print s+0}'
}

vm_exists()  { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n)' >/dev/null; }
vm_running() { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n and .State == "running")' >/dev/null; }

# Wait until tart-guest-agent answers inside the VM.
wait_for_agent() {
  local vm="$1" deadline=$((SECONDS + BOOT_TIMEOUT))
  until tart exec "$vm" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || return 1
    vm_running "$vm" || return 1
    sleep 3
  done
}

net_args() {
  case "$NET_MODE" in
    nat)     ;;
    softnet) echo "--net-softnet" ;;
    *)       die "NET_MODE must be nat or softnet" ;;
  esac
}

# Common `tart run` flags: headless, no host clipboard/audio/USB, no shared dirs.
TART_RUN_FLAGS=(--no-graphics --no-audio --no-clipboard --no-usb-accessories)

# boot_vm VM LOGFILE: start the VM headless in the background; sets TART_PID.
# Virtualization.framework occasionally fails a start right after a clone
# ("Internal Virtualization error"), so a start that dies within seconds is retried.
TART_PID=""
boot_vm() {
  local vm="$1" logfile="$2" attempt
  for attempt in 1 2 3; do
    # shellcheck disable=SC2046
    tart run "${TART_RUN_FLAGS[@]}" $(net_args) "$vm" >>"$logfile" 2>&1 &
    TART_PID=$!
    sleep 5
    kill -0 "$TART_PID" 2>/dev/null && return 0
    wait "$TART_PID" 2>/dev/null
    log "tart run $vm failed (attempt $attempt): $(tail -1 "$logfile")"
    TART_PID=""
    sleep $((attempt * 5))
  done
  return 1
}
