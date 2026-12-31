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
# A development tool: the runner itself is the Runner Octopus app.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$ROOT_DIR/logs"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
GOLDEN_VM=gh-runner-golden
DEV_VM="${DEV_VM:-gh-runner-dev}"
mkdir -p "$LOG_DIR"

log() { printf '%s [dev-vm] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
command -v tart >/dev/null || die "Tart is not installed"
vm_exists()  { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n)' >/dev/null; }
vm_running() { tart list --format json | jq -e --arg n "$1" 'any(.[]; .Name == $n and .State == "running")' >/dev/null; }

# Headless, no host clipboard/audio/USB; the repo shared read-only. Detached from this
# shell so the VM outlives the command. A start that dies within seconds is retried.
boot() {
  local attempt
  for attempt in 1 2 3; do
    nohup tart run --no-graphics --no-audio --no-clipboard --no-usb-accessories \
      --dir "src:$ROOT_DIR:ro" "$DEV_VM" >>"$LOG_DIR/$DEV_VM.tart.log" 2>&1 </dev/null &
    local pid=$!
    sleep 5
    kill -0 "$pid" 2>/dev/null && { disown "$pid" 2>/dev/null || true; return 0; }
    sleep $((attempt * 5))
  done
  return 1
}

wait_for_agent() {
  local deadline=$((SECONDS + 300))
  until tart exec "$DEV_VM" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) && vm_running "$DEV_VM" || return 1
    sleep 3
  done
}

start() {
  vm_exists "$DEV_VM" || { tart clone "$GOLDEN_VM" "$DEV_VM"; tart set "$DEV_VM" --random-mac; }
  vm_running "$DEV_VM" || boot || die "dev VM failed to start"
  wait_for_agent || die "guest agent did not come up"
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
  *)      sed -n '2,11p' "$0"; exit 1 ;;
esac
