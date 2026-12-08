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
