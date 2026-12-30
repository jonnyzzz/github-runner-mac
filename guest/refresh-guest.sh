#!/bin/bash
# Runs INSIDE the golden VM (piped in by bin/prepare-golden.sh). Never run on the host.
set -euo pipefail
RUNNER_DIR="${1:-$HOME/actions-runner}"
[[ -f ~/.zprofile ]] && source ~/.zprofile || true
echo "[guest] $(sw_vers -productName) $(sw_vers -productVersion) on $(uname -m)"

latest=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')
current=$("$RUNNER_DIR/config.sh" --version 2>/dev/null || echo none)
echo "[guest] actions runner: installed=$current latest=$latest"

if [[ "$current" != "$latest" ]]; then
  url="https://github.com/actions/runner/releases/download/v${latest}/actions-runner-osx-arm64-${latest}.tar.gz"
  tmp=$(mktemp -d)
  curl -fsSL "$url" -o "$tmp/runner.tgz"
  rm -rf "$RUNNER_DIR" && mkdir -p "$RUNNER_DIR"
  tar xzf "$tmp/runner.tgz" -C "$RUNNER_DIR"
  rm -rf "$tmp"
  echo "[guest] actions runner updated to $("$RUNNER_DIR/config.sh" --version)"
fi

# Leave no runner registration or work dir behind in the golden image.
rm -rf "$RUNNER_DIR/_work" "$RUNNER_DIR/.runner" "$RUNNER_DIR/.credentials" "$RUNNER_DIR/.credentials_rsaparams"
sync
