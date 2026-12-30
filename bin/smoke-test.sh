#!/usr/bin/env bash
# Verify the VM lifecycle without touching GitHub: clone a throwaway VM from the
# golden VM, boot it, run a few commands INSIDE it, then delete it.
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=smoke
require_tools
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"

VM_NAME="${RUNNER_NAME_PREFIX}-smoke-$RANDOM"
TART_PID=""
trap 'set +e; [[ -n "$TART_PID" ]] && { tart stop --timeout 10 "$VM_NAME" >/dev/null 2>&1; wait "$TART_PID"; }; vm_exists "$VM_NAME" && tart delete "$VM_NAME" && log "Deleted $VM_NAME"' EXIT

t0=$SECONDS
tart clone "$GOLDEN_VM" "$VM_NAME"
tart set "$VM_NAME" --random-mac
log "Cloned in $((SECONDS - t0))s"
# shellcheck disable=SC2046
tart run "${TART_RUN_FLAGS[@]}" $(net_args) "$VM_NAME" >"$LOG_DIR/$VM_NAME.tart.log" 2>&1 &
TART_PID=$!
wait_for_agent "$VM_NAME" || die "guest agent did not come up"
log "Booted in $((SECONDS - t0))s, IP $(tart ip "$VM_NAME")"

tart exec "$VM_NAME" /bin/bash -lc '
  echo "guest: $(sw_vers -productName) $(sw_vers -productVersion) $(uname -m), user $(whoami), host $(hostname)"
  echo "cpus: $(sysctl -n hw.ncpu)  mem: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
  echo "runner: $('"$GUEST_RUNNER_DIR"'/config.sh --version)"
  echo "internet: $(curl -fsS -o /dev/null -w "%{http_code}" https://api.github.com)"
  touch ~/written-in-this-vm-only
'
log "Smoke test passed"
