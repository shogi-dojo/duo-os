#!/bin/bash
# Install the battery usage collector on the phone over the network
# (scripts/lib/remote.sh) and restart it. A freshly built image has it
# already (rootfs/install-components.sh runs the same install-files.sh).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../scripts/lib/remote.sh"
bundle=$(mktemp -d)
trap 'rm -rf "$bundle"' EXIT
"$here/../scripts/lib/stage-components.sh" "$bundle" battery
# Staged in the administrator's home on the phone (duo2_stage), never in /tmp.
stage=$(duo2_stage battery)
duo2_ssh "rm -rf $stage"
duo2_scp -r "$bundle/battery" "$DUO2_HOST:$stage"
duo2_ssh "set -eu
dpkg -s libsqlite3-0 >/dev/null 2>&1 || sudo apt-get install -y --no-install-recommends libsqlite3-0
sudo sh $stage/install-files.sh $DUO2_USER
sudo systemctl daemon-reload
sudo systemctl restart duo2-battery-stats.service
rm -rf $stage"
