# duo-vm: the phone's system on the Mac

Flashing the phone for every change is slow. Most of duo-os (the compositor,
the shell, Settings, Waydroid, our own daemons, packaging and updates) does not
need the phone's hardware, so it runs in a VM on the Mac with the same root file
system and the same kernel, built for QEMU's `virt` machine as well.

Two VMs, on an Apple Silicon Mac:

| VM | What | Where it runs |
|---|---|---|
| `duo-build` | Debian 13 arm64 Linux for building: the kernel, the root file system (Docker), packages. Native arm64, the phone's architecture; x86_64 tools run under Rosetta | Lima (`vm/lima/duo-build.yaml`) |
| `duo-vm` | The phone's system: two virtual panels (1344x1892, named `DSI-1` and `DSI-2` as on the phone), multitouch, sound, network, ssh, the device simulator | QEMU with HVF on the Mac (`vm/duo-vm.sh`) |

## Set up (once)

```sh
brew install lima qemu nim
make build-vm                        # creates duo-build, binds src/ and out/ to its ext4 disk
limactl shell duo-build              # then, inside, from the repository:
scripts/fetch-linux.sh v7.3.4 src/linux
git -C src/linux switch -c duo2 && git -C src/linux am "$PWD"/kernel/patches/*.patch
docker build -t duo2-build build/
ROOTFS_ONLY=1 scripts/build-images.sh   # the duo2-rootfs image
```

The repository stays the Mac's checkout (shared with the VM over virtiofs); the
kernel tree and all build output live on the VM's own ext4 disk, bound over the
ignored `src/` and `out/` (`vm/lima/setup-work.sh`), since the Mac's file
system is case-insensitive.

## The loop

```sh
make vm-kernel vm-rootfs   # in duo-build -> ../vm-out/{Image,rootfs.qcow2}
make vm-run                # a window with both panels
make sim CMD="pose tent"   # the pretend phone (nim/duo_simctl)
make sim CMD="rotate both 90"
make vm-shot               # /tmp/duo-vm/shot-DSI-1.png, shot-DSI-2.png
make vm-ssh
```

Components go into the running VM the way they go onto the phone: their
`install.sh` over ssh, with `local.env` pointing at `duo@127.0.0.1:2222`.

## The device simulator

`duo-posed` runs in the VM in its `--fake` mode (`vm/overlay`): the real
posture policy and the real requests to duo-wc, with the sensor readings coming
from the virtio-serial port `duo.sim`. `nim/duo_simctl` on the Mac writes
those readings to QEMU's socket (`/tmp/duo-vm/sim.sock`):

| Command | Becomes |
|---|---|
| `pose book\|flat\|laptop\|tent\|closed\|peek\|folded-left\|folded-right\|brochure` | `posture <Microsoft posture>` |
| `posture <name>` | the same, by the sensor's own name |
| `hinge <deg>` | `hinge <deg>` |
| `rotate left\|right\|both 0\|90\|180\|270` | `accel <panel> X Y Z` (gravity in that panel's frame) |
| `accel left\|right X Y Z` | as it is |

## What the VM does not cover

The kernel's phone drivers (panels, touch, GPU, modem, audio, sensors, power
and sleep), Microsoft's touch heat-map library and anything that needs the
SLPI or the modem. Those are tried on the phone, kernels only through
`scripts/duo2-try` (AGENTS.md).

Rendering in duo-vm is in software (Mesa llvmpipe): QEMU from Homebrew has no
virgl on macOS. Fine for the UI, slow for games and video.
