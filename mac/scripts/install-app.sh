#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST_APP="/Applications/iDroid.app"

"$SCRIPT_DIR/bundle-app.sh"

# Stop any running instance cleanly before replacing the bundle.
if pgrep -x "IDroidMac" >/dev/null 2>&1; then
    pkill -x "IDroidMac" || true
    sleep 0.5
fi

rm -rf "$DEST_APP"
# Move (not copy) so Spotlight/Launchpad only sees one iDroid.app.
mv "$MAC_DIR/build/iDroid.app" "$DEST_APP"

echo "Installed to $DEST_APP"
open "$DEST_APP"
