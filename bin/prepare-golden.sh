#!/usr/bin/env bash
# Build (or refresh) the golden VM that every job VM is cloned from.
#
#   bin/prepare-golden.sh            create the golden VM if missing, then refresh it
#   bin/prepare-golden.sh --rebuild  re-pull BASE_IMAGE and recreate the golden VM
#
# "Refresh" boots the golden VM once and, inside the guest, updates the GitHub
# Actions runner to the latest release so job VMs don't self-update on every job.
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=golden
require_tools

if [[ "${1:-}" == "--rebuild" ]]; then
  tart pull "$BASE_IMAGE"
  vm_exists "$GOLDEN_VM" && tart delete "$GOLDEN_VM"
fi

if ! vm_exists "$GOLDEN_VM"; then
  log "Cloning $BASE_IMAGE -> $GOLDEN_VM"
  tart clone "$BASE_IMAGE" "$GOLDEN_VM"
fi

tart set "$GOLDEN_VM" --cpu "$VM_CPU" --memory "$VM_MEMORY_MB"
[[ -n "$VM_DISK_GB" ]] && tart set "$GOLDEN_VM" --disk-size "$VM_DISK_GB"

vm_running "$GOLDEN_VM" && die "$GOLDEN_VM is running; stop it first"

log "Booting $GOLDEN_VM to refresh the guest"
boot_vm "$GOLDEN_VM" "$LOG_DIR/golden-run.log" || die "VM $GOLDEN_VM failed to start (see $LOG_DIR/golden-run.log)"
trap 'tart stop "$GOLDEN_VM" >/dev/null 2>&1 || true; wait "$TART_PID" 2>/dev/null || true' EXIT

wait_for_agent "$GOLDEN_VM" || die "guest agent did not come up (see $LOG_DIR/golden-run.log)"

# The script is piped over stdin and executed by bash *inside the guest*.
tart exec -i "$GOLDEN_VM" /bin/bash -s -- "$GUEST_RUNNER_DIR" < "$ROOT_DIR/guest/refresh-guest.sh"

log "Shutting down $GOLDEN_VM"
# Graceful stop (guest already ran `sync`); forced only after the timeout.
tart stop --timeout 60 "$GOLDEN_VM"
log "Golden VM $GOLDEN_VM is ready"
