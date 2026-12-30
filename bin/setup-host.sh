#!/usr/bin/env bash
# One-time host setup: install Tart and build the golden VM.
# Only tooling runs on the host; job code runs exclusively inside VMs.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

[[ "$(uname -m)" == "arm64" ]] || { echo "Apple Silicon host required" >&2; exit 1; }
command -v brew >/dev/null || { echo "Homebrew required: https://brew.sh" >&2; exit 1; }

if ! command -v tart >/dev/null; then
  # Tart moved from cirruslabs to openai; its tap must be trusted for the softnet dependency.
  brew tap openai/tools
  brew trust --formula openai/tools/softnet || true
  brew install openai/tools/tart
fi
command -v jq >/dev/null || brew install jq
tart --version

[[ -f "$ROOT_DIR/config.env" ]] || {
  cp "$ROOT_DIR/config.env.example" "$ROOT_DIR/config.env"
  echo "Created $ROOT_DIR/config.env: set GITHUB_SCOPE/GITHUB_TARGET, then re-run." >&2
  exit 1
}

exec "$ROOT_DIR/bin/prepare-golden.sh" "$@"
