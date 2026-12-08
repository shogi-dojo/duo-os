# nim/: duo-os's own low-level code

duo-os writes its own system programs in [Nim](https://nim-lang.org) (2.4):
new daemons and tools first, then the Python daemons one at a time, each
keeping the original's tests as parity fixtures.

| Path | What |
|---|---|
| `duo_simctl.nim` | `duo-simctl`: moves duo-vm's pretend phone from the Mac (poses, hinge, rotation; [vm/README.md](../vm/README.md)) |
| `duosim/protocol.nim` | its command language, pure (no I/O): commands in, `duo-posed --fake` lines out |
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
