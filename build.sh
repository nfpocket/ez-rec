#!/bin/bash
# Builds EZRec.app into ./build. Usage: ./build.sh [--install]
#   --install   also copy the app to /Applications (quitting a running copy) and start it
# Set SIGN_IDENTITY to choose a code-signing identity ("-" = ad-hoc).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP=build/EZRec.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/EZRec "$APP/Contents/MacOS/EZRec"

# App icon (drawn by the app itself)
TMP=$(mktemp -d)
"$APP/Contents/MacOS/EZRec" --make-iconset "$TMP/AppIcon.iconset"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$TMP"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.ezrec.EZRec</string>
    <key>CFBundleName</key><string>EZRec</string>
    <key>CFBundleDisplayName</key><string>EZRec</string>
    <key>CFBundleExecutable</key><string>EZRec</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>EZRec records your voice-over together with the screen.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>EZRec transcribes your voice-over on this Mac to create captions.</string>
    <key>NSScreenCaptureUsageDescription</key><string>EZRec records your screen to create demo videos.</string>
</dict>
</plist>
PLIST

# A stable signing identity keeps the Screen Recording permission across rebuilds.
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    # Use the certificate's SHA-1 hash: names with non-ASCII characters get mangled in the shell.
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Apple Development" | awk '{print $2}' || true)
fi
codesign --force --deep --sign "${IDENTITY:--}" "$APP" >/dev/null
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"

if [[ "${1:-}" == "--install" ]]; then
    if pgrep -xq EZRec; then
        osascript -e 'tell application id "local.ezrec.EZRec" to quit' >/dev/null 2>&1 || true
        for _ in {1..20}; do pgrep -xq EZRec || break; sleep 0.25; done
    fi
    rm -rf /Applications/EZRec.app
    cp -R "$APP" /Applications/
    open /Applications/EZRec.app
    echo "Installed and started /Applications/EZRec.app"
fi
