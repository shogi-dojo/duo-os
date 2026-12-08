#!/usr/bin/env bash
# Build duo-vm's inputs, in the duo-build VM (vm/lima): the VM kernel and the
# root image, into $DUO_VM_OUT (default ../vm-out next to the repository, which
# the Mac sees too: vm/duo-vm.sh runs QEMU there).
#
#   vm/build-vm.sh [kernel|rootfs|all]
#
# kernel  src/linux-vm, a git worktree of src/linux (branch duo2) with
#         kernel/vm-patches on top (branch duo2-vm; never the phone's tree),
#         built with kernel/config/vm.config merged after duo2.config into
#         out/linux-vm, its modules into out/vm-modules
# rootfs  the phone's root file system (the duo2-rootfs Docker image, made by
#         FIRMWARE=none ROOTFS_ONLY=1 scripts/build-images.sh), the VM kernel's modules and
#         vm/overlay, as an ext4 image converted to qcow2
#
# Needs: src/linux (CONTRIBUTING.md), the duo2-build image, sudo (the root
# tree keeps its owners), qemu-img.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
OUT=${DUO_VM_OUT:-$(cd "$R/.." && pwd)/vm-out}
WHAT=${1:-all}
ROOT_SIZE=${DUO_VM_ROOT_SIZE:-16G}
case $WHAT in kernel | rootfs | all) ;; *) echo "usage: $0 [kernel|rootfs|all]" >&2; exit 2 ;; esac
mkdir -p "$OUT"

kernel() {
    local wt=$R/src/linux-vm
    if [ ! -d "$wt" ]; then
        git -C "$R/src/linux" worktree add -B duo2-vm "$wt" duo2
    else
        git -C "$wt" checkout -q -B duo2-vm duo2
    fi
    if compgen -G "$R/kernel/vm-patches/*.patch" >/dev/null; then
        git -C "$wt" -c user.name=duo-vm -c user.email=duo-vm@localhost am -q "$R"/kernel/vm-patches/*.patch
    fi
    SRC=src/linux-vm O=out/linux-vm KSUFFIX=-vm EXTRA_CONFIG=kernel/config/vm.config \
        "$R/scripts/build-kernel.sh" all
    rm -rf "$R/out/vm-modules"
    docker run --rm -u "$(id -u):$(id -g)" -v "$R":/work duo2-build bash -c "
        cd /work/src/linux-vm &&
        make -s ARCH=arm64 CROSS_COMPILE=\${CROSS_COMPILE-aarch64-linux-gnu-} O=/work/out/linux-vm \
            LOCALVERSION=-vm INSTALL_MOD_PATH=/work/out/vm-modules INSTALL_MOD_STRIP=1 modules_install"
    cp "$R/out/linux-vm/arch/arm64/boot/Image" "$OUT/Image"
    echo "kernel: $OUT/Image ($(cat "$R/out/linux-vm/include/config/kernel.release"))"
}

rootfs() {
    docker image inspect duo2-rootfs >/dev/null 2>&1 ||
        { echo "no duo2-rootfs image: FIRMWARE=none ROOTFS_ONLY=1 scripts/build-images.sh" >&2; exit 1; }
    [ -d "$R/out/vm-modules/lib/modules" ] || { echo "no VM modules: $0 kernel" >&2; exit 1; }
    local tree=/work/vm-root img=$R/out/vm-root.img filter
    filter=$(make -s -C "$R" filter-export-path)
    (
        cid=$(docker create --platform linux/arm64 duo2-rootfs /bin/true)
        trap 'docker rm "$cid" >/dev/null' EXIT
        docker export "$cid" | "$filter" "$R/out/vm-rootfs.tar"
    )
    sudo rm -rf "$tree"
    sudo mkdir -p "$tree"
    sudo tar -xpf "$R/out/vm-rootfs.tar" -C "$tree"
    sudo cp -a "$R"/out/vm-modules/lib/modules/. "$tree/usr/lib/modules/"
    sudo cp -a "$R"/vm/overlay/. "$tree/"
    rm -f "$img"
    sudo mke2fs -q -t ext4 -L linux -d "$tree" "$img" "$ROOT_SIZE"
    sudo chown "$(id -u):$(id -g)" "$img"
    qemu-img convert -O qcow2 "$img" "$OUT/rootfs.qcow2"
    rm -f "$img"
    echo "rootfs: $OUT/rootfs.qcow2"
}

case $WHAT in
kernel) kernel ;;
rootfs) rootfs ;;
all) kernel; rootfs ;;
esac
