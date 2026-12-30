#!/usr/bin/env bash
# Verify the VM lifecycle without touching GitHub: clone a throwaway VM from the
# golden VM, boot it, check it from INSIDE, then delete it.
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=smoke
require_tools
if [[ "$NET_MODE" == softnet ]] && ! softnet_ready; then die "softnet is not setuid root; run once: $SOFTNET_SETUP_HINT"; fi
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"

VM_NAME="${RUNNER_NAME_PREFIX}-smoke-$(date +%s)-$RANDOM"
vm_exists "$VM_NAME" && die "$VM_NAME already exists"
CLONED=""
trap 'set +e; [[ -n "$CLONED" ]] && destroy_vm "$VM_NAME" && log "Deleted $VM_NAME"
      [[ -n "$TART_PID" ]] && wait "$TART_PID" 2>/dev/null' EXIT

t0=$SECONDS
CLONED=1
tart clone "$GOLDEN_VM" "$VM_NAME"
tart set "$VM_NAME" --random-mac
log "Cloned in $((SECONDS - t0))s"
boot_vm "$VM_NAME" "$LOG_DIR/$VM_NAME.tart.log" || die "VM failed to start (see $LOG_DIR/$VM_NAME.tart.log)"
wait_for_agent "$VM_NAME" || die "guest agent did not come up"
log "Booted in $((SECONDS - t0))s, IP $(tart ip "$VM_NAME")"

tart exec "$VM_NAME" /bin/bash -lc '
  set -euo pipefail
  [[ "$(sysctl -n kern.hv_vmm_present)" == 1 ]] || { echo "not a VM"; exit 1; }
  echo "guest: $(sw_vers -productName) $(sw_vers -productVersion) $(uname -m), model $(sysctl -n hw.model)"
  echo "cpus: $(sysctl -n hw.ncpu)  mem: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
  v="$("$1/config.sh" --version)"; echo "runner: $v"
  code="$(curl -sS -o /dev/null -w "%{http_code}" https://api.github.com)"; echo "internet: $code"
  [[ "$code" == 200 ]] || exit 1
  free_gb=$(df -g / | tail -1 | awk "{print \$4}"); echo "disk: ${free_gb} GB free"
  [ "$free_gb" -ge 30 ] || { echo "disk: less than 30 GB free (grow it: VM_DISK_GB + bin/prepare-golden.sh)"; exit 1; }
  if nc -z -G 3 127.0.0.1 22 2>/dev/null; then echo "ssh: LISTENING (expected off)"; exit 1; else echo "ssh: off"; fi
  # What a job VM can reach besides the internet (softnet blocks these; nat does not).
  reach() { nc -z -G 3 "$1" "$2" >/dev/null 2>&1 && echo reachable || echo blocked; }
  echo "host 192.168.64.1:53: $(reach 192.168.64.1 53)  tailscale 100.100.100.100:53: $(reach 100.100.100.100 53)"
  if [[ "$2" == softnet && "$(reach 100.100.100.100 53)" == reachable ]]; then echo "softnet does not block 100.64.0.0/10"; exit 1; fi
  test ! -e ~/.runner-guard/job.json || { echo "leftover job data in golden"; exit 1; }
' _ "$GUEST_RUNNER_DIR" "$NET_MODE" || die "guest checks failed"
log "Smoke test passed"
