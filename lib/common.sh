# shellcheck shell=bash
# Shared helpers. Source from bin/*.sh. Written for macOS /bin/bash 3.2.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Never let gh log HTTP bodies (they would contain JIT configs).
unset GH_DEBUG DEBUG

CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/config.env}"
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Missing $CONFIG_FILE (copy config.env.example and edit it)" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

: "${GITHUB_REPOS:?set GITHUB_REPOS in config.env}"
: "${ALLOWED_ACTORS:?set ALLOWED_ACTORS in config.env}"
: "${RUNNER_LABELS:=self-hosted,macOS,ARM64,tart}"
# A job must ask for this label explicitly before a VM is started for it.
: "${REQUIRED_LABEL:=tart}"
: "${RUNNER_GROUP_ID:=1}"
# Namespace of everything this tool creates: VMs "<prefix>-job-*", "<prefix>-smoke-*",
# runner names "<prefix>-<host>-*". Only VMs in that namespace are ever deleted.
: "${RUNNER_NAME_PREFIX:=ghr}"
: "${BASE_IMAGE:=ghcr.io/cirruslabs/macos-sequoia-base:latest}"
: "${GOLDEN_VM:=gh-runner-golden}"
: "${VM_CPU:=4}"
: "${VM_MEMORY_MB:=16384}"
: "${VM_DISK_GB:=}"
: "${RUNNER_COUNT:=2}"
: "${POLL_INTERVAL:=20}"
: "${IDLE_TIMEOUT:=600}"
# Hard limit for one job VM, from boot to teardown.
: "${JOB_TIMEOUT:=14400}"
: "${ALLOW_APPROVED_FORK_PRS:=true}"
: "${NET_MODE:=softnet}"
: "${GUEST_RUNNER_DIR:=/Users/admin/actions-runner}"
: "${BOOT_TIMEOUT:=300}"

case "$NET_MODE" in nat|softnet) ;; *) echo "NET_MODE must be nat or softnet, not '$NET_MODE'" >&2; exit 1 ;; esac
[[ "$RUNNER_NAME_PREFIX" =~ ^[a-z][a-z0-9]{1,15}$ ]] || { echo "RUNNER_NAME_PREFIX must match [a-z][a-z0-9]{1,15}" >&2; exit 1; }
[[ ",$(echo "$RUNNER_LABELS" | tr 'A-Z' 'a-z')," == *",$(echo "$REQUIRED_LABEL" | tr 'A-Z' 'a-z'),"* ]] \
  || { echo "REQUIRED_LABEL must be one of RUNNER_LABELS" >&2; exit 1; }

JOB_VM_PREFIX="${RUNNER_NAME_PREFIX}-job-"
LOG_DIR="${LOG_DIR:-$ROOT_DIR/logs}"
mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR" 2>/dev/null || true

log() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_TAG:-runner}" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

require_tools() {
  [[ "$(uname -m)" == "arm64" ]] || die "Apple Silicon host required"
  command -v tart >/dev/null || die "tart not found: run bin/setup-host.sh"
  command -v jq   >/dev/null || die "jq not found"
  command -v gh   >/dev/null || die "gh CLI not found"
}

# The token is handed only to the gh child process, never exported to other children.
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

# run_bounded SECONDS cmd...: run cmd, kill it if it takes longer. Returns cmd's status
# (or 124 on timeout). macOS has no `timeout` binary.
run_bounded() {
  local secs="$1"; shift
  # `<&0`: a background command would otherwise get /dev/null as stdin.
  "$@" <&0 & local pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null; sleep 5; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local guard=$! rc=0
  wait "$pid" || rc=$?
  kill "$guard" 2>/dev/null || true
  wait "$guard" 2>/dev/null || true
  return "$rc"
}

is_allowed_actor() {
  local a
  for a in $ALLOWED_ACTORS; do [[ "$1" == "$a" ]] && return 0; done
  return 1
}

# Fork-PR runs may be served only when "queued" provably means "approved by an
# allowed actor": the repo holds every external contributor's run for approval, and
# everyone with write access (who can approve, and whose own fork PRs skip approval)
# is in ALLOWED_ACTORS. Anything unexpected means "no".
fork_prs_verified() {
  local repo="$1" policy writers w
  [[ "$ALLOW_APPROVED_FORK_PRS" == "true" ]] || return 1
  policy="$(gh_get "/repos/$repo/actions/permissions/fork-pr-contributor-approval" .approval_policy 2>/dev/null)" || return 1
  [[ "$policy" == "all_external_contributors" ]] || return 1
  writers="$(gh_get "/repos/$repo/collaborators?per_page=100&affiliation=all" \
    '.[] | select(.permissions.push or .permissions.maintain or .permissions.admin) | .login' 2>/dev/null)" || return 1
  [[ -n "$writers" ]] || return 1
  for w in $writers; do is_allowed_actor "$w" || return 1; done
  return 0
}

# Runs in REPO we may serve (FORK_OK=true|false from fork_prs_verified):
#   - event is not one that runs privileged code on behalf of others
#     (pull_request_target, workflow_run, issue_comment, ...), and
#   - triggered by someone in ALLOWED_ACTORS, or a fork pull_request run when FORK_OK.
SAFE_EVENTS='["push","pull_request","workflow_dispatch","schedule","merge_group","release","create","delete","repository_dispatch"]'
allowed_run_ids() {
  local repo="$1" fork_ok="$2" status
  for status in queued in_progress; do
    gh_get "/repos/$repo/actions/runs?status=$status&per_page=100" \
      ".workflow_runs[] | (.triggering_actor.login // \"\") as \$who | select(
         (.event as \$e | $SAFE_EVENTS | index(\$e)) != null
         and ( any(\"$ALLOWED_ACTORS\" | split(\" \")[]; . == \$who)
               or (\"$fork_ok\" == \"true\" and .event == \"pull_request\"
                   and .head_repository.full_name != .repository.full_name) )
       ) | .id" || return 1
  done | sort -u
}

# The jobs of REPO's allowed runs (allowed_run_ids) that matter for dispatching, one per line:
#   queued ID     queued, asks for REQUIRED_LABEL, and all its labels are in RUNNER_LABELS
#   taken NAME    taken by the runner named NAME (any status but queued)
# Status and runner_name come from the same API response, so a job the API still lists as
# queued has no runner yet in this answer either.
job_census() {
  local repo="$1" fork_ok="$2" run_ids id
  run_ids="$(allowed_run_ids "$repo" "$fork_ok")" || return 1
  for id in $run_ids; do
    gh_get "/repos/$repo/actions/runs/$id/jobs?filter=latest&per_page=100" \
      ".jobs[] | (.labels | map(ascii_downcase)) as \$l |
        if .status == \"queued\"
           and (\$l | index(\"$REQUIRED_LABEL\" | ascii_downcase)) != null
           and (\$l - (\"$RUNNER_LABELS\" | ascii_downcase | split(\",\")) | length) == 0
        then \"queued \\(.id)\"
        elif .status != \"queued\" and (.runner_name // \"\") != \"\" then \"taken \\(.runner_name)\"
        else empty end" || return 1
  done
}

vm_exists()  { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n)' >/dev/null; }
vm_running() { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n and .State == "running")' >/dev/null; }

# Wait until tart-guest-agent answers inside the VM (each probe bounded to 20 s).
wait_for_agent() {
  local vm="$1" deadline=$((SECONDS + BOOT_TIMEOUT))
  until run_bounded 20 tart exec "$vm" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || return 1
    vm_running "$vm" || return 1
    sleep 3
  done
}

# Softnet restricts a VM to the internet: it blocks private IPv4 ranges (RFC 1918, so the
# host's LAN and the other VMs) and, with SOFTNET_BLOCK, also the CGNAT range used by
# Tailscale (100.64.0.0/10) and link-local. With nat, a VM reaches all of those via the host.
: "${SOFTNET_BLOCK:=100.64.0.0/10,169.254.0.0/16}"
net_args() {
  [[ "$NET_MODE" == "softnet" ]] || return 0
  echo "--net-softnet"
  [[ -n "$SOFTNET_BLOCK" ]] && echo "--net-softnet-block=$SOFTNET_BLOCK"
  return 0
}

# softnet_ready: Tart runs softnet (a packet filter) as root through its setuid bit. Without
# it, every VM start would fail in the non-interactive service; a Homebrew upgrade resets it.
softnet_ready() {
  local bin; bin="$(command -v softnet)" || return 1
  bin="$(readlink -f "$bin")"
  [[ "$(stat -f '%Su' "$bin")" == root && -u "$bin" ]]
}
SOFTNET_SETUP_HINT='sudo chown root "$(readlink -f "$(command -v softnet)")" && sudo chmod u+s "$(readlink -f "$(command -v softnet)")"'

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
    wait "$TART_PID" 2>/dev/null || true
    log "tart run $vm failed (attempt $attempt): $(tail -1 "$logfile")"
    TART_PID=""
    sleep $((attempt * 5))
  done
  return 1
}

# Stop and delete a VM, verifying it is gone. Only names in our namespace.
destroy_vm() {
  local vm="$1" i
  case "$vm" in "$RUNNER_NAME_PREFIX"-job-*|"$RUNNER_NAME_PREFIX"-smoke-*) ;; *) log "refusing to delete $vm"; return 1 ;; esac
  for i in 1 2 3; do
    vm_exists "$vm" || return 0
    run_bounded 30 tart stop --timeout 10 "$vm" >/dev/null 2>&1 || true
    run_bounded 60 tart delete "$vm" >/dev/null 2>&1 || true
  done
  vm_exists "$vm" && { log "could not delete VM $vm"; return 1; }
  return 0
}
