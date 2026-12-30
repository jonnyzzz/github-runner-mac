#!/usr/bin/env bash
# Demand-driven dispatcher (the long-running service).
#
# Polls GITHUB_REPOS for queued jobs whose `runs-on` labels match RUNNER_LABELS.
# For each such job, if a slot is free (max RUNNER_COUNT), it starts
# bin/run-once.sh SLOT REPO: a fresh VM with a single-use runner for that repo.
# Runners still waiting for their job count as "pending", so one queued job
# never gets two VMs.
#
# Written for macOS /bin/bash 3.2 (no associative arrays).
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=dispatcher
require_tools
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"
(( RUNNER_COUNT >= 1 && RUNNER_COUNT <= 2 )) || die "RUNNER_COUNT must be 1 or 2"

# This process owns all "<prefix>-N-..." VMs: remove leftovers from a crash or reboot.
tart list --format json \
  | jq -r --arg p "${RUNNER_NAME_PREFIX}-" '.[] | select(.Source == "local" and (.Name | startswith($p))) | .Name' \
  | while read -r vm; do
      [[ "$vm" == "$GOLDEN_VM" ]] && continue
      log "Removing stale VM $vm"
      tart stop "$vm" >/dev/null 2>&1 || true
      tart delete "$vm" || true
    done
rm -f "$LOG_DIR"/slot-*.current

SLOT_PID=()   # index = slot number
SLOT_REPO=()

shutdown() {
  log "Stopping: terminating running slots"
  local i
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -n "${SLOT_PID[$i]:-}" ]] && kill -TERM "${SLOT_PID[$i]}" 2>/dev/null
  done
  wait
  exit 0
}
trap shutdown INT TERM

reap() {
  local i
  for i in $(seq 1 "$RUNNER_COUNT"); do
    local pid="${SLOT_PID[$i]:-}"
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null; local rc=$?
      log "Slot $i (${SLOT_REPO[$i]}) finished, rc=$rc"
      SLOT_PID[$i]=""; SLOT_REPO[$i]=""
    fi
  done
}

# Slots for REPO whose runner has not been assigned a job yet.
pending_for() {
  local repo="$1" i n=0
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -n "${SLOT_PID[$i]:-}" && "${SLOT_REPO[$i]}" == "$repo" ]] || continue
    grep -q 'Running job' "$LOG_DIR/slot-$i.current" 2>/dev/null || n=$((n + 1))
  done
  echo "$n"
}

free_slot() {
  local i
  for i in $(seq 1 "$RUNNER_COUNT"); do
    [[ -z "${SLOT_PID[$i]:-}" ]] && { echo "$i"; return 0; }
  done
  return 1
}

log "Serving: $GITHUB_REPOS | labels: $RUNNER_LABELS | slots: $RUNNER_COUNT | golden: $GOLDEN_VM"
while true; do
  reap
  if free_slot >/dev/null; then
    for repo in $GITHUB_REPOS; do
      queued="$(queued_jobs "$repo")" || { log "[$repo] API error while polling"; continue; }
      need=$(( queued - $(pending_for "$repo") ))
      while (( need > 0 )) && slot="$(free_slot)"; do
        log "[$repo] $queued queued job(s) for our labels -> slot $slot"
        "$ROOT_DIR/bin/run-once.sh" "$slot" "$repo" &
        SLOT_PID[$slot]=$!; SLOT_REPO[$slot]="$repo"
        need=$((need - 1))
      done
      free_slot >/dev/null || break
    done
  fi
  # `sleep & wait` keeps SIGTERM responsive.
  sleep "$POLL_INTERVAL" & wait $! 2>/dev/null || true
done
