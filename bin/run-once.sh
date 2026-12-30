#!/usr/bin/env bash
# One ephemeral job cycle for one repository:
#   1. ask GitHub for a just-in-time (single-use) runner config for REPO
#   2. clone a fresh VM from the golden VM (APFS copy-on-write, ~instant)
#   3. boot it headless, start the runner INSIDE the VM with the JIT config
#   4. the runner takes exactly one job and exits; the VM is stopped after
#      IDLE_TIMEOUT without a job, or JOB_TIMEOUT in total
#   5. record the build, stop + delete the VM, drop the runner registration
#
#   bin/run-once.sh SLOT owner/repo [fork-ok: true|false]
source "$(dirname "$0")/../lib/common.sh"
SLOT="${1:?usage: run-once.sh SLOT owner/repo [true|false]}"
REPO="${2:?usage: run-once.sh SLOT owner/repo [true|false]}"
FORK_OK="${3:-false}"
LOG_TAG="slot-$SLOT"
require_tools

vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"

HOST_ID="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
VM_NAME="${JOB_VM_PREFIX}${SLOT}-$(date +%Y%m%d-%H%M%S)-$RANDOM"
RUNNER_NAME="${RUNNER_NAME_PREFIX}-${HOST_ID}-${VM_NAME#"${JOB_VM_PREFIX}"}"
API="/repos/$REPO/actions/runners"
RUNNER_LOG="$LOG_DIR/$VM_NAME.runner.log"
# The dispatcher and ctl.sh read these to show/track the slot.
CURRENT_LINK="$LOG_DIR/slot-$SLOT.current"
STATE_FILE="$LOG_DIR/slot-$SLOT.state"
HISTORY="$LOG_DIR/history.jsonl"
STARTED_AT="$(date +%s)"
JIT_JSON=""
RUNNER_ID=""
CLONED=""
WATCH_PID=""
EXEC_PID=""

# Append one line to the build history. Everything from the guest is untrusted:
# only a numeric run id is kept (the URL is built here) and texts are cut short.
record_history() {
  local rc="$1" job_json="" result job_started
  if [[ -n "$TART_PID" ]]; then
    job_json="$(run_bounded 15 tart exec "$VM_NAME" /bin/cat /Users/admin/.runner-guard/job.json 2>/dev/null | head -c 4096 || true)"
  fi
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$job_json" || job_json='{}'
  result="$(sed -n 's/.*Job .* completed with result: \([A-Za-z]*\).*/\1/p' "$RUNNER_LOG" 2>/dev/null | tail -1)"
  if [[ "$(jq -r '.allowed // ""' <<<"$job_json")" == "false" ]]; then result="Denied"
  elif [[ -z "$result" ]]; then
    if grep -q 'Running job' "$RUNNER_LOG" 2>/dev/null; then result="Interrupted"
    elif [[ -z "$TART_PID" ]]; then result="VMFailed"
    else result="NoJob"; fi
  fi
  job_started="$(sed -n 's/^\([0-9-]* [0-9:]*Z\): Running job.*/\1/p' "$RUNNER_LOG" 2>/dev/null | head -1)"
  jq -cn --argjson g "$job_json" --arg repo "$REPO" --arg vm "$VM_NAME" --arg result "$result" \
     --argjson started "$STARTED_AT" --argjson finished "$(date +%s)" --argjson rc "$rc" \
     --arg job_started "$job_started" '
    def clean: tostring | gsub("[\u0000-\u001f\u007f]"; " ") | .[0:120];
    ($g.run_id // "" | tostring) as $id
    | { started: $started, finished: $finished, repo: $repo, vm: $vm, result: $result, rc: $rc,
        job_started: $job_started,
        run_id: (if ($id | test("^[0-9]{1,20}$")) then $id else "" end),
        url: (if ($id | test("^[0-9]{1,20}$")) then "https://github.com/\($repo)/actions/runs/\($id)" else "" end),
        workflow: ($g.workflow // "" | clean), job: ($g.job // "" | clean),
        event: ($g.event // "" | clean), actor: ($g.actor // "" | clean), ref: ($g.ref // "" | clean) }' \
    >>"$HISTORY" 2>/dev/null || true
}

# Stopped (the dispatcher's "Stop now", or a timeout) while the runner is working: stop
# the runner inside the VM first. On SIGINT it cancels its job and reports that to
# GitHub, so the job ends at once instead of hanging until GitHub gives up on a runner
# that vanished with its VM.
stop_runner_in_guest() {
  [[ -n "$EXEC_PID" && -n "$TART_PID" ]] || return 0
  kill -0 "$EXEC_PID" 2>/dev/null || return 0
  grep -q 'Running job' "$RUNNER_LOG" 2>/dev/null || return 0
  log "[$REPO] Stopping the runner in $VM_NAME, so it reports its job as cancelled"
  run_bounded 15 tart exec "$VM_NAME" /usr/bin/pkill -INT -f Runner.Listener >/dev/null 2>&1
  local i
  for i in $(seq 1 30); do kill -0 "$EXEC_PID" 2>/dev/null || return 0; sleep 1; done
  log "[$REPO] The runner did not stop within 30 s"
}

cleanup() {
  local rc=$?
  set +e
  [[ -n "$WATCH_PID" ]] && kill "$WATCH_PID" 2>/dev/null
  stop_runner_in_guest
  [[ -n "$JIT_JSON" ]] && record_history "$rc"
  if [[ -n "$CLONED" ]]; then
    destroy_vm "$VM_NAME" && log "Deleted VM $VM_NAME"
  fi
  [[ -n "$TART_PID" ]] && { kill "$TART_PID" 2>/dev/null; wait "$TART_PID" 2>/dev/null; }
  [[ -n "$EXEC_PID" ]] && { kill "$EXEC_PID" 2>/dev/null; wait "$EXEC_PID" 2>/dev/null; }
  if [[ -n "$RUNNER_ID" ]]; then
    # Ephemeral runners unregister themselves after the job; this covers crashes/kills.
    gh_api DELETE "$API/$RUNNER_ID" </dev/null >/dev/null 2>&1 && log "Removed runner registration $RUNNER_ID"
  fi
  rm -f "$STATE_FILE" "$CURRENT_LINK"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

rm -f "$CURRENT_LINK"
: >"$RUNNER_LOG"
ln -s "$RUNNER_LOG" "$CURRENT_LINK"
printf '%s\t%s\t%s\t%s\n' "$REPO" "$VM_NAME" "$STARTED_AT" "$RUNNER_NAME" >"$STATE_FILE"

vm_exists "$VM_NAME" && die "VM $VM_NAME already exists; not touching it"

log "[$REPO] Requesting JIT runner config as $RUNNER_NAME"
JIT_JSON="$(jq -n --arg name "$RUNNER_NAME" --arg labels "$RUNNER_LABELS" --argjson group "$RUNNER_GROUP_ID" \
  '{name: $name, runner_group_id: $group, labels: ($labels | split(",")), work_folder: "_work"}' \
  | gh_api POST "$API/generate-jitconfig" '{id: .runner.id, jit: .encoded_jit_config}')"
RUNNER_ID="$(jq -r .id <<<"$JIT_JSON")"

log "[$REPO] Cloning $GOLDEN_VM -> $VM_NAME"
CLONED=1
tart clone "$GOLDEN_VM" "$VM_NAME"
tart set "$VM_NAME" --random-mac

boot_vm "$VM_NAME" "$LOG_DIR/$VM_NAME.tart.log" || die "VM $VM_NAME failed to start (see $LOG_DIR/$VM_NAME.tart.log)"
wait_for_agent "$VM_NAME" || die "guest agent did not come up in ${BOOT_TIMEOUT}s"
log "[$REPO] VM $VM_NAME up ($(tart ip "$VM_NAME" 2>/dev/null || echo 'no ip')); starting runner in the guest"

# Install the job-started guard hook into this VM (see guest/job-started-hook.sh).
HOOK=/Users/admin/.runner-guard/job-started.sh
run_bounded 30 tart exec -i "$VM_NAME" /bin/bash -c 'mkdir -p "$(dirname "$1")" && cat >"$1" && chmod 755 "$1"' _ "$HOOK" \
  <"$ROOT_DIR/guest/job-started-hook.sh" || die "could not install the guard hook"
# Fail closed: an empty or altered hook would let every job through.
want="$(shasum -a 256 <"$ROOT_DIR/guest/job-started-hook.sh" | awk '{print $1}')"
have="$(run_bounded 30 tart exec "$VM_NAME" /bin/bash -c 'shasum -a 256 <"$1"' _ "$HOOK" | awk '{print $1}')"
[[ -n "$want" && "$want" == "$have" ]] || die "guard hook in the VM does not match (want $want, have ${have:-none})"

# Watchdog: stop the VM if no job is assigned within IDLE_TIMEOUT, or when the whole
# cycle exceeds JOB_TIMEOUT.
(
  idle_deadline=$((SECONDS + IDLE_TIMEOUT)); hard_deadline=$((SECONDS + JOB_TIMEOUT))
  while (( SECONDS < hard_deadline )); do
    if (( SECONDS >= idle_deadline )) && ! grep -q 'Running job' "$RUNNER_LOG" 2>/dev/null; then
      log "[$REPO] No job within ${IDLE_TIMEOUT}s; stopping $VM_NAME"; break
    fi
    sleep 5
  done
  (( SECONDS >= hard_deadline )) && log "[$REPO] JOB_TIMEOUT ${JOB_TIMEOUT}s reached; stopping $VM_NAME"
  run_bounded 30 tart stop --timeout 10 "$VM_NAME" >/dev/null 2>&1
) &
WATCH_PID=$!

# The JIT config goes over stdin into the runner's environment
# (ACTIONS_RUNNER_INPUT_JITCONFIG, which the runner clears on start), so it appears in
# neither the host's nor the guest's process arguments.
(
  jq -r .jit <<<"$JIT_JSON" | tart exec -i "$VM_NAME" /usr/bin/env \
    ACTIONS_RUNNER_HOOK_JOB_STARTED="$HOOK" \
    RUNNER_ALLOWED_ACTORS="$ALLOWED_ACTORS" \
    RUNNER_ALLOW_APPROVED_FORK_PRS="$FORK_OK" \
    /bin/bash -lc 'IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG; export ACTIONS_RUNNER_INPUT_JITCONFIG
      source ~/.zprofile 2>/dev/null; export LANG=en_US.UTF-8; cd "$1" && exec ./run.sh' _ "$GUEST_RUNNER_DIR" \
    2>&1 | tee -a "$RUNNER_LOG" | sed -u "s|^|[slot-$SLOT] |" >&2
  exit "${PIPESTATUS[1]}"
) &
EXEC_PID=$!
RC=0; wait "$EXEC_PID" || RC=$?
EXEC_PID=""
log "[$REPO] Runner exited with code $RC"
exit "$RC"
