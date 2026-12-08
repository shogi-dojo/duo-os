# nim/: duo-os's own low-level code

duo-os writes its own system programs in [Nim](https://nim-lang.org) (2.4):
new daemons and tools first, then the Python daemons one at a time, each
keeping the original's tests as parity fixtures.

| Path | What |
|---|---|
| `duo_simctl.nim` | `duo-simctl`: moves duo-vm's pretend phone from the Mac (poses, hinge, rotation; [vm/README.md](../vm/README.md)) |
| `duosim/protocol.nim` | its command language, pure (no I/O): commands in, `duo-posed --fake` lines out |
| `oskfloat.nim` | where the floating on-screen keyboard goes, for the future Nim compositor ([docs/design/floating-osk.md](../docs/design/floating-osk.md)); pure |
| `tests/` | host tests (`std/unittest`), including parity with `sensors/duo-posed/posepolicy.py` |

```sh
make nim-test                  # host tests
make simctl                    # out-host/duo-simctl for the Mac
make sim CMD="pose tent"       # send to a running duo-vm
```

## Panel command decoder

Build with `make panel-cmds`, then run
`out-host/qcom-panel-cmds PANEL.dts NODE PROPERTY [TIMING]` on decompiled device
tree source. It reads byte lists or big-endian cells and prints the equivalent
mainline MIPI DSI calls. The timing node defaults to `timing@0`.

## Root filesystem archive filter

The image and VM build scripts compile `filter-export` on the build host.
`make archive-test` checks the streaming filter against synthetic Docker
exports with links, devices, permissions, binary-safe PAX records, and long
paths. The program retains root filesystem records byte for byte, removes
Docker's runtime files, and rebases ESP entries when requested. It accepts
ordinary ustar/PAX archives and GNU long-name records.

## Release image audit

The release builder uses the same archive reader to check both tarballs. The
auditor requires PCRE2 and reads the same private pattern file as the personal
data checker. Keep patterns compatible with both Python byte regexes and
PCRE2. An invalid expression fails the audit without printing the expression.
Run the synthetic release checks with `make audit-test`.

## Battery usage report

The battery component builds a read-only SQLite reporter for Debian ARM64
with `make battery-arm64`. It consumes the existing schema and preserves
the JSON report version used by Duo Settings. The Python collector supplies
the live status and calibration context. Use `make battery-report-test`
to build and test the reporting CLI on a development host with SQLite headers.

## Battery collector

`duo2_battery_stats.nim` is the battery collector service and its
`report [DB]` command, a port of `battery/duo2battery` (Python, kept as the
parity oracle until its removal). `duobattery/sources.nim` reads /proc, sysfs,
debugfs and duo-wc, `duobattery/classify.nim` gives each process its app key,
`duobattery/profile.nim` reads the power figures, `duobattery/model.nim`
estimates each interval and learns the calibration, `duobattery/collect.nim`
holds the timers and calibration groups, `duobattery/collector.nim` takes the
samples and writes the report, and `duobattery/store.nim` writes the store
with the same schema, transactions, JSON text, retention and clear.
`pycompat.nim` keeps the arithmetic identical to Python's: compensated
`sum()`, the same operation order, no fused multiply-add, and `repr` floats.

`tests/test_battery_model.nim` replays `tests/fixtures/battery_model.json`,
which holds the Python collector's output for the `test_battery.py` cases and
for a 100-interval day through the calibration groups and the store. Every
number must match. The fixture came from Python 3.13 on Debian 13 and stays
as the parity record after the Python collector is removed.
`tests/test_battery_sources.nim` replays `tests/fixtures/battery_sources.json`
(the readers' parsers and the process keys) and the 10 s look's clock
accounting with fake clocks.
