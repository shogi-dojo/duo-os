## Parity of the battery collector's readers and process classification with
## the Python collector (fixtures/battery_sources.json, from the Parsing and
## Classifying cases of battery/tests/test_battery.py), and the 10 s look's
## clock accounting (its Polling cases). Run from nim/:
##   nim c -r tests/test_battery_sources.nim
import std/[algorithm, json, options, os, strutils, tables, unittest]
import ../duobattery/[classify, collector, sources]

let fixture = parseJson(readFile(currentSourcePath.parentDir / "fixtures" / "battery_sources.json"))

proc optStr(node: JsonNode): Option[string] =
  if node != nil and node.kind == JString: some(node.getStr) else: none(string)

proc infoOf(j: JsonNode): ProcInfo =
  result = ProcInfo(kthread: j{"kthread"}.getBool, comm: j{"comm"}.getStr,
    cgroup: j{"cgroup"}.getStr, desktop: optStr(j{"desktop"}), flatpak: optStr(j{"flatpak"}))
  if j{"uid"} != nil and j["uid"].kind == JInt: result.uid = some(j["uid"].getBiggestInt.int64)
  if j{"argv"} != nil:
    for a in j["argv"]: result.argv.add a.getStr

proc qcomJson(st: Option[QcomStat]): JsonNode =
  if st.isNone: newJNull()
  else: %*{"count": st.get.count, "entered": st.get.entered, "exited": st.get.exited,
           "sleep": st.get.sleep}

suite "battery sources (parity with the Python collector)":
  test "pid stat, awkward names and malformed lines":
    for c in fixture["stat"]:
      let want = c[1]
      var got: Option[PidStat]
      try: got = some(parseStat(c[0].getStr))
      except ValueError: got = none(PidStat)
      check got.isSome == (want.kind != JNull)
      if got.isSome and want.kind != JNull:
        let s = got.get
        check s.comm == want["comm"].getStr
        check s.state == want["state"].getStr
        for (k, v) in [("ppid", s.ppid), ("flags", s.flags), ("utime", s.utime),
            ("stime", s.stime), ("cutime", s.cutime), ("cstime", s.cstime),
            ("threads", s.threads), ("start", s.start), ("processor", s.processor)]:
          check v == want[k].getBiggestInt

  test "/proc/stat and time_in_state":
    for c in fixture["proc_stat"]:
      var got = newJObject()
      for cpu, t in parseProcStat(c[0].getStr): got[$cpu] = %*[t.task, t.irq]
      check got == c[1]
    for c in fixture["time_in_state"]:
      var got = newJObject()
      for khz, s in parseTimeInState(c[0].getStr, fixture["clk_tck"].getInt): got[$khz] = %s
      check got == c[1]

  test "qcom_stats, the sleep in progress and the tick clock":
    for c in fixture["qcom"]:
      let st = parseQcomStats(c[0].getStr)
      if c[1].kind == JNull: check st.isNone
      else: # a line the file lacks reads as 0, as Python's st.get(k, 0)
        var want = %*{"count": 0, "entered": 0, "exited": 0, "sleep": 0}
        for k, v in c[1]: want[k] = v
        check qcomJson(st) == want
      if st.isSome: check sleepTicks(st.get, 1600) == c[2].getFloat
      else: check c[2].kind == JNull
    var clock: TickClock
    for c in fixture["tick_clock"]:
      var stats: OrderedTable[string, Option[QcomStat]]
      for name, st in c[1]:
        stats[name] = if st.kind == JNull: none(QcomStat)
          else: some(QcomStat(entered: st["entered"].getBiggestInt,
                              exited: st["exited"].getBiggestInt, sleep: st["sleep"].getBiggestInt))
      clock.observe(c[0].getFloat, stats)
      check clock.offset.get == c[2].getFloat
      check clock.now(c[0].getFloat) == c[3].getFloat

  test "DRM clients and fdinfo":
    var got = newJObject()
    for cid, pid in parseDrmClients(fixture["drm_clients"][0].getStr): got[$cid] = %pid
    check got == fixture["drm_clients"][1]
    for c in fixture["drm_fdinfo"]:
      let info = parseDrmFdinfo(c[0].getStr)
      if c[1].kind == JNull: check info.isNone
      else:
        check info.isSome
        check %*[info.get.cid, info.get.ns, info.get.cycles] == c[1]
    check drmFds(getCurrentProcessId()).len == 0 # this process has no DRM file
    check drmFds(4194311).len == 0 # no such process

  test "Bluetooth hci_dev_info":
    for c in fixture["hci"]:
      let hex = c[0].getStr
      var buf: seq[byte]
      for i in countup(0, hex.len - 2, 2): buf.add byte(parseHexInt(hex[i .. i + 1]))
      check buf.len == HciInfoSize
      let bt = parseHciDevInfo(buf)
      check %*{"up": bt.up, "bytes": bt.bytes, "pkts": bt.pkts} == c[1]

  test "windows shown on a lit panel":
    for c in fixture["visible_apps"]:
      var got: seq[string]
      for app in visibleApps(c[0]).keys: got.add app
      got.sort()
      var want: seq[string]
      for app in c[1]: want.add app.getStr
      check got == want

  test "process keys":
    for c in fixture["classify"]:
      check classify(infoOf(c[0]), c[1].getStr) == c[2].getStr
    for c in fixture["proc_name"]:
      var argv: seq[string]
      for a in c[1]: argv.add a.getStr
      let (name, path) = procName(c[0].getStr, argv)
      check %*[name, path] == c[2]
    for c in fixture["window_key"]:
      let key = windowKey(c[0].getStr)
      check (if key.isSome: %key.get else: newJNull()) == c[1]
    for c in fixture["exec_program"]:
      let prog = execProgram(c[0].getStr)
      check (if prog.isSome: %prog.get else: newJNull()) == c[1]
    for c in fixture["flatpak"]:
      let id = parseFlatpakInfo(c[0].getStr)
      check (if id.isSome: %id.get else: newJNull()) == c[1]

  test "window aliases from system desktop files":
    let d = getTempDir() / "duo-battery-desktop-" & $getCurrentProcessId()
    createDir(d)
    defer: removeDir(d)
    writeFile(d / "org.gnome.TextEditor.desktop", "[Desktop Entry]\nName=Text Editor\n" &
      "Exec=gnome-text-editor %U\n[Desktop Action new-window]\nExec=gnome-text-editor --new-window\n")
    writeFile(d / "x.desktop", "[Desktop Entry]\nExec=env GDK_BACKEND=wayland /usr/bin/xprog\n")
    writeFile(d / "f.desktop", "[Desktop Entry]\nExec=flatpak run f\n")
    check windowAliases("org.gnome.TextEditor", [d]) ==
      @["app:org.gnome.TextEditor", "exe:gnome-text-editor"]
    check windowAliases("x", [d]) == @["app:x", "exe:xprog"]
    check windowAliases("f", [d]) == @["app:f"]
    check windowAliases("nofile", [d]) == @["app:nofile"]
    check windowAliases("waydroid.com.a.b", [d]) == @["android:com.a.b"]
    check windowAliases("bad id", [d]).len == 0

suite "the 10 s look (Polling)":
  var now = [1000.0, 50.0, 50.0] # wall, boottime, monotonic
  var screen = @[(lit: false, brightness: 0.0), (lit: false, brightness: 0.0)]
  var state: JsonNode = nil
  proc fresh(): Collector =
    now = [1000.0, 50.0, 50.0]
    screen = @[(false, 0.0), (false, 0.0)]
    state = nil
    newTestCollector(proc (): Clocks = (now[0], now[1], now[2]),
      proc (): seq[tuple[lit: bool, brightness: float]] = screen,
      proc (): JsonNode = state)
  proc step(c: Collector, awake: float, suspended = 0.0) =
    now[0] += awake + suspended
    now[1] += awake + suspended
    now[2] += awake
    c.poll()

  test "suspended time is standby and a period":
    let c = fresh()
    c.step(10)
    c.step(2, suspended = 120) # an rtcwake: monotonic stood still
    c.step(10)
    check abs(c.acc.awakeS - 22) < 1e-9
    check abs(c.acc.suspendedS - 120) < 1e-9
    check abs(c.acc.offAwakeS - 22) < 1e-9
    check c.grouper.pending.periods == @[(1132.0 - 120, 1132.0, "suspend")]
    c.step(10, suspended = 0.2) # the clocks read a moment apart: not a suspend
    check abs(c.acc.suspendedS - 120) < 1e-9

  test "lit panels, brightness and windows":
    let c = fresh()
    screen = @[(true, 0.5), (false, 0.0)]
    state = %*{"lit": ["DSI-1"],
      "windows": [{"id": 1, "app_id": "org.example.App", "placement": {"output": "DSI-1"}}]}
    c.step(10) # the state is taken now, counted from here
    c.step(10)
    c.step(10)
    screen = @[(false, 0.0), (false, 0.0)]
    c.step(10) # still counted lit: seen off at its end
    c.step(10)
    check abs(c.acc.litS[0] - 30) < 1e-9
    check abs(c.acc.brightS[0] - 15) < 1e-9
    check abs(c.acc.offAwakeS - 20) < 1e-9
    check abs(c.acc.fg["app:org.example.App"] - 30) < 1e-9
    check c.grouper.pending.periods == @[(1010.0, 1040.0, "screen")]
