#!/usr/bin/env bash
# One ephemeral job cycle for one repository:
#   1. ask GitHub for a just-in-time (single-use) runner config for REPO
#   2. clone a fresh VM from the golden VM (APFS copy-on-write, ~instant)
#   3. boot it headless, start the runner INSIDE the VM with the JIT config
#   4. the runner takes exactly one job and exits (or is killed after IDLE_TIMEOUT)
#   5. stop + delete the VM and drop the runner registration if it is still there
#
#   bin/run-once.sh SLOT owner/repo
source "$(dirname "$0")/../lib/common.sh"
SLOT="${1:?usage: run-once.sh SLOT owner/repo}"
REPO="${2:?usage: run-once.sh SLOT owner/repo}"
LOG_TAG="slot-$SLOT"
require_tools

vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"

HOST_ID="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
VM_NAME="${RUNNER_NAME_PREFIX}-${SLOT}-$(date +%Y%m%d-%H%M%S)-$RANDOM"
RUNNER_NAME="${RUNNER_NAME_PREFIX}-${HOST_ID}-${VM_NAME#"${RUNNER_NAME_PREFIX}"-}"
API="/repos/$REPO/actions/runners"
RUNNER_LOG="$LOG_DIR/$VM_NAME.runner.log"
# The dispatcher reads this link to tell "waiting for a job" from "running a job".
CURRENT_LINK="$LOG_DIR/slot-$SLOT.current"
RUNNER_ID=""
TART_PID=""
WATCH_PID=""

cleanup() {
  local rc=$?
  set +e
  [[ -n "$WATCH_PID" ]] && kill "$WATCH_PID" 2>/dev/null
  if [[ -n "$TART_PID" ]]; then
    tart stop --timeout 10 "$VM_NAME" >/dev/null 2>&1
    wait "$TART_PID" 2>/dev/null
  fi
  vm_exists "$VM_NAME" && tart delete "$VM_NAME" && log "Deleted VM $VM_NAME"
  if [[ -n "$RUNNER_ID" ]]; then
    # Ephemeral runners unregister themselves after the job; this covers crashes/idle kills.
    gh_api DELETE "$API/$RUNNER_ID" </dev/null >/dev/null 2>&1 && log "Removed leftover runner $RUNNER_ID"
  fi
  rm -f "$CURRENT_LINK"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

rm -f "$CURRENT_LINK"
: >"$RUNNER_LOG"
ln -s "$RUNNER_LOG" "$CURRENT_LINK"

log "[$REPO] Requesting JIT runner config as $RUNNER_NAME"
JIT_JSON="$(jq -n --arg name "$RUNNER_NAME" --arg labels "$RUNNER_LABELS" --argjson group "$RUNNER_GROUP_ID" \
  '{name: $name, runner_group_id: $group, labels: ($labels | split(",")), work_folder: "_work"}' \
  | gh_api POST "$API/generate-jitconfig" '{id: .runner.id, jit: .encoded_jit_config}')"
RUNNER_ID="$(jq -r .id <<<"$JIT_JSON")"

log "[$REPO] Cloning $GOLDEN_VM -> $VM_NAME"
tart clone "$GOLDEN_VM" "$VM_NAME"
tart set "$VM_NAME" --random-mac

# shellcheck disable=SC2046
tart run "${TART_RUN_FLAGS[@]}" $(net_args) "$VM_NAME" >"$LOG_DIR/$VM_NAME.tart.log" 2>&1 &
TART_PID=$!
wait_for_agent "$VM_NAME" || die "guest agent did not come up in ${BOOT_TIMEOUT}s"
log "[$REPO] VM $VM_NAME up ($(tart ip "$VM_NAME" 2>/dev/null || echo 'no ip')); starting runner in the guest"

# Idle watchdog: if no job is assigned within IDLE_TIMEOUT, stop the VM.
(
  deadline=$((SECONDS + IDLE_TIMEOUT))
  while (( SECONDS < deadline )); do
    grep -q 'Running job' "$RUNNER_LOG" 2>/dev/null && exit 0
    sleep 5
  done
  log "[$REPO] No job within ${IDLE_TIMEOUT}s; stopping $VM_NAME"
  tart stop --timeout 10 "$VM_NAME" >/dev/null 2>&1
) &
WATCH_PID=$!

# Install the job-started guard hook into this VM (see guest/job-started-hook.sh).
HOOK=/Users/admin/.runner-guard/job-started.sh
tart exec -i "$VM_NAME" /bin/bash -c 'mkdir -p "$(dirname "$1")" && cat >"$1" && chmod 755 "$1"' _ "$HOOK" \
  <"$ROOT_DIR/guest/job-started-hook.sh"

# The JIT config goes over stdin, so it never appears in the host's process list.
# Run in the background + wait, so SIGTERM triggers cleanup immediately.
(
  jq -r .jit <<<"$JIT_JSON" | tart exec -i "$VM_NAME" /usr/bin/env \
    ACTIONS_RUNNER_HOOK_JOB_STARTED="$HOOK" \
    RUNNER_ALLOWED_ACTORS="$ALLOWED_ACTORS" \
    RUNNER_ALLOW_APPROVED_FORK_PRS="$ALLOW_APPROVED_FORK_PRS" \
    /bin/bash -lc 'read -r JIT; source ~/.zprofile 2>/dev/null; export LANG=en_US.UTF-8; cd "$1" && exec ./run.sh --jitconfig "$JIT"' _ "$GUEST_RUNNER_DIR" \
    2>&1 | tee -a "$RUNNER_LOG" | sed -u "s|^|[slot-$SLOT] |" >&2
  exit "${PIPESTATUS[1]}"
) &
RC=0; wait $! || RC=$?
log "[$REPO] Runner exited with code $RC"
exit "$RC"
