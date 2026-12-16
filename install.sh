#!/bin/zsh
# Builds Deskhand and installs it on this Mac, replacing the running copy.
set -e
cd "$(dirname "$0")"
./build.sh
pkill -x Deskhand || true
while pgrep -x Deskhand >/dev/null; do sleep 0.1; done # open fails (-600) if the old copy is still quitting
rm -rf /Applications/Deskhand.app && cp -R build.nosync/Deskhand.app /Applications/
open /Applications/Deskhand.app
echo "installed /Applications/Deskhand.app"
