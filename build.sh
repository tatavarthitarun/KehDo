#!/bin/bash
# Build the app.   ./build.sh          -> build/KehDo.app
#                  ./build.sh install  -> also copy to /Applications and launch it
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME=KehDo
APP="build/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -o "$APP/Contents/MacOS/$APP_NAME" Sources/*.swift
cp Info.plist "$APP/Contents/Info.plist"

# App icon: drawn by tools/makeicon.swift, then sized into an .icns.
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
swift tools/makeicon.swift build/icon-1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# A stable signing identity keeps macOS permissions across rebuilds; ad-hoc signing
# changes the code hash every build, so Accessibility would have to be re-granted.
IDENTITY="${KEHDO_SIGN_IDENTITY:-KehDo Dev}"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  codesign --force -s "$IDENTITY" "$APP"
else
  codesign --force -s - "$APP"
  echo "Note: signed ad-hoc. Create a '$IDENTITY' certificate to keep permissions across rebuilds."
fi
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  pkill -x "$APP_NAME" 2>/dev/null || true
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP" /Applications/
  open "/Applications/$APP_NAME.app"
  echo "Installed /Applications/$APP_NAME.app"
fi
