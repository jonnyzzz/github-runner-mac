#!/bin/bash
# Control surface for the tray app (and humans). Plain tab-separated output.
#
#   ctl.sh status            service state, then one line per busy slot
#   ctl.sh history [N]       last N builds, newest first
#   ctl.sh service on|off    install+start / stop+uninstall the dispatcher LaunchAgent
#   ctl.sh login on|off|status   start the tray app at login
#   ctl.sh install-tray APP  install a built tray .app to ~/Applications, enable login, launch it
#
# Output formats (TAB-separated):
#   status:  "service<TAB>on|off<TAB>pid"
#            "slot<TAB>N<TAB>booting|waiting|running<TAB>repo<TAB>job<TAB>since-epoch"
#   history: "build<TAB>finished-epoch<TAB>seconds<TAB>repo<TAB>workflow / job<TAB>result<TAB>url"
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=ctl

SERVICE_LABEL="dev.github-runner-mac.dispatcher"
TRAY_LABEL="dev.github-runner-mac.tray"
TRAY_PLIST="$HOME/Library/LaunchAgents/$TRAY_LABEL.plist"
APP_NAME="Runner Octopus"
APP_DIR="$HOME/Applications/$APP_NAME.app"
SUPPORT_DIR="$HOME/Library/Application Support/github-runner-mac"

service_pid() {
  launchctl print "gui/$UID/$SERVICE_LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" {print $3; exit}'
}

cmd_status() {
  local pid; pid="$(service_pid)"
  if launchctl print "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1; then
    printf 'service\ton\t%s\n' "${pid:-}"
  else
    printf 'service\toff\t\n'
  fi
  local f slot repo vm since state job log
  for f in "$LOG_DIR"/slot-*.state; do
    [[ -e "$f" ]] || continue
    slot="${f##*/slot-}"; slot="${slot%.state}"
    IFS=$'\t' read -r repo vm since <"$f" || continue
    log="$LOG_DIR/$vm.runner.log"
    job="$(sed -n 's/.*Running job: //p' "$log" 2>/dev/null | head -1 | tr -d '\t\r')"
    if [[ -n "$job" ]]; then state=running
    elif grep -q 'Listening for Jobs' "$log" 2>/dev/null; then state=waiting
    else state=booting; fi
    printf 'slot\t%s\t%s\t%s\t%s\t%s\n' "$slot" "$state" "$repo" "$job" "$since"
  done
}

cmd_history() {
  local n="${1:-15}"
  [[ "$n" =~ ^[0-9]+$ ]] || die "N must be a number"
  [[ -f "$LOG_DIR/history.jsonl" ]] || return 0
  tail -n "$n" "$LOG_DIR/history.jsonl" | tail -r | jq -r '
    [ "build", (.finished|tostring), ((.finished - .started)|tostring), .repo,
      ([.workflow, .job] | map(select(. != "")) | join(" / ") | if . == "" then "(no job)" else . end),
      .result, .url ] | map(gsub("\t"; " ")) | @tsv' 2>/dev/null || true
}

cmd_service() {
  case "${1:-}" in
    on)  "$ROOT_DIR/bin/install-service.sh" ;;
    off) "$ROOT_DIR/bin/install-service.sh" -u ;;
    *)   die "usage: ctl.sh service on|off" ;;
  esac
}

write_tray_plist() {
  local exe="$APP_DIR/Contents/MacOS/runner-octopus"
  mkdir -p "$(dirname "$TRAY_PLIST")"
  cat >"$TRAY_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$TRAY_LABEL</string>
  <key>ProgramArguments</key><array><string>$exe</string></array>
  <key>EnvironmentVariables</key>
  <dict><key>GITHUB_RUNNER_MAC_ROOT</key><string>$ROOT_DIR</string></dict>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
EOF
}

cmd_login() {
  case "${1:-status}" in
    # Only (re)writes the plist: it takes effect at the next login. Not loaded now,
    # because loading it would start a second copy next to the running tray app.
    on)     write_tray_plist; log "Tray app will start at login" ;;
    off)    rm -f "$TRAY_PLIST"; log "Tray app will not start at login" ;;
    status) if [[ -f "$TRAY_PLIST" ]]; then echo on; else echo off; fi ;;
    *)      die "usage: ctl.sh login on|off|status" ;;
  esac
}

cmd_install_tray() {
  local src="${1:?usage: ctl.sh install-tray PATH/TO/Runner Octopus.app}"
  [[ -x "$src/Contents/MacOS/runner-octopus" ]] || die "$src is not a Runner Octopus app bundle"
  mkdir -p "$HOME/Applications" "$SUPPORT_DIR"
  pkill -x runner-octopus 2>/dev/null || true
  rm -rf "$APP_DIR" && ditto "$src" "$APP_DIR"
  xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
  # Lets the app find this checkout when started from Finder instead of launchd.
  printf '%s\n' "$ROOT_DIR" >"$SUPPORT_DIR/root"
  write_tray_plist
  launchctl bootout "gui/$UID/$TRAY_LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$UID" "$TRAY_PLIST"
  log "Installed $APP_DIR; starts at login (toggle in its menu)"
}

case "${1:-}" in
  status)       cmd_status ;;
  history)      cmd_history "${2:-15}" ;;
  service)      cmd_service "${2:-}" ;;
  login)        cmd_login "${2:-status}" ;;
  install-tray) cmd_install_tray "${2:-}" ;;
  *)            sed -n '2,15p' "$0"; exit 1 ;;
esac
