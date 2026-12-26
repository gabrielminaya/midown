#!/bin/zsh
# Builds, signs and installs MiDown into /Applications.
set -e
cd "$(dirname "$0")"
command -v aria2c >/dev/null || { echo "Falta aria2: brew install aria2"; exit 1; }
APP=build/MiDown.app
rm -rf build && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 Sources/*.swift -o $APP/Contents/MacOS/MiDown
cp Info.plist $APP/Contents/
cp AppIcon.icns $APP/Contents/Resources/
ditto extension $APP/Contents/Resources/extension
# Sign with a stable identity so macOS treats each rebuild as the same app
# (keeps launch-at-login, notification permission and the magnet: handler across rebuilds).
codesign --force --options runtime --sign "${SIGN_ID:-A514F3CAAF91740B7C7762FBC849A929D5AA86FA}" $APP
pkill -x MiDown 2>/dev/null && sleep 1 || true
rm -rf /Applications/MiDown.app && ditto $APP /Applications/MiDown.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/MiDown.app
# Keep the unpacked browser extension in sync if it was already installed.
EXT="$HOME/Library/Application Support/MiDown/BrowserExtension"
[ -d "$EXT" ] && rm -rf "$EXT" && ditto extension "$EXT"
open /Applications/MiDown.app
echo "Instalado en /Applications/MiDown.app"
