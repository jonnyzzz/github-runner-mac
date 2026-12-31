#!/bin/bash
# Runs INSIDE a throwaway VM cloned from the golden VM (piped in by Runner Octopus,
# "Check a fresh VM"). Never run on the host.
#
#   check-guest.sh RUNNER_DIR NET_MODE HOOK ALLOWED_USER
#
# Checks the VM a job would get, then the guard hook (installed by the app at HOOK) on
# the cases it must allow. The case it must deny powers the VM off, so the app runs it
# last, by itself.
set -euo pipefail
RUNNER_DIR="$1" NET_MODE="$2" HOOK="$3" USER1="$4"
source ~/.zprofile 2>/dev/null || true
fail() { echo "[check] FAIL: $*"; exit 1; }

[[ "$(sysctl -n kern.hv_vmm_present)" == 1 ]] || fail "not a VM"
echo "[check] guest: $(sw_vers -productName) $(sw_vers -productVersion) $(uname -m), model $(sysctl -n hw.model)"
echo "[check] cpus: $(sysctl -n hw.ncpu)  mem: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
echo "[check] runner: $("$RUNNER_DIR/config.sh" --version)"
code="$(curl -sS -o /dev/null -w "%{http_code}" https://api.github.com)"
echo "[check] internet: $code"
[[ "$code" == 200 ]] || fail "no internet"
free_gb=$(df -g / | tail -1 | awk '{print $4}')
echo "[check] disk: ${free_gb} GB free"
[ "$free_gb" -ge 30 ] || fail "less than 30 GB free (pick a bigger disk in Settings, then Rebuild from base image)"
if nc -z -G 3 127.0.0.1 22 2>/dev/null; then fail "ssh is listening (expected off)"; fi
echo "[check] ssh: off"
# What a job VM can reach besides the internet (softnet blocks these; nat does not).
reach() { nc -z -G 3 "$1" "$2" >/dev/null 2>&1 && echo reachable || echo blocked; }
echo "[check] host 192.168.64.1:53: $(reach 192.168.64.1 53)  tailscale 100.100.100.100:53: $(reach 100.100.100.100 53)"
if [[ "$NET_MODE" == softnet && "$(reach 100.100.100.100 53)" == reachable ]]; then fail "softnet does not block 100.64.0.0/10"; fi
[[ ! -e "$RUNNER_DIR/.runner" && ! -e "$RUNNER_DIR/.credentials" ]] || fail "a runner registration was left in the golden VM"
# Local-name lookups from a binary built for this macOS (Homebrew's Python): on macOS 27
# with Tart's NAT network each one stalls 35 s, which breaks test servers (getfqdn()).
py="$(brew --prefix 2>/dev/null)/bin/python3"
if [ -x "$py" ]; then
  # Local Network Privacy starts holding lookups about a minute after boot: measure after it.
  boot="$(sysctl -n kern.boottime | awk -F'[ ,]+' '{print $4}')"
  up=$(( $(date +%s) - boot ))
  [ "$up" -ge 90 ] || sleep $(( 90 - up ))
  secs="$("$py" -c 'import socket, time
s = time.time()
try: socket.getaddrinfo(socket.gethostname(), 80); socket.getfqdn()
except OSError: pass
print(int(time.time() - s))')"
  echo "[check] local-name lookup (Homebrew python): ${secs}s"
  [ "$secs" -lt 5 ] || fail "local-name lookups stall ${secs}s (Local Network Privacy holds them on macOS 27: use a macOS 15 base image)"
fi

# guard CASE EXPECT ACTOR EVENT HEAD_REPO FORK_OK: the hook as the runner starts it.
guard() {
  local name="$1" expect="$2" rc=0
  printf '{"pull_request":{"head":{"repo":{"full_name":"%s"}}}}' "$5" > /tmp/event.json
  /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin \
    GITHUB_TRIGGERING_ACTOR="$3" GITHUB_EVENT_NAME="$4" GITHUB_REPOSITORY=owner/repo \
    GITHUB_EVENT_PATH=/tmp/event.json GITHUB_RUN_ID=42 \
    RUNNER_ALLOWED_ACTORS="$USER1" RUNNER_ALLOW_APPROVED_FORK_PRS="$6" \
    /bin/bash --noprofile --norc -e -o pipefail "$HOOK" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "$expect" ]] || fail "guard: $name (exit $rc, want $expect)"
  echo "[check] guard ok: $name"
}
guard "allowed user, push" 0 "$USER1" push owner/repo false
guard "outsider's fork PR, approval gate verified" 0 outsider pull_request outsider/repo true
rm -f ~/.runner-guard/job.json
echo "[check] OK"
