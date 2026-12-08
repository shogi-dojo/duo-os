#!/bin/sh
# Remove files installed by the retired Chromium launcher.
set -eu
if [ "$#" -ne 0 ]; then
    echo "usage: $0 (remove the retired launcher)" >&2
    exit 2
fi
rm -f /usr/local/bin/duo2-youtube /usr/local/share/applications/duo2-youtube.desktop
rm -rf /usr/local/share/duo2-os/chromium-codecs /usr/local/share/duo2-os/chromium-codecs-h264
rmdir /usr/local/share/duo2-os 2>/dev/null || true
