#!/bin/bash
# Builds "Runner Octopus.app" into apps/tray/build/. Runs inside a VM (bin/dev-vm.sh, or
# the tray workflow on this repo's own runner), never on the host: it needs Blood
# (https://blood-lang.org) and the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"

OUT=build
APP="$OUT/Runner Octopus.app"
rm -rf "$OUT" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

blood pkg lock >/dev/null
# Not `blood check` on the whole package: pkg/objc's class builder needs std.Unsafe,
# which a dependency may not hold, and main.blood doesn't use it.
blood check main.blood settings.blood settings_window.blood github.blood serve.blood control.blood slot.blood menu.blood image.blood
# blood test exits non-zero for those objc refusals too: fail only on our own.
tests="$(blood test settings.blood settings_window.blood github.blood serve.blood slot.blood menu.blood image.blood 2>&1 || true)"
echo "$tests" | tail -1
if ! grep -q ' failed=0 ' <<<"$tests" || grep '^refused ' <<<"$tests" | grep -qv '^refused objc\.'; then
  echo "$tests"; exit 1
fi
blood build tray.main -o "$APP/Contents/MacOS/runner-octopus"

# Menu bar icon: 18 pt, drawn at 2x.
sips -s format png -z 36 36 icon/octopus.svg --out "$APP/Contents/Resources/octopus.png" >/dev/null

# Status icons: the octopus with a dot in the corner, one per badge key (badge_from in menu.blood). The dot
# has one segment per runner (left = first): g green (building), r red (idle, last build
# failed), i gray (idle). "off" is a hollow ring.
status_icon() {
  local key="$1" dot="" color
  local -a half=("M50 38 A12 12 0 0 0 50 62 Z" "M50 38 A12 12 0 0 1 50 62 Z")
  if [[ "$key" == off ]]; then
    dot='<circle cx="50" cy="50" r="10.5" fill="#ffffff" stroke="#8e8e93" stroke-width="4"/>'
  else
    dot='<circle cx="50" cy="50" r="14" fill="#ffffff"/>'
    for (( k = 0; k < ${#key}; k++ )); do
      case "${key:k:1}" in g) color="#2fb344" ;; r) color="#e03131" ;; *) color="#8e8e93" ;; esac
      if (( ${#key} == 1 )); then dot+="<circle cx=\"50\" cy=\"50\" r=\"12\" fill=\"$color\"/>"
      else dot+="<path d=\"${half[k]}\" fill=\"$color\"/>"; fi
    done
  fi
  sed "s|</svg>|$dot</svg>|" icon/octopus.svg >"$OUT/status-$key.svg"
  sips -s format png -z 36 36 "$OUT/status-$key.svg" --out "$APP/Contents/Resources/status-$key.png" >/dev/null
  rm "$OUT/status-$key.svg"
}
for key in off g r i gg gr gi rr ii; do status_icon "$key"; done
# App icon for Finder.
iconset="$OUT/AppIcon.iconset"; mkdir -p "$iconset"
for s in 16 32 128 256 512; do
  sips -s format png -z $s $s icon/octopus.svg --out "$iconset/icon_${s}x${s}.png" >/dev/null
  sips -s format png -z $((s * 2)) $((s * 2)) icon/octopus.svg --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$iconset"

# APP_VERSION (the release tag, e.g. v0.2.0) overrides package.blood's version.
version="${APP_VERSION:-$(sed -n 's/^ *version: "\(.*\)"/\1/p' package.blood)}"
version="${version#v}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "build.sh: bad version '$version'" >&2; exit 1; }
cat >"$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Runner Octopus</string>
  <key>CFBundleDisplayName</key><string>Runner Octopus</string>
  <key>CFBundleIdentifier</key><string>dev.github-runner-mac.tray</string>
  <key>CFBundleExecutable</key><string>runner-octopus</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force --deep --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
