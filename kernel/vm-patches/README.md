# kernel/vm-patches: duo-vm only

Patches for the duo-vm kernel (QEMU's `virt` machine on the Mac,
[vm/README.md](../../vm/README.md)), applied by `vm/build-vm.sh kernel` on a
separate branch (`duo2-vm`, in the worktree `src/linux-vm`) on top of the
phone's series. They are **never** part of `kernel/patches/` and never go into
a phone kernel; each one is also behind a config symbol that only
`kernel/config/vm.config` sets.

| Patch | Why |
|---|---|
| `0001-BRING-UP-drm-virtio-Name-the-outputs-DSI-n-for-duo-v.patch` | The virtio-gpu outputs are named `DSI-1`, `DSI-2` like the phone's panels, so duo-wc runs unchanged (`CONFIG_DRM_VIRTIO_GPU_DSI_NAMES`) |
| `0002-BRING-UP-drm-virtio-Connect-every-output-as-a-panel-.patch` | QEMU sizes and enables only the first head unless a display front end sizes the others; under the same symbol every output is connected and takes the first one's size (both panels 1344x1892) |

The patches carry no `Signed-off-by:` (AGENTS.md: only the human author adds it).
