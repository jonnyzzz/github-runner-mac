#!/usr/bin/env bash
# Install the dispatcher as a LaunchAgent that starts at login and restarts if it
# dies. It runs up to RUNNER_COUNT job VMs in parallel. A LaunchAgent (not a Daemon)
# because Virtualization.framework VMs run in the logged-in user's session.
#   bin/install-service.sh     install / reinstall
#   bin/install-service.sh -u  uninstall
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=service

AGENTS_DIR="$HOME/Library/LaunchAgents"
LABEL_PREFIX="dev.github-runner-mac.dispatcher"
mkdir -p "$AGENTS_DIR"

uninstall() {
  for plist in "$AGENTS_DIR/$LABEL_PREFIX".plist; do
    [[ -e "$plist" ]] || continue
    label="$(basename "$plist" .plist)"
    launchctl bootout "gui/$UID/$label" 2>/dev/null || true
    rm -f "$plist"
    log "Removed $label"
  done
}

uninstall
[[ "${1:-}" == "-u" ]] && exit 0

(( RUNNER_COUNT >= 1 && RUNNER_COUNT <= 2 )) || die "RUNNER_COUNT must be 1 or 2 (Apple limit: 2 macOS VMs per host)"
require_tools
vm_exists "$GOLDEN_VM" || die "golden VM $GOLDEN_VM missing: run bin/prepare-golden.sh"

label="$LABEL_PREFIX"
plist="$AGENTS_DIR/$label.plist"
cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$ROOT_DIR/bin/dispatcher.sh</string>
  </array>
  <key>WorkingDirectory</key><string>$ROOT_DIR</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>ExitTimeOut</key><integer>60</integer>
  <key>StandardOutPath</key><string>$LOG_DIR/dispatcher.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/dispatcher.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$UID" "$plist"
log "Installed and started $label (log: $LOG_DIR/dispatcher.log)"
