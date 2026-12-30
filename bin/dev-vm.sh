#!/usr/bin/env bash
# A persistent development VM (cloned from the golden VM) for building and testing
# this repo's own code, e.g. the tray app, without running it on the host.
# The repo is shared READ-ONLY into the guest and copied to ~/src there before each command.
#
#   bin/dev-vm.sh start            clone (once) + boot + install Blood in the guest
#   bin/dev-vm.sh run 'cmd ...'    sync the repo into the guest and run cmd in ~/src
#   bin/dev-vm.sh pull GUEST HOST  copy a file out of the guest (e.g. a built binary)
#   bin/dev-vm.sh stop | delete
#
# Counts against Apple's 2-VM limit; the dispatcher leaves that slot alone while it runs.
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=dev-vm
require_tools
DEV_VM="${DEV_VM:-gh-runner-dev}"
SHARE="/Volumes/My Shared Files/src"

start() {
  vm_exists "$DEV_VM" || { tart clone "$GOLDEN_VM" "$DEV_VM"; tart set "$DEV_VM" --random-mac; }
  if ! vm_running "$DEV_VM"; then
    # Detached from this shell so the VM outlives the command.
    TART_RUN_FLAGS+=(--dir "src:$ROOT_DIR:ro")
    boot_vm "$DEV_VM" "$LOG_DIR/$DEV_VM.tart.log" || die "dev VM failed to start"
    disown "$TART_PID" 2>/dev/null || true
  fi
  wait_for_agent "$DEV_VM" || die "guest agent did not come up"
  tart exec "$DEV_VM" /bin/bash -lc 'source ~/.zprofile 2>/dev/null
    export PATH="$HOME/.blood/bin:$HOME/.local/bin:$PATH"
    command -v blood >/dev/null || curl -fsSL https://blood-lang.org/install.sh | sh
    export PATH="$HOME/.blood/bin:$HOME/.local/bin:$PATH"
    echo "blood: $(command -v blood) $(blood --version 2>&1 | head -1)"'
  log "Dev VM $DEV_VM is up ($(tart ip "$DEV_VM"))"
}

run() {
  vm_running "$DEV_VM" || die "dev VM not running: bin/dev-vm.sh start"
  # The sources go in as a tar stream on stdin: the shared folder can serve stale file
  # contents for a few seconds after an edit.
  tar -C "$ROOT_DIR" -cf - --exclude .git --exclude logs --exclude config.env \
      --exclude '*/.blood-out' --exclude 'apps/*/build' --exclude .blood . \
    | tart exec -i "$DEV_VM" /bin/bash -lc '
    source ~/.zprofile 2>/dev/null; export PATH="$HOME/.blood/bin:$HOME/.local/bin:$PATH"
    mkdir -p ~/src && cd ~/src && find . -mindepth 1 -maxdepth 1 ! -name .blood ! -name "*.lock" -exec rm -rf {} + 2>/dev/null
    tar -xf - && eval "$1"' _ "$1"
}

case "${1:-}" in
  start)  start ;;
  run)    run "${2:?command}" ;;
  pull)   tart exec "$DEV_VM" /bin/cat "${2:?guest path}" >"${3:?host path}" ;;
  stop)   tart stop "$DEV_VM" ;;
  delete) tart stop "$DEV_VM" >/dev/null 2>&1 || true; tart delete "$DEV_VM" ;;
  *)      sed -n '2,12p' "$0"; exit 1 ;;
esac
