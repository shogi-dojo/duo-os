#!/bin/sh
# Build the battery reporting binary for Debian ARM64.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
image=duo-nim-arm64:2.4.2-trixie
mkdir -p "$here/out"
docker build -q --platform linux/arm64 -t "$image" "$repo/build/nim-arm64" >/dev/null
docker run --rm --platform linux/arm64 --user "$(id -u):$(id -g)" \
    -v "$repo/nim:/src:ro" -v "$here/out:/out" "$image" \
    nim c --hints:off -d:release --nimcache:/out/nimcache -o:/out/duo2-battery-report /src/duo2_battery_report.nim
