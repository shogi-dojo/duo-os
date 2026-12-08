#!/bin/bash
# Remove the retired Chromium launcher over SSH.
set -eu
if [ "$#" -ne 0 ]; then
    echo "usage: $0 (remove the retired launcher)" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../scripts/lib/remote.sh"

stage=$(duo2_stage video)
duo2_ssh "rm -rf $stage && mkdir -p $stage"
tar -C "$here" --mode=go-w -cf - install-files.sh | duo2_ssh "tar -C $stage --no-same-owner -xf -"
duo2_ssh "set -eu
sudo sh $stage/install-files.sh
rm -rf $stage"
