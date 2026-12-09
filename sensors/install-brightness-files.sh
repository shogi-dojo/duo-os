#!/bin/sh
# Install from the sensor package, image staging, or network installer.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
install -m 0755 duo-brightness /usr/local/bin/
rm -f /usr/local/lib/duo-brightness/brightnesspolicy.py
[ -e /etc/duo2/brightness.conf ] || install -D -m 0644 brightness.conf /etc/duo2/brightness.conf
install -m 0644 duo-brightness.service /etc/systemd/system/duo-brightness.service
