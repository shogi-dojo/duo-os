#!/usr/bin/env bash
# Build qemu-utm (vm/utm/qemu-utm.c) into out-host/ and sign it ad hoc with
# the hypervisor entitlement (HVF), as Homebrew does for its QEMU.
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
UTM_APP=${UTM_APP:-/Applications/UTM.app}
mkdir -p "$R/out-host"
cc -O2 -Wall -Wextra -Werror -o "$R/out-host/qemu-utm" "$R/vm/utm/qemu-utm.c" \
    -Wl,-rpath,"$UTM_APP/Contents/Frameworks"
codesign --force -s - --entitlements "$R/vm/utm/hvf.entitlements" "$R/out-host/qemu-utm"
echo "$R/out-host/qemu-utm"
