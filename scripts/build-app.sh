#!/bin/zsh
# Builds TinyMail.app into ./build.
#   --install   copy it to /Applications and launch it
#   --release   universal (arm64 + x86_64), ad-hoc signed, zipped to build/TinyMail.zip
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${TINYMAIL_VERSION:-0.1.0}"
MODE="${1:-}"
APP="build/TinyMail.app"

if [[ "$MODE" == "--release" ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/TinyMail"
else
  swift build -c release
  BIN="$(swift build -c release --show-bin-path)/TinyMail"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TinyMail"

# App icon: Resources/icon-1024.png (drawn by scripts/make-icon.swift) -> AppIcon.icns
[[ -f Resources/icon-1024.png ]] || swift scripts/make-icon.swift Resources/icon-1024.png
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Resources/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Resources/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>TinyMail</string>
  <key>CFBundleDisplayName</key><string>TinyMail</string>
  <key>CFBundleIdentifier</key><string>com.itaihs.tinymail</string>
  <key>CFBundleExecutable</key><string>TinyMail</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict>
</plist>
PLIST

if [[ "$MODE" == "--release" ]]; then
  # Releases are ad-hoc signed so they don't carry anyone's personal certificate.
  codesign --force --deep --sign - "$APP"
  ZIP="build/TinyMail.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Built $ZIP"
  shasum -a 256 "$ZIP"
  exit 0
fi

# Sign with a stable identity if there is one, so Keychain "Always Allow" survives rebuilds.
# Ad-hoc signatures change with every build, which makes macOS re-ask for each Keychain item.
SIGN_ID="${TINYMAIL_SIGN_ID:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
codesign --force --deep --sign "${SIGN_ID:--}" "$APP"
[[ -z "$SIGN_ID" ]] && echo "Note: ad-hoc signed; macOS will re-ask for Keychain access after each rebuild"
echo "Built $APP"

if [[ "$MODE" == "--install" ]]; then
  pkill -x TinyMail || true
  pkill -x GWidget || true
  rm -rf /Applications/TinyMail.app
  cp -R "$APP" /Applications/
  open /Applications/TinyMail.app
  echo "Installed to /Applications and launched"
fi
