#!/usr/bin/env bash
# Puts a checkout into a "service on, one job running, recent builds" state, so the
# Runner Octopus menu can be screenshotted for the README. CI-only: it refuses to run
# outside a VM because it starts a stand-in for the dispatcher.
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

# The job's page, as the dispatcher records it once GitHub shows our runner on the job.
echo "https://github.com/jonnyzzz/redvig/actions/runs/52837600913/job/163576542101" >"$logs/slot-1.url"

# The served repositories send their macOS jobs here (MACOS_RUNNER).
printf 'jonnyzzz/github-runner-mac\njonnyzzz/redvig\njonnyzzz/ratchet-ide\njonnyzzz/jo-keyring\n' >"$logs/routed"

# "Runner on": a stand-in process named like the dispatcher, in its pid file.
rm -f "$logs/serve.error"
(exec -a "runner-octopus --serve" /bin/sleep 3600) </dev/null >/dev/null 2>&1 &
echo $! >"$logs/serve.pid"
