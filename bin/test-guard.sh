#!/usr/bin/env bash
# Test the in-VM guard (guest/job-started-hook.sh) in a throwaway VM, installed the
# same way a job slot (apps/tray/slot.blood) installs it. No GitHub involved.
#   allowed actor + push                                   -> allowed
#   outsider + fork pull_request, gate verified (FORK_OK)  -> allowed
#   allowed actor + pull_request_target                     -> denied, and the VM powers off
# (A denial powers the VM off, so it is the last case.)
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=test-guard
require_tools
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing"

VM_NAME="${RUNNER_NAME_PREFIX}-smoke-guard-$RANDOM"
CLONED=""
trap 'set +e; [[ -n "$CLONED" ]] && destroy_vm "$VM_NAME"; [[ -n "$TART_PID" ]] && wait "$TART_PID" 2>/dev/null' EXIT
CLONED=1
tart clone "$GOLDEN_VM" "$VM_NAME"; tart set "$VM_NAME" --random-mac
boot_vm "$VM_NAME" "$LOG_DIR/$VM_NAME.tart.log" || die "VM failed to start"
wait_for_agent "$VM_NAME" || die "guest agent did not come up"

HOOK=/Users/admin/.runner-guard/job-started.sh
run_bounded 30 tart exec -i "$VM_NAME" /bin/bash -c 'mkdir -p "$(dirname "$1")" && cat >"$1" && chmod 755 "$1"' _ "$HOOK" \
  <"$ROOT_DIR/guest/job-started-hook.sh" || die "install failed"
want="$(shasum -a 256 <"$ROOT_DIR/guest/job-started-hook.sh" | awk '{print $1}')"
have="$(run_bounded 30 tart exec "$VM_NAME" /bin/bash -c 'shasum -a 256 <"$1"' _ "$HOOK" | awk '{print $1}')"
[[ "$want" == "$have" ]] || die "hook not installed intact"
log "hook installed intact ($have)"

# case NAME EXPECT(0|1) ACTOR EVENT HEAD_REPO FORK_OK
fails=0
case_() {
  local name="$1" expect="$2" actor="$3" event="$4" head="$5" fork_ok="$6" rc=0
  tart exec "$VM_NAME" /bin/bash -c '
    printf "{\"pull_request\":{\"head\":{\"repo\":{\"full_name\":\"%s\"}}}}" "$4" > /tmp/event.json
    /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin \
      GITHUB_TRIGGERING_ACTOR="$2" GITHUB_EVENT_NAME="$3" GITHUB_REPOSITORY=owner/repo \
      GITHUB_EVENT_PATH=/tmp/event.json GITHUB_RUN_ID=42 \
      RUNNER_ALLOWED_ACTORS="$1" RUNNER_ALLOW_APPROVED_FORK_PRS="$5" \
      /bin/bash --noprofile --norc -e -o pipefail "'"$HOOK"'"' \
    _ "$ALLOWED_ACTORS" "$actor" "$event" "$head" "$fork_ok" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" == "$expect" ]]; then log "ok   $name (exit $rc)"; else log "FAIL $name (exit $rc, want $expect)"; fails=$((fails + 1)); fi
}
first_allowed="${ALLOWED_ACTORS%% *}"
case_ "allowed actor, push"                   0 "$first_allowed" push         owner/repo   false
case_ "outsider fork PR, gate verified"       0 "outsider"       pull_request outsider/repo true
case_ "allowed actor, pull_request_target"    1 "$first_allowed" pull_request_target owner/repo false

# The pull_request_target denial above already began powering the VM off; that is the
# last check: the VM must go down on its own.
for _ in $(seq 1 30); do vm_running "$VM_NAME" || break; sleep 2; done
if vm_running "$VM_NAME"; then log "FAIL denied job did not power the VM off"; fails=$((fails + 1))
else log "ok   denied job powered the VM off"; fi
TART_PID=""

(( fails == 0 )) || die "$fails guard check(s) failed"
log "Guard test passed"
