# Video decoding

## Kernel and players

The SM8350 video core is driven by the mainline `iris` driver
(`qcom_iris`; the venus driver is not used) with the stock firmware
`vpu20_4v.mbn` (Gen1 HFI; `scripts/collect-firmware.sh` assembles it from
the phone's own vendor image; it is never committed). It provides
`/dev/video0` ("Iris Decoder", V4L2 stateful mem2mem: H.264, HEVC and VP9 in,
NV12 out) and `/dev/video1` ("Iris Encoder"). There is **no AV1** in this
decoder, and 10-bit streams (VP9 profile 2, HEVC Main 10) are rejected by the
Gen1 driver.

- The node needs `dma-coherent` in the device tree (kernel patches); without
  it a 1080p H.264 playback in Celluloid cost 92 % of a core, with it 32-43 %.
- mpv/Celluloid use `v4l2m2m-copy` for H.264 and HEVC
  (`rootfs/overlay/etc/mpv/mpv.conf`, `duo2-hwdec.lua`); GStreamer's
  `v4l2h264dec`, `v4l2h265dec` and `v4l2vp9dec` rank at `primary + 1`, so
  `playbin3` picks them. Output was bit-exact against software decoding for
  H.264 and HEVC at 1080p and 2160p, and for VP9 with GStreamer.
- The core suspends (runtime PM) about 1.5 s after decoding stops, with all
  clocks, power domains and bandwidth votes released.
- The encoder node stays `root:root 0600` (`72-duo2-video.rules`): browsers
  and players run as the GUI user, which must not open it. Browsers probe
  every `/dev/video*`, so never run one as root, and do not use
  `v4l2-ctl --list-devices` (it opens every node): read
  `/sys/class/video4linux/video*/name` instead.

## Browsers

- **Chromium (Debian):** the V4L2 stateful decoder is compiled in but needs
  `--enable-features=PreferV4L2VideoAcceleration` and, because the GPU
  sandbox on plain Linux does not allow `/dev/videoN`, `--disable-gpu-sandbox`.
  With both, H.264 plays on the video core with no dropped frames (about
  55 % of a core against 137 % in software; the Pi's builds avoid the
  sandbox switch with a patch). VP9 plays, but ending a session or changing
  resolution mid-stream crashes the Gen1 firmware (the driver restarts the
  core); the probe kernel with linux-next fixes did not show it. Until then
  use H.264.
- **Firefox ESR:** the V4L2 path exists but accepts only DRM-PRIME frames,
  which Debian's FFmpeg does not produce, so it stays in software (it needs
  the Raspberry Pi FFmpeg build and hardware WebRender).
- **Angelfish (QtWebEngine):** software only; no switch changes that.
- **YouTube:** use Pipeline from Flathub for hardware decoding. To remove a
  previous installation of the retired Chromium launcher, run
  `video/install.sh` on the development machine. Its Chromium profile is
  preserved.

## Test tools

`scripts/duo2-video-test` (on the development machine): `clips` makes the
test clips and copies them to the phone, `check` compares hardware and
software decoding frame by frame and plays the clips in mpv and GStreamer in
real time, `celluloid CLIP` measures a clip in Celluloid. The browser
measurements above were made with tools kept in the development repository.
