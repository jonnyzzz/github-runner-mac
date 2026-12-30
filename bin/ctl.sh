#!/bin/bash
# Read-only views for the tray app (and humans). Plain tab-separated output. The runner
# itself is the app: its dispatcher (`runner-octopus --serve`) runs while the app runs.
#
#   ctl.sh status            dispatcher state, then one line per busy slot
#   ctl.sh history [N]       last N builds, newest first
#   ctl.sh install-tray APP  install a built tray .app to ~/Applications and start it
#   ctl.sh menu              the tray menu, ready to render (see below)
#   ctl.sh badge             status icon key: off | g, r, i per runner (see cmd_badge)
#   ctl.sh do TAG            run the menu action with that tag (the app handles the rest)
#
# Output formats (TAB-separated):
#   status:  "service<TAB>on|off<TAB>pid"
#            "slot<TAB>N<TAB>booting|waiting|running<TAB>repo<TAB>job<TAB>since-epoch<TAB>job-url"
#   history: "build<TAB>finished-epoch<TAB>seconds<TAB>repo<TAB>workflow / job<TAB>result<TAB>url"
#   menu:    "title<TAB>text" (disabled line), "sep", "action<TAB>tag<TAB>text<TAB>checked(0|1)",
#            "link<TAB>text<TAB>https-url", "submenu<TAB>title" ... "end"
source "$(dirname "$0")/../lib/common.sh"
LOG_TAG=ctl

APP_NAME="Runner Octopus"
APP_DIR="$HOME/Applications/$APP_NAME.app"
SUPPORT_DIR="$HOME/Library/Application Support/github-runner-mac"

# The dispatcher's pid (logs/serve.pid, written by `runner-octopus --serve`), if it runs.
service_pid() {
  local pid; pid="$(cat "$LOG_DIR/serve.pid" 2>/dev/null)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  ps -o stat=,command= -p "$pid" 2>/dev/null | grep -v '^Z' | grep -q -- ' --serve' && echo "$pid"
  return 0
}

cmd_status() {
  local pid; pid="$(service_pid)"
  if [[ -n "$pid" ]]; then printf 'service\ton\t%s\n' "$pid"
  else printf 'service\toff\t\n'; fi
  local f slot repo vm since state job log url
  for f in "$LOG_DIR"/slot-*.state; do
    [[ -e "$f" ]] || continue
    slot="${f##*/slot-}"; slot="${slot%.state}"
    IFS=$'\t' read -r repo vm since _ <"$f" || continue
    log="$LOG_DIR/$vm.runner.log"
    job="$(sed -n 's/.*Running job: //p' "$log" 2>/dev/null | head -1 | tr -d '\t\r')"
    if [[ -n "$job" ]]; then state=running
    elif grep -q 'Listening for Jobs' "$log" 2>/dev/null; then state=waiting
    else state=booting; fi
    url="$(cat "$LOG_DIR/slot-$slot.url" 2>/dev/null)"
    [[ "$url" == https://github.com/* ]] || url=""
    printf 'slot\t%s\t%s\t%s\t%s\t%s\t%s\n' "$slot" "$state" "$repo" "$job" "$since" "$url"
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

cmd_install_tray() {
  local src="${1:?usage: ctl.sh install-tray PATH/TO/Runner Octopus.app}"
  [[ -x "$src/Contents/MacOS/runner-octopus" ]] || die "$src is not a Runner Octopus app bundle"
  mkdir -p "$HOME/Applications" "$SUPPORT_DIR"
  # Replacing the app stops its dispatcher: not while jobs run (Quit from its menu can
  # wait for them).
  compgen -G "$LOG_DIR/slot-*.state" >/dev/null && die "jobs are running: use Quit in the Runner Octopus menu (Quit when they finish), then install"
  [[ -n "$(service_pid)" ]] && touch "$LOG_DIR/stop"
  pkill -x runner-octopus 2>/dev/null || true
  local i
  for i in $(seq 1 20); do pgrep -x runner-octopus >/dev/null || break; sleep 0.5; done
  rm -rf "$APP_DIR" && ditto "$src" "$APP_DIR"
  xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
  # Lets the app find this checkout.
  printf '%s\n' "$ROOT_DIR" >"$SUPPORT_DIR/root"
  open "$APP_DIR" || { sleep 2; open "$APP_DIR"; }
  log "Installed and started $APP_DIR (Start at login: in its menu)"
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

# Menu tags: 1 start/stop the runner, 3 start at login, 5 Settings window, 9 quit (the
# app handles these), 4 open the logs folder, 6 open the journal.
cmd_menu() {
  local status service now line kind slot state repo job since url busy=0 err
  status="$(cmd_status)"; now="$(date +%s)"
  service="$(awk -F'\t' '$1 == "service" {print $2}' <<<"$status")"
  if [[ "$service" == on ]]; then printf 'title\tRunner: on, serving %s repos\n' "$(wc -w <<<"$GITHUB_REPOS" | tr -d ' ')"
  elif [[ -e "$LOG_DIR/quit-pending" ]]; then printf 'title\tQuitting: waiting for the jobs to finish\n'
  else printf 'title\tRunner: off\n'; fi
  err="$(head -c 300 "$LOG_DIR/serve.error" 2>/dev/null | tr '\t\n' '  ' || true)"
  [[ -n "$err" && "$service" != on ]] && printf 'title\t⚠️ %s\n' "$err"
  [[ -e "$LOG_DIR/drain" && "$service" == on ]] && printf 'title\tFinishing running jobs; no new ones start\n'
  printf 'title\t%s × VM: %s CPU, %s GB RAM%s, net %s\n' "$RUNNER_COUNT" "$VM_CPU" \
    $((VM_MEMORY_MB / 1024)) "${VM_DISK_GB:+, $VM_DISK_GB GB disk}" "$NET_MODE"
  while IFS=$'\t' read -r kind slot state repo job since url; do
    [[ "$kind" == slot ]] || continue
    busy=$((busy + 1))
    case "$state" in
      running)
        line="▶ ${repo#*/} · ${job:0:60} · $(human_duration $((now - since)))"
        if [[ -n "$url" ]]; then printf 'link\t%s\t%s\n' "$line" "$url"; else printf 'title\t%s\n' "$line"; fi ;;
      waiting) printf 'title\t… %s · waiting for its job\n' "${repo#*/}" ;;
      *)       printf 'title\t… %s · starting a fresh VM\n' "${repo#*/}" ;;
    esac
  done <<<"$status"
  (( busy == 0 )) && [[ "$service" == on ]] && printf 'title\tIdle, waiting for jobs\n'
  echo sep
  local any=0 finished secs title result when
  printf 'submenu\tRecent builds\n'
  while IFS=$'\t' read -r kind finished secs repo title result url; do
    [[ "$kind" == build ]] || continue
    any=1
    when="$(date -r "$finished" '+%b %d %H:%M')"
    line="$(result_mark "$result") $when  ${repo#*/} · ${title:0:60} · $(human_duration "$secs")"
    if [[ "$url" == https://github.com/* ]]; then printf 'link\t%s\t%s\n' "$line" "$url"
    else printf 'title\t%s (%s)\n' "$line" "$result"; fi
  done < <(cmd_history 12)
  (( any )) || printf 'title\tNo builds yet\n'
  echo end
  echo sep
  if [[ "$service" == on ]]; then
    if (( busy > 0 )); then printf 'action\t1\tStop runner…\t0\n'; else printf 'action\t1\tStop runner\t0\n'; fi
  else printf 'action\t1\tStart runner\t0\n'; fi
  printf 'action\t3\tStart at login\t0\n'
  printf 'action\t5\tSettings…\t0\n'
  printf 'action\t6\tOpen journal\t0\n'
  printf 'action\t4\tOpen logs folder\t0\n'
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
    4) open "$LOG_DIR" ;;
    6) touch "$LOG_DIR/journal.log"; open -a Console "$LOG_DIR/journal.log" ;;
    *) die "unknown action '${1:-}'" ;;
  esac
}

case "${1:-}" in
  menu)         cmd_menu ;;
  badge)        cmd_badge ;;
  do)           cmd_do "${2:-}" ;;
  status)       cmd_status ;;
  history)      cmd_history "${2:-15}" ;;
  install-tray) cmd_install_tray "${2:-}" ;;
  *)            sed -n '2,15p' "$0"; exit 1 ;;
esac
