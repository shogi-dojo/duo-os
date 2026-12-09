#!/bin/sh
# Build the portal helpers for Debian ARM64.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
image=duo-nim-arm64:2.4.2-trixie
mkdir -p "$here/out"
docker build -q --platform linux/arm64 --target gtk -t "$image-gtk" "$repo/build/nim-arm64" >/dev/null
docker run --rm --platform linux/arm64 --user "$(id -u):$(id -g)" \
    -v "$repo/nim:/src:ro" -v "$here/out:/out" "$image-gtk" \
    nim c --hints:off -d:release --nimcache:/out/nimcache -o:/out/duo-screencast /src/duo_screencast.nim
