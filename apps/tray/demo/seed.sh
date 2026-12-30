#!/usr/bin/env bash
# Puts a checkout into a "service on, one job running, recent builds" state, so the
# Runner Octopus menu can be screenshotted for the README. CI-only: it refuses to run
# outside a VM because it installs a stand-in LaunchAgent under the service's label.
#
#   apps/tray/demo/seed.sh ROOT     ROOT: checkout that the tray app is pointed at
set -euo pipefail
[[ "$(sysctl -n kern.hv_vmm_present)" == 1 ]] || { echo "seed.sh: only inside a VM" >&2; exit 1; }
root="$1"; here="$(cd "$(dirname "$0")" && pwd)"
logs="$root/logs"; mkdir -p "$logs"
now="$(date +%s)"

# Recent builds: real records from this runner (public runs, public repos), shifted so
# the newest one finished 20 minutes ago.
shift_by=$(( now - 1200 - $(tail -1 "$here/history.jsonl" | jq .finished) ))
jq -c --argjson d "$shift_by" '.started += $d | .finished += $d' "$here/history.jsonl" >"$logs/history.jsonl"

# One slot running a redvig job for 12 minutes.
vm=ghr-job-1-demo
printf 'jonnyzzz/redvig\t%s\t%s\n' "$vm" $(( now - 725 )) >"$logs/slot-1.state"
printf '2026-12-30 20:21:42Z: Listening for Jobs\n2026-12-30 20:21:44Z: Running job: cli (aarch64-apple-darwin)\n' >"$logs/$vm.runner.log"

# "Service on": a stand-in agent under the dispatcher's label; "Start at login": checked.
label=dev.github-runner-mac.dispatcher
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$(dirname "$plist")"
cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/sleep</string><string>3600</string></array>
</dict></plist>
PLIST
launchctl bootstrap "gui/$UID" "$plist"
touch "$HOME/Library/LaunchAgents/dev.github-runner-mac.tray.plist"
