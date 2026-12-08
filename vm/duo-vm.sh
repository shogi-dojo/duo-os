#!/usr/bin/env bash
# duo-vm: the phone's system in QEMU on the Mac (Apple Silicon, HVF: native
# speed), for working on the compositor, shell, Settings, Waydroid and our own
# daemons without flashing the phone.
#
#   vm/duo-vm.sh [run|gpu|headless|shot [PREFIX]|stop]
#
#   run       a window with both "panels" (two virtio-gpu outputs, 1344x1892
#             each, named DSI-1 and DSI-2 by the VM kernel, as on the phone);
#             the guest renders in software (llvmpipe)
#   gpu       GPU-accelerated: UTM.app's QEMU (vm/utm/qemu-utm, virglrenderer
#             on ANGLE/Metal) with virtio-gpu-gl: the guest's GL runs on the
#             Mac's GPU. The frames go to SPICE only ($RUN/spice.sock, a SPICE
#             client with GL: none set up yet), so there is no window and
#             `shot` gives black panels: for GPU work over ssh
#   headless  no window (CI, vm-test); the serial console goes to
#             $RUN/console.log
#   shot      a screenshot of each panel through QMP: PREFIX-DSI-1.png ...
#   stop      power off through QMP (the guest's power key goes to duo-wc,
#             so after 20 s QEMU is told to quit)
#
# Inputs (built in the duo-build VM, vm/build-vm.sh): $DUO_VM_OUT/Image and
# $DUO_VM_OUT/rootfs.qcow2; DUO_VM_OUT defaults to ../vm-out next to the
# repository (outside it: build output is never committed).
# Sockets in $RUN (default /tmp/duo-vm; a Unix socket path must stay short):
#   qmp.sock   QEMU's monitor (shot, stop, tests)
#   sim.sock   the device simulator: nim/duo_simctl writes there, duo-posed
#              --fake in the VM reads it (virtio-serial port "duo.sim")
# ssh: localhost port $DUO_VM_SSH (default 2222).
# DUO_VM_APPEND: more kernel arguments (drm.debug=0x104, ...).
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
OUT=${DUO_VM_OUT:-$(cd "$R/.." && pwd)/vm-out}
RUN=${DUO_VM_RUN:-/tmp/duo-vm}
SSH_PORT=${DUO_VM_SSH:-2222}
CPUS=${DUO_VM_CPUS:-6}
MEM=${DUO_VM_MEM:-8G}
W=1344 H=1892
WHAT=${1:-run}
QEMU=qemu-system-aarch64
GPU=virtio-gpu-pci
if [ "$WHAT" = gpu ]; then
    QEMU=$R/out-host/qemu-utm
    [ -x "$QEMU" ] || "$R/vm/utm/build.sh" >/dev/null
    GPU=virtio-gpu-gl-pci
fi

qmp() {  # qmp '{"execute":...}' -> the reply lines
    python3 -I - "$RUN/qmp.sock" "$1" <<'EOF'
import json, socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
f = s.makefile("rw")
json.loads(f.readline())  # greeting
for cmd in ('{"execute":"qmp_capabilities"}', sys.argv[2]):
    f.write(cmd + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "event" not in r:
            break
print(json.dumps(r))
EOF
}

case $WHAT in
shot)
    prefix=${2:-$RUN/shot}
    for i in 0 1; do
        qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$prefix-DSI-$((i + 1)).png\",\"device\":\"video0\",\"head\":$i,\"format\":\"png\"}}" >/dev/null
        echo "$prefix-DSI-$((i + 1)).png"
    done
    exit 0 ;;
stop)
    qmp '{"execute":"system_powerdown"}' >/dev/null || exit 0
    for _ in $(seq 20); do
        sleep 1
        qmp '{"execute":"query-status"}' >/dev/null 2>&1 || exit 0
    done
    qmp '{"execute":"quit"}' >/dev/null 2>&1 || true
    exit 0 ;;
run | gpu | headless) ;;
*) echo "usage: $0 [run|gpu|headless|shot [PREFIX]|stop]" >&2; exit 2 ;;
esac

for f in Image rootfs.qcow2; do
    [ -f "$OUT/$f" ] || { echo "no $OUT/$f: build it in duo-build (vm/build-vm.sh)" >&2; exit 1; }
done
mkdir -p "$RUN"
rm -f "$RUN/qmp.sock" "$RUN/sim.sock"

# QEMU options are comma-separated by design.
# shellcheck disable=SC2054
args=(
    -name duo-vm
    -machine virt,highmem=on -accel hvf -cpu host -smp "$CPUS" -m "$MEM"
    -kernel "$OUT/Image"
    -append "root=/dev/vda rw rootwait console=ttyAMA0 duo2.vm=1 fbcon=map:1${DUO_VM_APPEND:+ $DUO_VM_APPEND}"
    -drive "if=none,id=root,file=$OUT/rootfs.qcow2,format=qcow2,discard=unmap"
    -device virtio-blk-pci,drive=root
    -device "$GPU,id=video0,max_outputs=2,xres=$W,yres=$H"
    -device virtio-multitouch-pci
    -device virtio-keyboard-pci
    -device virtio-tablet-pci
    -device virtio-rng-pci
    -audiodev "$([ "$WHAT" = headless ] && echo none || echo coreaudio),id=snd"
    -device virtio-sound-pci,audiodev=snd
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22"
    -device virtio-net-pci,netdev=net0
    -device virtio-serial-pci
    -chardev "socket,id=sim,path=$RUN/sim.sock,server=on,wait=off"
    -device virtserialport,chardev=sim,name=duo.sim
    -qmp "unix:$RUN/qmp.sock,server=on,wait=off"
)
if [ "$WHAT" = headless ]; then
    args+=(-display none -serial "file:$RUN/console.log")
    exec "$QEMU" "${args[@]}" -daemonize -pidfile "$RUN/qemu.pid"
fi
if [ "$WHAT" = gpu ]; then
    # UTM's build: its ROMs, SPICE with GL (its egl-headless and dbus displays
    # find no GL on macOS), no PNG in screendump.
    # shellcheck disable=SC2054
    args+=(-L "${UTM_APP:-/Applications/UTM.app}/Contents/Resources/qemu" -display none
        -spice "unix=on,addr=$RUN/spice.sock,disable-ticketing=on,gl=on"
        -serial "file:$RUN/console.log")
    echo "duo-vm (GPU): ssh -p $SSH_PORT duo@127.0.0.1; SPICE $RUN/spice.sock; console $RUN/console.log"
    exec "$QEMU" "${args[@]}"
fi
exec "$QEMU" "${args[@]}" -display cocoa,show-cursor=on -serial mon:stdio
