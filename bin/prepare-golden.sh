#!/usr/bin/env bash
# Build (or refresh) the golden VM that every job VM is cloned from.
#
#   bin/prepare-golden.sh            refresh the golden VM (create it if missing)
#   bin/prepare-golden.sh --rebuild  re-pull BASE_IMAGE and build the golden VM from it
#
# The refresh never touches the live golden VM: it clones a staging VM, boots it, runs
# guest/refresh-guest.sh INSIDE it (latest Actions runner, SSH/Screen Sharing off),
# validates it, shuts it down, and only then replaces the golden VM with it.
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=golden
require_tools

STAGING="${GOLDEN_VM}-staging"
SOURCE="$GOLDEN_VM"
if [[ "${1:-}" == "--rebuild" ]] || ! vm_exists "$GOLDEN_VM"; then
  tart pull "$BASE_IMAGE"
  SOURCE="$BASE_IMAGE"
fi

if vm_exists "$STAGING"; then tart stop "$STAGING" >/dev/null 2>&1 || true; tart delete "$STAGING"; fi
TART_PID=""
trap 'set +e; [[ -n "$TART_PID" ]] && { tart stop --timeout 30 "$STAGING" >/dev/null 2>&1; wait "$TART_PID" 2>/dev/null; }
      vm_exists "$STAGING" && tart delete "$STAGING"' EXIT

log "Cloning $SOURCE -> $STAGING"
tart clone "$SOURCE" "$STAGING"
tart set "$STAGING" --cpu "$VM_CPU" --memory "$VM_MEMORY_MB"
[[ -n "$VM_DISK_GB" ]] && tart set "$STAGING" --disk-size "$VM_DISK_GB"

log "Booting $STAGING to refresh the guest"
boot_vm "$STAGING" "$LOG_DIR/golden-run.log" || die "VM $STAGING failed to start (see $LOG_DIR/golden-run.log)"
wait_for_agent "$STAGING" || die "guest agent did not come up (see $LOG_DIR/golden-run.log)"

# The script is piped over stdin and executed by bash *inside the guest*.
tart exec -i "$STAGING" /bin/bash -s -- "$GUEST_RUNNER_DIR" < "$ROOT_DIR/guest/refresh-guest.sh" \
  || die "guest refresh failed; the golden VM was not changed"

log "Shutting down $STAGING"
tart stop --timeout 60 "$STAGING"
wait "$TART_PID" 2>/dev/null || true
TART_PID=""

# Promote. A job starting in this instant finds no golden VM and is retried by the dispatcher.
vm_exists "$GOLDEN_VM" && tart delete "$GOLDEN_VM"
tart rename "$STAGING" "$GOLDEN_VM"
log "Golden VM $GOLDEN_VM is ready"
