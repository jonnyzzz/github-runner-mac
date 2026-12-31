#!/bin/bash
# Installs a built Runner Octopus.app into ~/Applications and starts it. The app is the
# runner: it starts its dispatcher itself, and Start at login is in its menu.
#
#   bin/install-app.sh "PATH/TO/Runner Octopus.app"
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$ROOT_DIR/logs"
APP_DIR="$HOME/Applications/Runner Octopus.app"
SUPPORT_DIR="$HOME/Library/Application Support/github-runner-mac"
die() { echo "install-app.sh: $*" >&2; exit 1; }

src="${1:?usage: bin/install-app.sh PATH/TO/Runner Octopus.app}"
[[ -x "$src/Contents/MacOS/runner-octopus" ]] || die "$src is not a Runner Octopus app bundle"
# Replacing the app stops its dispatcher: not while jobs run (Quit in its menu can wait).
compgen -G "$LOG_DIR/slot-*.state" >/dev/null && die "jobs are running: use Quit in the Runner Octopus menu (Quit when they finish), then install"
mkdir -p "$HOME/Applications" "$SUPPORT_DIR" "$LOG_DIR"
chmod 700 "$LOG_DIR"   # job history, journal, runner logs
pgrep -x runner-octopus >/dev/null && touch "$LOG_DIR/stop"
pkill -x runner-octopus 2>/dev/null || true
for _ in $(seq 1 20); do pgrep -x runner-octopus >/dev/null || break; sleep 0.5; done
rm -rf "$APP_DIR" && ditto "$src" "$APP_DIR"
xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
# Lets the app find this checkout (logs/, and the guard hook in guest/).
printf '%s\n' "$ROOT_DIR" >"$SUPPORT_DIR/root"
open "$APP_DIR" || { sleep 2; open "$APP_DIR"; }
echo "Installed and started $APP_DIR"
