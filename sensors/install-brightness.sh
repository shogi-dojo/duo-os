#!/bin/bash
# Install duo-brightness on the phone (automatic brightness from the light
# sensor):
#
#   sensors/install-brightness.sh
#
#   /usr/local/bin/duo-brightness (built for Debian ARM64)
#   /etc/duo2/brightness.conf (only if there is none: it holds the user's switch)
#   /etc/systemd/system/duo-brightness.service, enabled and (re)started
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
. "$R/scripts/lib/remote.sh"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
make -s -C "$R" brightness-arm64
cp -a "$R/sensors/duo-brightness/out/duo-brightness" "$R/sensors/install-brightness-files.sh" \
      "$R/sensors/dist/brightness.conf" "$R/sensors/dist/duo-brightness.service" "$stage/"
# shellcheck disable=SC2016 # the script runs, and expands, on the phone
tar -C "$stage" -czf - . | duo2_ssh 'set -euo pipefail
t=$(mktemp -d); trap "rm -rf $t" EXIT
tar -C "$t" -xzf -
sudo sh "$t/install-brightness-files.sh"
sudo systemctl daemon-reload
sudo systemctl enable duo-brightness.service >/dev/null 2>&1
sudo systemctl restart duo-brightness.service
echo "duo-brightness $(systemctl is-active duo-brightness); $(grep -E "^auto" /etc/duo2/brightness.conf)"'
