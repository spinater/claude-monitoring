#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

bash build.sh >/dev/null

STAGE="$(mktemp -d)"
cp -R ClaudeTray.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"     # drag-to-install target
rm -f ClaudeTray.dmg
hdiutil create -volname "ClaudeTray" -srcfolder "$STAGE" -ov -format UDZO ClaudeTray.dmg >/dev/null
rm -rf "$STAGE"

echo "Built $(pwd)/ClaudeTray.dmg"
