# duo-os developer loop on an Apple Silicon Mac (vm/README.md).
#
#   make build-vm        create and start the duo-build Linux VM (Lima, once); it
#                        shares DUO_WORKSPACE (default: the repository's parent)
#   make vm-kernel      build the VM kernel in duo-build
#   make vm-rootfs       build the VM root image in duo-build
#   make vm-run          duo-vm in a window: both panels
#   make vm-gpu          duo-vm with the guest's GL on the Mac's GPU (UTM.app's QEMU; no window yet)
#   make vm-headless     duo-vm without a window (console in /tmp/duo-vm)
#   make vm-shot         screenshots of both panels -> /tmp/duo-vm/shot-DSI-*.png
#   make vm-stop         power duo-vm off
#   make vm-ssh          ssh into duo-vm
#   make vm-test         boot duo-vm headless: compositor, both panels, posture, Waydroid
#   make nim-test        host tests of our Nim code
#   make simctl          build nim/duo-simctl for the Mac
#   make sim CMD="pose tent"   move the pretend phone
LIMA      ?= limactl
BUILD_VM  ?= duo-build
# The folder shared with duo-build: the one that holds this repository.
DUO_WORKSPACE ?= $(abspath $(CURDIR)/..)
LIMA_MOUNT = --set '.mounts[0].location = "$(DUO_WORKSPACE)"'
INVM      = $(LIMA) shell --workdir $(CURDIR) $(BUILD_VM)
NIMCACHE  ?= $(HOME)/.cache/nim/duo-os
SIMCTL     = out-host/duo-simctl
HOST_TOOLS = out-host/$(shell uname -s)-$(shell uname -m)
ARCHIVE_FILTER = $(HOST_TOOLS)/filter-export
RELEASE_AUDIT = $(HOST_TOOLS)/release-audit
BATTERY_REPORT = $(HOST_TOOLS)/duo2-battery-report
BATTERY_SOURCES = nim/duo2_battery_report.nim nim/duobattery/report.nim nim/duobattery/readonly_store.nim
BATTERY_STATS_SOURCES = nim/duo2_battery_stats.nim $(wildcard nim/duobattery/*.nim)

.PHONY: build-vm vm-kernel vm-rootfs vm-run vm-gpu vm-headless vm-shot vm-stop vm-ssh vm-test nim-test simctl sim panel-cmds filter-export-path archive-test release-audit-path audit-test battery-arm64 battery-report-test

build-vm: ## create (once) and start the build VM, then its src/ and out/ mounts
	$(LIMA) list -q | grep -qx $(BUILD_VM) || $(LIMA) create --tty=false --name=$(BUILD_VM) $(LIMA_MOUNT) vm/lima/duo-build.yaml
	@# an existing VM follows a moved workspace (limactl edit needs it stopped)
	[ "$$($(LIMA) list --format '{{.Status}}' $(BUILD_VM))" = Running ] || $(LIMA) edit --tty=false $(LIMA_MOUNT) $(BUILD_VM)
	$(LIMA) start --tty=false $(BUILD_VM)
	$(INVM) sudo vm/lima/setup-work.sh

vm-kernel:
	$(INVM) vm/build-vm.sh kernel

vm-rootfs:
	$(INVM) vm/build-vm.sh rootfs

vm-run:
	vm/duo-vm.sh run

vm-gpu:
	vm/duo-vm.sh gpu

vm-headless:
	vm/duo-vm.sh headless

vm-shot:
	vm/duo-vm.sh shot

vm-stop:
	vm/duo-vm.sh stop

vm-ssh:
	ssh -p $${DUO_VM_SSH:-2222} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null duo@127.0.0.1

vm-test: $(SIMCTL)
	vm/vm-test.sh

nim-test:
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/tests tests/test_protocol.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/posture-tests tests/test_posture_policy.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/wc-sensor-tests tests/test_wc_connection.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/brightness-tests tests/test_brightness.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/ssc-tests tests/test_ssc_messages.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/panel-tests tests/test_qcom_panel_cmds.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/battery-model tests/test_battery_model.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/battery-sources tests/test_battery_sources.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/oskfloat-tests tests/test_oskfloat.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/screencast-tests tests/test_screencast.nim
	cd nim && nim c -r --hints:off --nimcache:$(NIMCACHE)/autosleep-policy-tests tests/test_autosleep_policy.nim

simctl: $(SIMCTL)
$(SIMCTL): nim/duo_simctl.nim nim/duosim/protocol.nim nim/duosensors/posture_policy.nim
	@mkdir -p $(@D)
	nim c --hints:off -d:release --nimcache:$(NIMCACHE)/simctl -o:$@ nim/duo_simctl.nim

sim: $(SIMCTL)
	$(SIMCTL) $(CMD)

.PHONY: brightness-arm64 ssc-arm64 posed-arm64
brightness-arm64: sensors/duo-brightness/out/duo-brightness

sensors/duo-brightness/out/duo-brightness: nim/duo_brightness.nim $(wildcard nim/duosensors/*.nim) sensors/build-native.rb build/nim-arm64/Dockerfile
	sensors/build-native.rb duo-brightness

ssc-arm64: sensors/duo-posed/out/duo2-ssc

sensors/duo-posed/out/duo2-ssc: nim/duo2_ssc.nim $(wildcard nim/duosensors/*.nim) sensors/build-native.rb build/nim-arm64/Dockerfile
	sensors/build-native.rb duo2-ssc

posed-arm64: sensors/duo-posed/out/duo-posed

sensors/duo-posed/out/duo-posed: nim/duo_posed.nim $(wildcard nim/duosensors/*.nim) sensors/build-native.rb build/nim-arm64/Dockerfile
	sensors/build-native.rb duo-posed

panel-cmds:
	@mkdir -p out-host
	nim c --hints:off -d:release --nimcache:$(NIMCACHE)/panel-cmds -o:out-host/qcom-panel-cmds nim/qcom_panel_cmds.nim

# Keep Linux and macOS builds separate in checkouts shared through Lima.
$(ARCHIVE_FILTER): nim/filter_export.nim nim/tar_stream.nim
	@mkdir -p "$(@D)"
	nim c --hints:off -d:release --nimcache:"$(NIMCACHE)/filter-export" -o:"$@" "$<"

filter-export-path: $(ARCHIVE_FILTER)
	@printf '%s\n' "$(CURDIR)/$(ARCHIVE_FILTER)"

archive-test: $(ARCHIVE_FILTER)
	python3 -B scripts/tests/filter_export_fixture.py "$(ARCHIVE_FILTER)"

$(RELEASE_AUDIT): nim/release_audit.nim nim/tar_stream.nim
	@mkdir -p "$(@D)"
	libs=$$(pkg-config --libs libpcre2-8) && nim c --hints:off -d:release --passL:"$$libs" --nimcache:"$(NIMCACHE)/release-audit" -o:"$@" "$<"

release-audit-path: $(RELEASE_AUDIT)
	@printf '%s\n' "$(CURDIR)/$(RELEASE_AUDIT)"

audit-test: $(RELEASE_AUDIT) $(ARCHIVE_FILTER)
	python3 -B scripts/tests/release_audit_fixture.py "$(RELEASE_AUDIT)" "$(ARCHIVE_FILTER)"

$(BATTERY_REPORT): $(BATTERY_SOURCES)
	@mkdir -p "$(@D)"
	nim c --hints:off -d:release --nimcache:"$(NIMCACHE)/battery-report" -o:"$@" "$<"

battery-report-test: $(BATTERY_REPORT)
	python3 -B battery/tests/report_fixture.py "$(BATTERY_REPORT)"

battery-arm64: battery/out/duo2-battery-stats

battery/out/duo2-battery-stats: $(BATTERY_STATS_SOURCES) battery/build-aarch64.sh build/nim-arm64/Dockerfile
	battery/build-aarch64.sh

.PHONY: screencast-arm64
screencast-arm64: shell/duo-screencast/out/duo-screencast

shell/duo-screencast/out/duo-screencast: nim/duo_screencast.nim $(wildcard nim/duoscreencast/*.nim) shell/duo-screencast/build-aarch64.sh build/nim-arm64/Dockerfile
	shell/duo-screencast/build-aarch64.sh
