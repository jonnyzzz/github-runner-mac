#!/usr/bin/env bash
# Demand-driven dispatcher (the long-running service).
#
# Polls GITHUB_REPOS for queued jobs that ask for REQUIRED_LABEL and whose run may use
# this Mac (see allowed_run_ids in lib/common.sh). For each such job, if a slot is free
# (max RUNNER_COUNT, and at most 2 macOS VMs on the host in total), it starts
# bin/run-once.sh SLOT REPO FORK_OK: a fresh VM with a single-use runner for that repo.
# Runners still waiting for their job count as "pending", so one queued job never gets
# two VMs. A runner that just took its job stays "pending" for ASSIGN_GRACE seconds,
# because the API keeps reporting that job as queued for a while after assignment.
#
# Written for macOS /bin/bash 3.2 (no associative arrays).
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=dispatcher
require_tools
if [[ "$NET_MODE" == softnet ]] && ! softnet_ready; then
  die "NET_MODE=softnet, but softnet is not setuid root (a Homebrew upgrade resets it). Run once: $SOFTNET_SETUP_HINT"
fi
(( RUNNER_COUNT >= 1 && RUNNER_COUNT <= 2 )) || die "RUNNER_COUNT must be 1 or 2"

# One dispatcher per checkout.
LOCK_DIR="$LOG_DIR/dispatcher.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  other="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$other" ]] && kill -0 "$other" 2>/dev/null; then die "another dispatcher is running (pid $other)"; fi
  rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR"
fi
echo $$ >"$LOCK_DIR/pid"

HOST_ID="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
REPOS=($GITHUB_REPOS)
REPO_FORK_OK=()   # index = position in REPOS
SLOT_PID=()       # index = slot number
SLOT_REPO=()
SLOT_ASSIGNED=()  # index = slot number; $SECONDS when its runner was first seen running a job
ASSIGN_GRACE=60

# Job VMs left behind by a crash, reboot or forced kill. Only our namespace is touched.
sweep_vms() {
  local vm
  tart list --format json \
    | jq -r --arg p "$JOB_VM_PREFIX" '.[] | select(.Source == "local" and (.Name | startswith($p))) | .Name' \
    | while read -r vm; do log "Removing stale VM $vm"; destroy_vm "$vm" || true; done
}

# Offline runner registrations of this host that no live slot owns (e.g. after a crash
# between generate-jitconfig and the VM start).
sweep_runners() {
  local repo
  for repo in "${REPOS[@]}"; do
    gh_get "/repos/$repo/actions/runners?per_page=100" \
      ".runners[] | select(.status == \"offline\" and (.name | startswith(\"${RUNNER_NAME_PREFIX}-${HOST_ID}-\"))) | .id" 2>/dev/null \
      | while read -r id; do
          [[ "$id" =~ ^[0-9]+$ ]] || continue
          gh_api DELETE "/repos/$repo/actions/runners/$id" </dev/null >/dev/null 2>&1 \
            && log "[$repo] Removed stale runner registration $id"
        done
  done
}

refresh_fork_gate() {
  local i
  for i in "${!REPOS[@]}"; do
    if fork_prs_verified "${REPOS[$i]}"; then REPO_FORK_OK[$i]=true; else REPO_FORK_OK[$i]=false; fi
  done
  local summary=""
  for i in "${!REPOS[@]}"; do summary="$summary ${REPOS[$i]}=${REPO_FORK_OK[$i]}"; done
  log "Fork PRs served (approval gate verified):$summary"
}

shutdown() {
  log "Stopping: terminating running slots"
  local i
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -n "${SLOT_PID[$i]:-}" ]] && kill -TERM "${SLOT_PID[$i]}" 2>/dev/null || true
  done
  wait || true
  rm -rf "$LOCK_DIR"
  exit 0
}
trap shutdown INT TERM
trap 'rm -rf "$LOCK_DIR"' EXIT

reap() {
  local i pid rc
  for i in $(seq 1 "$RUNNER_COUNT"); do
    pid="${SLOT_PID[$i]:-}"
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      rc=0; wait "$pid" 2>/dev/null || rc=$?
      log "Slot $i (${SLOT_REPO[$i]:-}) finished, rc=$rc"
      SLOT_PID[$i]=""; SLOT_REPO[$i]=""; SLOT_ASSIGNED[$i]=""
    fi
  done
}

# Records when each slot's runner took its job. Runs in the main shell (pending_for
# runs in a subshell, so it can only read SLOT_ASSIGNED).
note_assignments() {
  local i
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -n "${SLOT_PID[$i]:-}" && -z "${SLOT_ASSIGNED[$i]:-}" ]] || continue
    grep -q 'Running job' "$LOG_DIR/slot-$i.current" 2>/dev/null && SLOT_ASSIGNED[$i]=$SECONDS
  done
  return 0
}

# Slots for REPO whose runner has no job yet, or took it less than ASSIGN_GRACE seconds
# ago (so its job may still be listed as queued).
pending_for() {
  local repo="$1" i n=0
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -n "${SLOT_PID[$i]:-}" && "${SLOT_REPO[$i]:-}" == "$repo" ]] || continue
    if [[ -z "${SLOT_ASSIGNED[$i]:-}" ]] || (( SECONDS - SLOT_ASSIGNED[$i] < ASSIGN_GRACE )); then
      n=$((n + 1))
    fi
  done
  echo "$n"
}

# Running VMs this dispatcher doesn't own (e.g. bin/dev-vm.sh); they count against
# Apple's limit of 2 concurrent macOS VMs per host.
foreign_vms() {
  tart list --format json | jq --arg p "$JOB_VM_PREFIX" \
    '[.[] | select(.State == "running" and (.Name | startswith($p) | not))] | length'
}

free_slot() {
  local i busy=0 foreign
  for i in $(seq 1 "$RUNNER_COUNT"); do [[ -n "${SLOT_PID[$i]:-}" ]] && busy=$((busy + 1)); done
  foreign="$(foreign_vms 2>/dev/null || echo 2)"
  (( busy + foreign < 2 )) || return 1
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -z "${SLOT_PID[$i]:-}" ]] && { echo "$i"; return 0; }
  done
  return 1
}

sweep_vms
rm -f "$LOG_DIR"/slot-*.current "$LOG_DIR"/slot-*.state
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"
sweep_runners
refresh_fork_gate
last_maintenance=$SECONDS

log "Serving: ${REPOS[*]} | actors: $ALLOWED_ACTORS | label: $REQUIRED_LABEL | slots: $RUNNER_COUNT | net: $NET_MODE"
while true; do
  reap
  note_assignments
  if (( SECONDS - last_maintenance > 600 )); then
    refresh_fork_gate
    sweep_runners
    last_maintenance=$SECONDS
  fi
  if free_slot >/dev/null; then
    for i in "${!REPOS[@]}"; do
      repo="${REPOS[$i]}"; fork_ok="${REPO_FORK_OK[$i]:-false}"
      queued="$(queued_jobs "$repo" "$fork_ok")" || { log "[$repo] API error while polling"; continue; }
      need=$(( queued - $(pending_for "$repo") ))
      while (( need > 0 )) && slot="$(free_slot)"; do
        log "[$repo] $queued queued job(s) for us -> slot $slot"
        "$ROOT_DIR/bin/run-once.sh" "$slot" "$repo" "$fork_ok" &
        SLOT_PID[$slot]=$!; SLOT_REPO[$slot]="$repo"; SLOT_ASSIGNED[$slot]=""
        need=$((need - 1))
      done
      free_slot >/dev/null || break
    done
  fi
  # `sleep & wait` keeps SIGTERM responsive.
  sleep "$POLL_INTERVAL" & wait $! 2>/dev/null || true
done
