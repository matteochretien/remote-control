#!/usr/bin/env bash
#
# Build RemoteControl.app and install it into /Applications.
#
# Usage: Scripts/install.sh [debug|release]
#
# Same requirements as make-app.sh: full Xcode selected, and libssh2 from
# Homebrew. /Applications is writable by admin users on a stock Mac; if yours
# isn't, the script asks for a password rather than failing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="RemoteControl"
BUNDLE_ID="com.matteochretien.remotecontrol"
BUILT="$ROOT/build/$APP_NAME.app"
DEST="/Applications/$APP_NAME.app"

cd "$ROOT"
"$ROOT/Scripts/make-app.sh" "$CONFIG"

# /Applications is admin-writable on a stock Mac; ask for a password only if not.
privileged() {
    if ! "$@" 2>/dev/null; then
        echo "  (needs an admin password to write to /Applications)"
        sudo "$@"
    fi
}

# The bundle is about to be replaced underneath it, so stop the running copy.
if pgrep -x "$APP_NAME" >/dev/null; then
    echo "▸ Quitting the running $APP_NAME…"
    osascript -e "quit app \"$APP_NAME\"" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        pgrep -x "$APP_NAME" >/dev/null || break
        sleep 0.25
    done
    if pgrep -x "$APP_NAME" >/dev/null; then
        echo "✗ $APP_NAME won't quit — quit it yourself and run this again" >&2
        exit 1
    fi
fi

if [[ -e "$DEST" ]]; then
    # Never clobber something that only happens to share the name.
    INSTALLED="$(defaults read "$DEST/Contents/Info" CFBundleIdentifier 2>/dev/null || true)"
    if [[ "$INSTALLED" != "$BUNDLE_ID" ]]; then
        echo "✗ $DEST is a different app (${INSTALLED:-no bundle identifier}) — leaving it alone" >&2
        exit 1
    fi
    echo "▸ Replacing the copy already in /Applications…"
    privileged rm -rf "$DEST"
fi

echo "▸ Installing to /Applications…"
privileged mv "$BUILT" "$DEST"

# Nudge LaunchServices so Finder and the Dock pick up the new bundle and icon.
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[[ -x "$LSREGISTER" ]] && "$LSREGISTER" -f "$DEST" || true

echo "✓ Installed $DEST"
echo "  Open it with:  open -a $APP_NAME"
