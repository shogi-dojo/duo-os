# Changelog

All notable changes to OpenDuo are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/) (0.x until 1.0). The version lives in
the `VERSION` file at the repository root; a build is identified by its UTC date
and git short hash, for example `20261116.71fc19a`.

## [Unreleased]

Development state: `0.1.0-dev`. The first public release will be 0.1.0.

### Developer tooling
- Port the AppStream scanner, CI change detection, Mac QEMU launcher, Debian package builder, and build stamp to Ruby 4.0.
- Port the offline Qualcomm display decoder, root filesystem archive filter, and release image audit to Nim.
- Build the Firefox preferences and polkit rules from Civet sources.
- Run the screencast chooser, screenshot gate, sharing notification, and developer command in Nim.
- Build battery usage reports with Nim using the existing SQLite history.
- Port the automatic sleep timing, charging holds, and battery check policy to Nim for host parity tests. The installed daemon still uses Python.
- Port the battery collector's estimate, calibration and store writer to Nim, matching the Python collector bit for bit.
- battery: the collector service and `duo2-battery-stats report` are one native Nim program; the package no longer needs Python.
- duo-apps: generate the featured-app catalog with Ruby on the development host.
- Design of the floating on-screen keyboard for the future Nim compositor
  (`docs/design/floating-osk.md`) and its placement rules in Nim
  (`nim/oskfloat.nim`, host tests only; nothing runs on a phone yet).

### Sensors

- Run the posture daemon, automatic brightness, and sensor diagnostics through the native Nim SSC client.

### Status bar
- Compositor: a window spanning both panels ends above the on-screen
  keyboard on both, so a text field across the hinge (Claude Desktop's
  prompt) is no longer half under it. Tried on a Surface Duo 2.
- Shell: with both panels lit side by side the two status bars read as one
  across the hinge: the clock and notifications on the left panel, the status
  icons and buttons on the right, nothing twice. One panel shows it all.
- Shell: a full screen button in the status bar spans the focused app across
  both panels and back. Tried by hand on a Surface Duo 2 (book posture).

### Claude
- `apps/claude`: Claude Desktop (Anthropic's Linux beta) and Claude Code from
  Anthropic's apt repositories, with a Claude Code launcher in the app grid
  (`duo2-claude-setup install`; not in a built image). Installed on a Surface
  Duo 2 and the desktop app opened; signing in and daily use not tested yet.

### Navigation gestures (from majestycu/OpenDuo)
- Compositor: a swipe up from the bottom moves the panel's windows with the
  finger (they shrink and rise, springing back if it stays short); a quick
  flick goes home even when short (0.6 px/ms); windows open and go home on a
  quicker spring (90 % in ~140 ms). Tried by hand on a Surface Duo 2.
- Compositor: an overview card swiped or flicked away is gone at once (the
  others close up); it comes back only if the app does not answer (with
  the force-close button). Edge swipes are taken at 32 px (was 48).

### Video
- Retire the opt-in Chromium YouTube launcher and its codec extension. The
  uninstall script preserves existing Chromium profile data.

### Hardware
- Mainline Linux 7.3 on the Surface Duo 2 (SM8350) with Debian 13 (trixie).
- Both panels at 90 Hz, GPU acceleration (Mesa freedreno/turnip), touch on both
  panels including stitched mode across the hinge.
- WiFi, Bluetooth, modem calls (2G fallback), SMS, mobile data, eSIM, GNSS
  location, speakers, microphones, haptics, cameras, hardware video decoding.
  Wake-on-WLAN is built but off by default and not tested yet.
- WiFi: when the driver cannot recover from a firmware crash, it reloads the
  device instead of leaving a dead radio that later froze all networking.
- Sensors: accelerometers, hinge angle and posture, ambient light with automatic
  brightness, proximity, magnetometers (the screen off at the ear during calls
  is built, not yet tried in a real call).
- Deep sleep with timed autosleep, wake sources, battery health figures and
  temperature handling; Microsoft's "Long Life" charge hold exposed (where it
  stops charging is not measured yet).
- Boot splash on both panels, shown from the initramfs; a rescue boot entry.

### Compositor
- Own dual-screen Wayland compositor (Smithay): windows span or snap across the
  panels, laptop and desktop layouts, rotation, screen casting, idle inhibit,
  XWayland.

### Shell & Settings
- Touch-first home screen, app drawer, on-screen keyboard with word completion
  and Hungarian accents, lock screen with PIN.
- Settings: network, display, appearance (light/dark), battery, sound, mobile
  and eSIM, hotspot, Android apps, pen, security, developer options, and an
  About page with the OpenDuo version, build id and kernel.
- System updates and backups with snapshots; Settings > Updates checks daily,
  shows what's new, installs with a snapshot first (on the charger or at 50 %
  battery), can install at night (off by default), and offers a testing channel
  in developer mode.
- Settings > eSIM reads the operator's activation code from its QR code: with
  the camera (the ultra-wide first, a live view) or from a picture such as a
  screenshot; typing it stays as the third way. Factory test profiles are
  marked as such, a download shows its progress, and a finished download
  offers to switch to the new profile.
- Settings > SIM card chooses the SIM in use: the SIM card in the tray or the
  eSIM. The modem takes calls, messages and data only on its first logical
  slot, so the chosen SIM is moved there (`duo2-sim use`); switching on an
  eSIM profile while the tray's SIM is in use offers the switch.

### Pen
- Surface Slim Pen 2 (the pen tested): pressure, tilt, eraser, the Bluetooth top
  button, scrolling, haptic feedback for apps, pen firmware update. Charging in
  the pen cover is drafted, not enabled.
- The pen's writing feel comes from timing rather than a fixed beat: an
  irregular grain that follows speed and pressure, a firmer tick at the touch
  and on sharp turns.

### Apps
- Android apps through Waydroid, with clipboard, notifications and names.
- Video playback in the browser with hardware decoding.
- Pen-aware games and tools, for example Nibfair.

### Install
- A release image (root and ESP, built from OpenDuo's own packages, so updates
  work from the first start) and one script on a Linux computer,
  `scripts/install-openduo.sh`: it backs up every partition of the phone
  (checked), partitions, writes the images and the WOA UEFI (pinned downloads,
  checked), and never touches the modem's partitions or another phone.
- No vendor file in any image: `duo2-stock-import` reads the firmware, the touch
  runtime, the sensor calibration, the camera tables and the power profile from
  the phone's own stock partitions at the first start, then restarts once.
- Tried end to end on a phone put back to stock Android: the installer (about
  4 minutes from a computer), the first start with the firmware import, and
  the way back to Android ([docs/RESTORE.md](docs/RESTORE.md)).
- The installer numbers its steps, says how long each one usually takes and
  took, shows the progress of the big copies (percent, speed, time left), and
  explains "no permissions" from adb or fastboot on Linux; `udev-rules.sh`
  (next to it in the release) sets up the USB access once.
- WiFi works from the first start: the image enables `wpa_supplicant@wlan0`
  with an empty configuration that Settings > WiFi saves networks into.
- The first start's clock begins at the image's build date instead of a date
  months earlier, until the network sets it.

### Security
- Firewall closed by default; SSH only in developer mode, key login only.
- Optional encryption of user data tied to the PIN (fscrypt, direct boot,
  recovery key).
- Bug reports with personal identifiers masked.

### Fixed
- A phone that froze right after an update could come back with OpenDuo's
  own scripts and services empty (no mobile network, no automatic sleep): the
  packages' installers wrote them without syncing. Every package and the
  updater now sync before the update counts as done. Settings > Updates also
  says plainly that it does not install while a test kernel runs.
- WiFi could stop working (connected, nothing getting through) or crash, and
  once a failed recovery wedged the whole phone: the link to the WiFi chip ran
  at PCIe Gen3, where it reported errors; it is held at Gen2 now, as the stock
  kernel does. A WiFi firmware that stops answering without crashing is now
  restarted by the driver (a few seconds without WiFi instead of hours).
- On a fresh install the sensors only logged what they would do: rotation,
  the poses, the peek screen, the hinge text and blanking a closed phone did
  nothing until Settings > Rotation & poses > "Use the sensors" was switched
  on. They are on from the start now; an update switches them on where the
  configuration was never changed.
- A closed phone goes dark also with "Automatic poses" off (it lights again
  when opened, in the pose it had), and also when it was already closed as
  the sensors started (the hinge angle decides while the posture sensor has
  said nothing yet: one night the panels of a closed phone stayed lit).
- Automatic sleep was held on every fresh install (a bring-up default), so
  the phone never slept, closed or not. It is on from the start; an update
  removes the hold the installer made and keeps one switched off by the user.
- The first start's firmware import refused a phone whose copy of the sensor
  configuration beside its registry was older than the registry itself (the
  sensors step failed, so no touch, WiFi or sensors). It now checks what the
  sensor DSP reads: the registry's version against the vendor configuration's
  (issue #1).
- An eSIM download that failed said only lpac's internal step name (for
  example `es9p_initiate_authentication`); it now says what went wrong (no
  internet, what the operator's server answered, a confirmation code missing)
  with the step under it, logs the steps (`journalctl -t duo2-esim`, no
  identifiers), and a download counts as done only when the chip lists the
  new profile.
- The eSIM page started two lpac processes at once, and one of them could
  crash; lpac now runs one at a time.
- `duo2-sim primary 2` could never make the eSIM the SIM in use: the modem
  opens the primary subscription only on its first logical slot, and the
  request on the second one was refused. It now moves the slot there.
- A network saved in Settings > WiFi no longer leaves wpa_supplicant's
  configuration, with the network's key, readable by every user.
- The image no longer carries the D-Bus machine id made during its build
  (the same on every phone): D-Bus reads the phone's own, made at its first
  start.
- The lock screen's keypad digits sit in the middle of their circles.
- A new kernel's health check read the compositor and touch as failed while
  they ran, so every packaged kernel went back to the previous one.
- An update no longer stops Android apps from starting on a phone whose
  Waydroid was patched by an earlier version of OpenDuo's patch.
- An Android app on one panel is fitted into its window again after the phone
  is turned and after it leaves a span or full screen; it used to come up cut
  off (not tested on the phone yet).
- Starting an Android app while Android is not running shows "Starting
  Android apps..." on that panel, and its window opens there even when it
  takes Android ~20 s to start (not tested on the phone yet).
- USB data to a computer works again (networking, the serial console), also
  after the cable is unplugged and plugged in again: the USB controller follows
  the role the USB-C port reports and starts afresh on every attach. USB
  tethering is not tested yet.
- The video decoder no longer stays stuck until the next restart after its
  firmware crashes: the kernel restarts the firmware. A video the decoder
  cannot play no longer leaves a kernel warning behind.

### Tooling
- Image build from the repository (`scripts/build-images.sh`), kernel and
  initrd try-boot with automatic fallback, install scripts for a running phone.
- Test suites for the shell, settings, maintenance and devmode components.
- One version source (`VERSION`) stamped into `/etc/os-release`, Settings >
  About, bug reports and the packages' versions.
- Over-the-air updates without reflashing: a Debian package for every OpenDuo
  component, built reproducibly in containers; a signed apt repository with
  stable and testing suites, published by a release workflow; packaged kernels
  with their own boot entries, boot counting, health checks (compositor, touch,
  network) and automatic fallback to the previous kernel ([docs/UPDATES.md](docs/UPDATES.md)).
- Development on an Apple Silicon Mac ([vm/README.md](vm/README.md)): a Debian 13
  arm64 build VM (Lima) that builds the kernel and image natively, and duo-vm,
  the phone's root file system on QEMU with two virtual panels named like the
  phone's, ssh and a device simulator (`nim/duo_simctl`, our first Nim code)
  that feeds duo-posed's `--fake` mode. Not a replacement for testing drivers
  on the phone. `make vm-test` boots it headless and checks duo-wc on both
  panels, a posture change and Waydroid's prerequisites; `make vm-gpu` runs
  it on UTM.app's QEMU with the guest's GL on the Mac's GPU (virgl; no window
  yet, SPICE only).
- `scripts/install-openduo.sh` also runs on macOS (BSD `stat`, `shasum`, copy
  progress through `lsof`; `wc -l` output compared as a number).
