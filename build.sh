#!/bin/bash
# Build the app.   ./build.sh          -> build/KehDo.app
#                  ./build.sh install  -> also copy to /Applications and launch it
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME=KehDo
APP="build/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
TINYASR=vendor/tinyasr   # on-device speech-to-text for Local mode
[ -f "$TINYASR/bundle/tinylid.bin" ] || tools/fetch-tinyasr.sh
# xcodebuild, not swiftc: MLX (the on-device cleanup model) has Metal shaders. Needs Xcode's Metal Toolchain.
xcrun metal --version >/dev/null 2>&1 || { echo "Run once: xcodebuild -downloadComponent MetalToolchain"; exit 1; }
xcodebuild build -scheme "$APP_NAME" -configuration Release -destination "platform=macOS,arch=arm64" \
  -derivedDataPath build/xcode -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation -quiet
PRODUCTS=build/xcode/Build/Products/Release
cp "$PRODUCTS/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp -R "$PRODUCTS"/*.bundle "$APP/Contents/Resources/"   # Metal shaders and tokenizer data
cp -R "$TINYASR/bundle" "$APP/Contents/Resources/tinyasr"

# Licences of everything compiled in, as they require.
( cd build/xcode/SourcePackages/checkouts
  find . -maxdepth 6 -type f \( -iname 'LICENSE*' -o -iname 'NOTICE*' \) | sort | while read -r f; do
    printf '\n===== %s =====\n\n' "${f#./}"; cat "$f"
  done ) > "$APP/Contents/Resources/Third-Party-Licenses.txt"
printf '\n===== Silero VAD =====\n\n' | cat - tools/licenses/silero-vad.txt >> "$APP/Contents/Resources/Third-Party-Licenses.txt"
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
