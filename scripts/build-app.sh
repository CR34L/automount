#!/bin/zsh
# Builds build/AutoMount.app (release, ad-hoc signed). Usage: scripts/build-app.sh [--install]
set -euo pipefail
cd "${0:A:h}/.."
swift build -c release
app=build/AutoMount.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/AutoMount" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
codesign --force --sign - "$app"
echo "Built $app"
if [[ "${1:-}" == "--install" ]]; then
  pkill -x AutoMount 2>/dev/null || true
  rm -rf /Applications/AutoMount.app
  cp -R "$app" /Applications/
  open /Applications/AutoMount.app
  echo "Installed to /Applications/AutoMount.app"
fi
