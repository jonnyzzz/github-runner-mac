#!/bin/bash
# Runs INSIDE the staging golden VM (piped in by Runner Octopus: VM image > Update image). Never run on the host.
set -euo pipefail
RUNNER_DIR="${1:-$HOME/actions-runner}"
source ~/.zprofile 2>/dev/null || true
echo "[guest] $(sw_vers -productName) $(sw_vers -productVersion) on $(uname -m)"

# 1. Latest GitHub Actions runner, verified against the release's published SHA-256,
#    extracted next to the old one and swapped in only when complete.
latest=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')
[[ "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "[guest] bad runner version '$latest'"; exit 1; }
current=$("$RUNNER_DIR/config.sh" --version 2>/dev/null || echo none)
echo "[guest] actions runner: installed=$current latest=$latest"
if [[ "$current" != "$latest" ]]; then
  name="actions-runner-osx-arm64-${latest}.tar.gz"
  tmp=$(mktemp -d)
  curl -fsSL "https://github.com/actions/runner/releases/download/v${latest}/${name}" -o "$tmp/$name"
  want=$(curl -fsSL "https://api.github.com/repos/actions/runner/releases/tags/v${latest}" \
    | jq -r --arg n "$name" '.assets[] | select(.name == $n) | .digest // ""' | sed 's/^sha256://')
  have=$(shasum -a 256 "$tmp/$name" | awk '{print $1}')
  [[ -n "$want" && "$want" == "$have" ]] || { echo "[guest] checksum mismatch ($have vs '$want')"; exit 1; }
  mkdir "$tmp/runner" && tar xzf "$tmp/$name" -C "$tmp/runner"
  [[ "$("$tmp/runner/config.sh" --version)" == "$latest" ]] || { echo "[guest] new runner does not start"; exit 1; }
  rm -rf "$RUNNER_DIR.old" && { [[ -d "$RUNNER_DIR" ]] && mv "$RUNNER_DIR" "$RUNNER_DIR.old" || true; }
  mv "$tmp/runner" "$RUNNER_DIR" && rm -rf "$RUNNER_DIR.old" "$tmp"
  echo "[guest] actions runner updated to $("$RUNNER_DIR/config.sh" --version)"
fi

# 2. No remote logins into job VMs: the image's admin/admin would let one job VM log
#    into another on the shared NAT network. tart exec does not need them.
sudo -n launchctl disable system/com.openssh.sshd || true
sudo -n launchctl bootout system/com.openssh.sshd 2>/dev/null || true
sudo -n launchctl disable system/com.apple.screensharing || true
sudo -n launchctl bootout system/com.apple.screensharing 2>/dev/null || true
echo "[guest] ssh and screen sharing disabled"

# 3. Let the APFS container use the whole virtual disk (after `tart set --disk-size`,
#    the extra space is unallocated). No-op when it already does.
store="$(diskutil info / | awk -F': *' '/APFS Physical Store/ {print $2}')"
if [[ -n "$store" ]]; then
  yes | sudo -n diskutil repairDisk "${store%s[0-9]*}" >/dev/null 2>&1 || true
  # Exits non-zero even when it grew the container; the free space below is what counts.
  sudo -n diskutil apfs resizeContainer "$store" 0 >/dev/null 2>&1 || true
fi
echo "[guest] disk: $(df -h / | awk 'NR==2 {print $4 " free of " $2}')"

# 4. The VM's own name in /etc/hosts: macOS looks up "<hostname>.local" over mDNS first and
#    waits 5 s for an answer that never comes, so every getfqdn() and every lookup of the
#    machine's own name took 5 s. Both families: getaddrinfo() asks for IPv6 as well.
h="$(scutil --get LocalHostName)"
sudo -n sed -i '' '/# runner-octopus: own name$/d' /etc/hosts
printf '127.0.0.1\t%s.local %s\t# runner-octopus: own name\n::1\t\t%s.local %s\t# runner-octopus: own name\n' "$h" "$h" "$h" "$h" | sudo -n tee -a /etc/hosts >/dev/null
sudo -n dscacheutil -flushcache
echo "[guest] /etc/hosts: $h.local -> 127.0.0.1"

# 5. Leave no runner registration, work dir or history behind in the golden image.
rm -rf "$RUNNER_DIR/_work" "$RUNNER_DIR/.runner" "$RUNNER_DIR/.credentials" "$RUNNER_DIR/.credentials_rsaparams" \
       "$RUNNER_DIR/_diag" ~/.runner-guard
"$RUNNER_DIR/config.sh" --version >/dev/null
sync
echo "[guest] refresh OK"
