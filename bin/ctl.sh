#!/bin/bash
# Control surface for the tray app (and humans). Plain tab-separated output.
#
#   ctl.sh status            service state, then one line per busy slot
#   ctl.sh history [N]       last N builds, newest first
#   ctl.sh service on|off    install+start / stop+uninstall the dispatcher LaunchAgent
#   ctl.sh restart           restart the dispatcher once running jobs finish (new config)
#   ctl.sh login on|off|status   start the tray app at login
#   ctl.sh install-tray APP  install a built tray .app to ~/Applications, enable login, launch it
#   ctl.sh menu              the tray menu, ready to render (see below)
#   ctl.sh badge             status icon key: off | g, r, i per runner (see cmd_badge)
#   ctl.sh do TAG            run the menu action with that tag
#
# Output formats (TAB-separated):
#   status:  "service<TAB>on|off<TAB>pid"
#            "slot<TAB>N<TAB>booting|waiting|running<TAB>repo<TAB>job<TAB>since-epoch"
#   history: "build<TAB>finished-epoch<TAB>seconds<TAB>repo<TAB>workflow / job<TAB>result<TAB>url"
#   menu:    "title<TAB>text" (disabled line), "sep", "action<TAB>tag<TAB>text<TAB>checked(0|1)",
#            "link<TAB>text<TAB>https-url"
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
    IFS=$'\t' read -r repo vm since _ <"$f" || continue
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

# Restarting the dispatcher stops its slots and kills their jobs, so drain first: the
# dispatcher starts no new VMs while logs/drain exists (the new one removes it), and the
# restart waits until no slot is left.
cmd_restart() {
  launchctl print "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1 || die "the service is off: bin/ctl.sh service on"
  touch "$LOG_DIR/drain"
  sleep $((POLL_INTERVAL + 5))   # a dispatch already under way gets to write its slot state
  local n
  while n="$(cmd_status | grep -c '^slot' || true)"; (( n > 0 )); do
    log "Waiting for $n slot(s) to finish; no new jobs start meanwhile"
    sleep 15
  done
  launchctl print "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1 \
    || die "the service stopped while waiting (bin/ctl.sh service off, or switched off under System Settings > Login Items)"
  launchctl kickstart -k "gui/$UID/$SERVICE_LABEL" || die "launchctl kickstart failed"
  log "Dispatcher restarted"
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

human_duration() {
  local s="$1"
  if (( s >= 3600 )); then printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  elif (( s >= 60 )); then printf '%dm %02ds' $((s / 60)) $((s % 60))
  else printf '%ds' "$s"; fi
}

result_mark() {
  case "$1" in
    Succeeded) echo "✅" ;; Failed) echo "❌" ;; Canceled|Cancelled) echo "⊘" ;;
    Denied) echo "⛔" ;; NoJob) echo "·" ;; *) echo "⚠️" ;;
  esac
}

# Menu tags: 1 start/stop service, 3 toggle start-at-login, 4 open logs folder,
# 5 Settings window and 9 quit (both handled by the app itself).
cmd_menu() {
  local status service now line kind slot state repo job since busy=0
  status="$(cmd_status)"; now="$(date +%s)"
  service="$(awk -F'\t' '$1 == "service" {print $2}' <<<"$status")"
  if [[ "$service" == on ]]; then printf 'title\tRunner: on, serving %s repos\n' "$(wc -w <<<"$GITHUB_REPOS" | tr -d ' ')"
  else printf 'title\tRunner: off\n'; fi
  printf 'title\t%s × VM: %s CPU, %s GB RAM%s, net %s\n' "$RUNNER_COUNT" "$VM_CPU" \
    $((VM_MEMORY_MB / 1024)) "${VM_DISK_GB:+, $VM_DISK_GB GB disk}" "$NET_MODE"
  while IFS=$'\t' read -r kind slot state repo job since; do
    [[ "$kind" == slot ]] || continue
    busy=$((busy + 1))
    case "$state" in
      running) printf 'title\t▶ %s · %s · %s\n' "${repo#*/}" "${job:0:60}" "$(human_duration $((now - since)))" ;;
      waiting) printf 'title\t… %s · waiting for its job\n' "${repo#*/}" ;;
      *)       printf 'title\t… %s · starting a fresh VM\n' "${repo#*/}" ;;
    esac
  done <<<"$status"
  (( busy == 0 )) && [[ "$service" == on ]] && printf 'title\tIdle, waiting for jobs\n'
  echo sep
  if [[ "$service" == on ]]; then
    if (( busy > 0 )); then printf 'action\t1\tStop runner (cancels %d running)\t0\n' "$busy"
    else printf 'action\t1\tStop runner\t0\n'; fi
  else printf 'action\t1\tStart runner\t0\n'; fi
  printf 'action\t3\tStart at login\t%s\n' "$([[ -f "$TRAY_PLIST" ]] && echo 1 || echo 0)"
  printf 'action\t5\tSettings…\t0\n'
  printf 'action\t4\tOpen logs folder\t0\n'
  echo sep
  printf 'title\tRecent builds\n'
  local any=0 finished secs title result url when
  while IFS=$'\t' read -r kind finished secs repo title result url; do
    [[ "$kind" == build ]] || continue
    any=1
    when="$(date -r "$finished" '+%b %d %H:%M')"
    line="$(result_mark "$result") $when  ${repo#*/} · ${title:0:60} · $(human_duration "$secs")"
    if [[ "$url" == https://github.com/* ]]; then printf 'link\t%s\t%s\n' "$line" "$url"
    else printf 'title\t%s (%s)\n' "$line" "$result"; fi
  done < <(cmd_history 12)
  (( any )) || printf 'title\tNo builds yet\n'
  echo sep
  printf 'action\t9\tQuit Runner Octopus\t0\n'
}

cmd_badge() {
  # Which status icon to show (apps/tray/build.sh renders one per key): "off", or one
  # letter per runner (RUNNER_COUNT), building ones first. g: building; idle ones are
  # r if the last finished build failed, else i (gray).
  local status; status="$(cmd_status)"
  if ! grep -q $'^service\ton' <<<"$status"; then echo "off"; return; fi
  local n="$RUNNER_COUNT" busy idle=i key="" k
  busy="$(grep -c $'^slot\t[0-9]*\trunning\t' <<<"$status" || true)"
  (( busy > n )) && busy=$n
  [[ "$(cmd_history 1 | cut -f6)" == Failed ]] && idle=r
  for (( k = 0; k < n; k++ )); do
    if (( k < busy )); then key="${key}g"; else key="${key}${idle}"; fi
  done
  echo "$key"
}

cmd_do() {
  case "${1:-}" in
    1) if launchctl print "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1; then cmd_service off; else cmd_service on; fi ;;
    3) if [[ -f "$TRAY_PLIST" ]]; then cmd_login off; else cmd_login on; fi ;;
    4) open "$LOG_DIR" ;;
    *) die "unknown action '${1:-}'" ;;
  esac
}

case "${1:-}" in
  menu)         cmd_menu ;;
  badge)        cmd_badge ;;
  do)           cmd_do "${2:-}" ;;
  status)       cmd_status ;;
  history)      cmd_history "${2:-15}" ;;
  service)      cmd_service "${2:-}" ;;
  restart)      cmd_restart ;;
  login)        cmd_login "${2:-status}" ;;
  install-tray) cmd_install_tray "${2:-}" ;;
  *)            sed -n '2,15p' "$0"; exit 1 ;;
esac
