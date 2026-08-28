#!/usr/bin/env bash
#
# Build RemoteControl.app from the SwiftPM package and ad-hoc sign it.
#
# Requirements:
#   • Full Xcode selected — SwiftUI on macOS 26 needs the SwiftUIMacros plugin,
#     which ships only with Xcode, not the Command Line Tools:
#       sudo xcode-select -s /Applications/Xcode-beta.app
#   • brew install libssh2   (the app links against it)
#
# No Apple developer account or entitlements are needed: the app is
# non-sandboxed and ad-hoc signed.
#
# Usage: Scripts/make-app.sh [debug|release]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="RemoteControl"
cd "$ROOT"

echo "▸ Building $APP_NAME ($CONFIG)…"
swift build -c "$CONFIG" --product "$APP_NAME"

BIN="$ROOT/.build/$CONFIG/$APP_NAME"
[[ -x "$BIN" ]] || { echo "✗ Build produced no executable at $BIN" >&2; exit 1; }

APP="$ROOT/build/$APP_NAME.app"
CONTENTS="$APP/Contents"

echo "▸ Assembling bundle…"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BIN" "$CONTENTS/MacOS/$APP_NAME"

# The icon is drawn in code — see Scripts/make-icon.sh. Draw it if it's missing.
[[ -f "$ROOT/Resources/AppIcon.icns" ]] || "$ROOT/Scripts/make-icon.sh"
cp "$ROOT/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>       <string>RemoteControl</string>
    <key>CFBundleIdentifier</key>        <string>com.matteochretien.remotecontrol</string>
    <key>CFBundleExecutable</key>        <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>          <string>AppIcon</string>
    <key>CFBundleIconName</key>          <string>AppIcon</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0.0</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <key>LSMinimumSystemVersion</key>    <string>26.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSPrincipalClass</key>          <string>NSApplication</string>
    <key>LSApplicationCategoryType</key> <string>public.app-category.utilities</string>
    <!-- The private pasteboard type a drag between the two panes carries.
         Declared so the system knows it by name; it never leaves the app. -->
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>  <string>com.matteochretien.remotecontrol.file-drag</string>
            <key>UTTypeDescription</key> <string>RemoteControl pane drag</string>
            <key>UTTypeConformsTo</key>  <array><string>public.data</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "▸ Ad-hoc signing…"
codesign --force --sign - "$APP"

echo "✓ Built $APP"
echo "  Run it with:  open \"$APP\""
