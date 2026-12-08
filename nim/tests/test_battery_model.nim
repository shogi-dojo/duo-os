## Parity replay of the battery collector's model, calibration, grouping and
## store against the Python collector's output (fixtures/battery_model.json,
## generated from battery/duo2battery and the cases of
## battery/tests/test_battery.py). Run from nim/:
##   nim c -r tests/test_battery_model.nim
import std/[json, math, options, os, strutils, tables]
import ../duobattery/[collect, model, profile, pycompat, readonly_store, store]

let fixture = parseJson(readFile(currentSourcePath.parentDir / "fixtures" / "battery_model.json"))
var checks, floatsCompared, exact, failures = 0

proc check(what: string, ok: bool, detail = "") =
  inc checks
  if not ok:
    inc failures
    echo "FAIL ", what, (if detail.len > 0: ": " & detail else: "")

proc near(what: string, got, want: float) =
  ## Python and Nim run the same operations in the same order: the results
  ## should be identical; allow a few ulps for libm differences.
  inc floatsCompared
  if got == want or (got.classify == fcNan and want.classify == fcNan):
    inc exact
    check(what, true)
  else:
    let tolerance = 1e-12 * max(1.0, max(abs(got), abs(want)))
    check(what, abs(got - want) <= tolerance, $got & " != " & $want)

proc near(what: string, got: Option[float], want: JsonNode) =
  if want.kind == JNull:
    check(what, got.isNone, "expected None")
  else:
    check(what, got.isSome, "expected " & $want)
    if got.isSome: near(what, got.get, want.getFloat)

proc same(what: string, got, want: JsonNode) =
  ## JSON equality with floats compared by `near` and key order kept.
  if want.kind in {JInt, JFloat} and got.kind in {JInt, JFloat}:
    near(what, got.getFloat, want.getFloat)
  elif want.kind == JObject and got.kind == JObject:
    var gotKeys, wantKeys: seq[string]
    for k in got.keys: gotKeys.add k
    for k in want.keys: wantKeys.add k
    check(what & " keys", gotKeys == wantKeys, $gotKeys & " != " & $wantKeys)
    for k in wantKeys:
      if got.hasKey(k): same(what & "." & k, got[k], want[k])
  elif want.kind == JArray and got.kind == JArray:
    check(what & " length", got.len == want.len, $got.len & " != " & $want.len)
    for i in 0 ..< min(got.len, want.len): same(what & "[" & $i & "]", got[i], want[i])
  else:
    check(what, got == want, $got & " != " & $want)

proc floats(node: JsonNode): seq[float] =
  for item in node: result.add item.getFloat

proc opt(node: JsonNode, key: string): Option[float] =
  let v = node{key}
  if v.isNil or v.kind == JNull: none(float) else: some(v.getFloat)

proc num(node: JsonNode, key: string): float =
  let v = node{key}
  if v.isNil or v.kind == JNull: 0.0 else: v.getFloat

proc tableProfile(): Profile =
  var clusters: seq[seq[int]]
  for c in fixture["clusters"]:
    var cpus: seq[int]
    for cpu in c: cpus.add cpu.getInt
    clusters.add cpus
  newProfile(parsePowerProfile(fixture["table"].getStr), @[], clusters)

proc tisOf(node: JsonNode): seq[OrderedTable[int, float]] =
  if node.isNil or node.kind != JArray: return
  for t in node:
    var states: OrderedTable[int, float]
    for khz, s in t: states[parseInt(khz)] = s.getFloat
    result.add states

proc intervalOf(j: JsonNode): Interval =
  result = Interval(dt: j.num("dt"), awakeS: j.num("awake_s"),
    suspendedS: j.num("suspended_s"), offAwakeS: j.num("off_awake_s"),
    litS: j{"lit_s"}.floats, brightS: j{"bright_s"}.floats, tis: tisOf(j{"tis"}),
    irqS: j{"irq_s"}.floats)
  for key, p in j{"procs"}:
    result.procs[key] = ProcUse(cpuS: p{"cpu_s"}.floats, fgS: p.num("fg_s"), bgS: p.num("bg_s"),
      gpuNs: p.num("gpu_ns"), gpuCycles: p.num("gpu_cycles"))
  for name, awake in j{"dsp_awake_s"}:
    result.dspAwakeS[name] = awake.getFloat
  let w = j{"wifi"}
  if w.kind == JObject:
    result.wifi = some(WifiUse(upS: w.num("up_s"), rxBytes: w.num("rx_bytes"),
      txBytes: w.num("tx_bytes"), rxPkts: w.num("rx_pkts"), txPkts: w.num("tx_pkts")))
  let m = j{"modem"}
  if m.kind == JObject:
    result.modem = some(ModemUse(upS: m.num("up_s"), awakeS: m.num("awake_s"),
      rxBytes: m.num("rx_bytes"), txBytes: m.num("tx_bytes")))
  let b = j{"bluetooth"}
  if b.kind == JObject:
    result.bluetooth = some(BluetoothUse(onS: b.num("on_s"), bytes: b.num("bytes"),
      pkts: b.num("pkts")))

proc sampleOf(j: JsonNode): BatterySample =
  BatterySample(level: j.opt("level"), currentUa: j.opt("current_ua"),
    voltageUv: j.opt("voltage_uv"), chargeUah: j.opt("charge_uah"), usbUa: j.opt("usb_ua"),
    usbUv: j.opt("usb_uv"), usbOnline: j{"usb_online"}.getBool,
    status: if j{"status"}.kind == JString: some(j["status"].getStr) else: none(string))

proc toJson(entries: Entries): JsonNode =
  result = newJObject()
  for key, e in entries:
    var parts = newJObject()
    for g, v in e.parts: parts[$g] = %v
    var extra = newJObject()
    for k, v in e.extra: extra[k] = %v
    result[key] = %*{"parts": parts, "extra": extra}

proc toJson(scales: Scales): JsonNode =
  result = newJObject()
  for g in Group: result[$g] = %scales[g]

proc kindOf(name: string): IntervalKind = parseEnum[IntervalKind](name)

block profiles:
  let want = fixture["profile"]
  let p = tableProfile()
  let (on, full) = p.screen()
  near("screen.on", on, want["screen"][0].getFloat)
  near("screen.full", full, want["screen"][1].getFloat)
  near("radio_on", p.radioOn(), want["radio_on"].getFloat)
  near("capacity", p.capacityMah(), want["capacity"].getFloat)
  for row in want["cpu_ma"]:
    near("cpu_ma " & $row, p.cpuMa(row[0].getInt, row[1].getFloat), row[2].getFloat)
  let (bon, bact) = p.bluetooth()
  near("bluetooth on", bon, want["bluetooth"][0].getFloat)
  near("bluetooth active", bact, want["bluetooth"][1].getFloat)
  for row in want["dsp"]: near("dsp " & $row, p.dspMa(row[0].getStr), row[1].getFloat)
  for row in want["gpu"]: near("gpu " & $row, p.gpuMa(row[0].getFloat), row[1].getFloat)
  same("profile summary", p.summary(), want["summary"])

  let em = fixture["energy_model"]
  var domains: seq[Domain]
  for d in em["em"]:
    var cpus: seq[int]
    for c in d[0]: cpus.add c.getInt
    var states: seq[tuple[khz, microwatts: int]]
    for s in d[1]: states.add (s[0].getInt, s[1].getInt)
    domains.add (cpus, states)
  let pe = newProfile(PowerTable(), domains, DefaultClusters)
  for row in em["cpu_ma"]:
    near("em cpu_ma " & $row, pe.cpuMa(row[0].getInt, row[1].getFloat), row[2].getFloat)
  near("em screen.on", pe.value("screen.on"), em["screen_on"].getFloat)
  same("em summary", pe.summary(), em["summary"])

  for row in fixture["interpolate"]:
    var points: seq[Point]
    for pt in row[0]: points.add (pt[0].getFloat, pt[1].getFloat)
    let (ok, value) = interpolate(points, row[1].getFloat)
    if row[2].kind == JNull: check("interpolate " & $row, not ok)
    else: near("interpolate " & $row, value, row[2].getFloat)

block energyModelFiles:
  # debugfs layout: <domain>/cpus and <domain>/ps:<khz>/{frequency,power}
  let base = getTempDir() / "duo-battery-em-" & $getCurrentProcessId()
  defer: removeDir(base)
  for (domain, cpus, states) in [("pd4", "4-6", @[(2400000, 900000), (700000, 90000)]),
      ("pd0", "0-3", @[(300000, 38500), (1800000, 154000)]), ("pd9", "", @[(1, 1)])]:
    createDir(base / domain)
    writeFile(base / domain / "cpus", cpus & "\n")
    for (khz, uw) in states:
      createDir(base / domain / ("ps:" & $khz))
      writeFile(base / domain / ("ps:" & $khz) / "frequency", $khz & "\n")
      writeFile(base / domain / ("ps:" & $khz) / "power", $uw & "\n")
  let em = readEnergyModel(base)
  check("energy model domains", em.len == 2, $em)
  check("energy model order", em[0].cpus == @[0, 1, 2, 3] and em[1].cpus == @[4, 5, 6])
  check("energy model states sorted", em[1].states[0].khz == 700000)
  check("energy model missing", readEnergyModel(base / "nothing").len == 0)
  check("cpu list", parseCpuList("0-2,5, 7\n") == @[0, 1, 2, 5, 7])
  var rejected = false
  try:
    discard parsePowerProfile("<device><item>")
  except ValueError:
    rejected = true
  check("bad xml", rejected)
  let t = parsePowerProfile("""<device><item name="a">1.5</item><item name="b"/>
    <array name="c">7</array><array name="d"><value>x</value><value> 2 </value></array></device>""")
  check("xml item", t["a"].number == 1.5 and "b" notin t)
  check("xml array text", t["c"].values == @[7.0] and t["d"].values == @[2.0])

block clusters:
  for c in fixture["cluster_rates"]:
    let p = tableProfile()
    let rates = clusterRates(p, tisOf(c["tis"]))
    same("cluster_rates", %rates, c["rates"])
  for i, c in fixture["split"].elems:
    var rows: seq[tuple[total: float, prior: seq[float]]]
    for r in c["rows"]: rows.add (r[0].getFloat, r[1].floats)
    same("split " & $i, %splitClusters(rows, c["busy"].floats), c["out"])

block intervalModels:
  for i, c in fixture["interval_model"].elems:
    let p = if c{"assumed"}.getBool: newProfile(PowerTable(), @[], DefaultClusters)
            else: tableProfile()
    let entries = intervalModel(intervalOf(c["iv"]), p)
    same("interval_model " & $i, entries.toJson, c["entries"])
    same("interval_model summary " & $i, p.summary(), c["summary"])

block calibrating:
  for i, c in fixture["allocate"].elems:
    let p = tableProfile()
    var intervals: seq[Entries]
    for iv in c["intervals"]: intervals.add intervalModel(intervalOf(iv), p)
    var cal = Calibration()
    let measured = c.opt("measured")
    let (alloc, summary) = allocate(intervals, measured, cal, learn = c["learn"].getBool)
    var got = newJArray()
    for a in alloc:
      var o = newJObject()
      for k, v in a: o[k] = %v
      got.add o
    same("allocate " & $i, got, c["alloc"])
    near("allocate measured " & $i, summary.measured, c["summary"]["measured"])
    near("allocate prior " & $i, summary.prior, c["summary"]["prior"].getFloat)
    near("allocate model " & $i, summary.model, c["summary"]["model"].getFloat)
    near("allocate scale " & $i, summary.scale, c["summary"]["scale"].getFloat)
    same("allocate state " & $i, cal.toJson, c["state"])
    same("allocate scales " & $i, cal.scales.toJson, c["scales"])
  check("no data: scales of 1", Calibration().scales == [1.0, 1, 1, 1, 1, 1, 1])

  var cal = Calibration()
  for u in fixture["learning"]["updates"]:
    var x: array[Group, float]
    for g in Group: x[g] = u[0][g.ord].getFloat
    cal.update(x, u[1].getFloat)
  same("learning state", cal.toJson, fixture["learning"]["state"])
  same("learning scales", cal.scales.toJson, fixture["learning"]["scales"])
  let again = calibrationFrom(parseJson(pyJson(cal.toJson)))
  check("calibration survives the store", again.scales == cal.scales)
  check("calibration text is Python's", pyJson(cal.toJson) == pyJson(fixture["learning"]["state"]))
  check("empty calibration state", calibrationFrom(%*{"groups": 2}).groups == 2 and
    calibrationFrom(nil).scales == Calibration().scales)

  var bounded = Calibration()
  for _ in 0 ..< 100:
    var x: array[Group, float]
    x[gpu] = 1.0
    bounded.update(x, 100.0)
  same("bounded scales", bounded.scales.toJson, fixture["bounded"]["scales"])

  for i, c in fixture["solve"].elems:
    var a: seq[seq[float]]
    for row in c["a"]: a.add row.floats
    let x = solve(a, c["b"].floats)
    if c["x"].kind == JNull: check("solve " & $i, x.isNone)
    else:
      check("solve " & $i, x.isSome)
      if x.isSome: same("solve " & $i, %x.get, c["x"])

block measuring:
  for i, c in fixture["kinds"].elems:
    check("kind " & $i, $intervalKind(sampleOf(c["a"]), sampleOf(c["b"])) == c["kind"].getStr)
  for i, c in fixture["drain"].elems:
    let (m, carry) = measuredDrain(kindOf(c["kind"].getStr), sampleOf(c["a"]), sampleOf(c["b"]),
      c["dt"].getFloat, c["frozen"].getFloat)
    near("drain " & $i, m, c["out"][0])
    near("drain carry " & $i, carry, c["out"][1].getFloat)

block timers:
  var t = initTimers(100.0, 5000.0)
  check("nothing due", t.due(105.0, 5005.0) == (stepNone, false))
  check("poll due", t.due(110.0, 5010.0) == (stepPoll, false))
  check("sample due", t.due(160.0, 5060.0) == (stepSample, false))
  near("timeout", t.timeout(103.0, 5003.0), 7.0)
  # a night asleep: the monotonic clock stood still, the store is due at once
  check("store due after sleep", t.due(103.0, 5000.0 + 8 * 3600.0) == (stepNone, true))
  near("timeout after sleep", t.timeout(103.0, 5000.0 + 8 * 3600.0), 0.0)
  t.polled(110.0)
  near("polled", t.poll, 120.0)
  t.sampled(160.0)
  near("sampled", t.sample, 220.0)
  t.stored(6000.0)
  near("stored", t.flush, 6600.0)

var pending: Pending
var grouper: Grouper
block grouping:
  let g = fixture["grouping"]
  let p = tableProfile()
  var frozen = 0.0
  for i, s in g["steps"].elems:
    let entries = intervalModel(intervalOf(s["iv"]), p)
    let (a, b) = (sampleOf(s["a"]), sampleOf(s["b"]))
    let kind = intervalKind(a, b)
    check("step kind " & $i, $kind == s["kind"].getStr)
    let (measured, carry) = measuredDrain(kind, a, b, s["dt"].getFloat, frozen)
    frozen = carry
    near("step measured " & $i, measured, s["measured"])
    near("step frozen " & $i, frozen, s["frozen"].getFloat)
    grouper.add(kind, measured, entries, s["t0"].getFloat, s["t1"].getFloat)
  grouper.closeGroup()
  pending = grouper.takePending()
  var usage = newJArray()
  for k, u in pending.usage:
    var extra = newJObject()
    for name, v in u.extra: extra[name] = %v
    usage.add %*[k.bucket, k.kind, k.key, u.mah, u.cpuMah, u.gpuMah, extra]
  same("grouped usage", usage, g["usage"])
  var groups = newJArray()
  for r in pending.groups:
    groups.add %*[r.t0, r.t1, r.kind, (if r.measured.isSome: %r.measured.get else: newJNull()),
      r.prior, r.model, r.scale]
  same("groups", groups, g["groups"])
  same("grouped calibration", grouper.calibration.toJson, g["state"])
  same("grouped scales", grouper.calibration.scales.toJson, g["scales"])
  same("grouped profile summary", p.summary(), g["summary"])

block storing:
  let want = fixture["store"]
  let dir = getTempDir() / "duo-battery-store-" & $getCurrentProcessId()
  defer: removeDir(dir)
  let path = dir / "sub" / "usage.db"
  ensureDir(path)
  let db = store.connect(path)
  var samples: seq[SampleRow]
  for s in want["samples"]:
    samples.add SampleRow(t: s[0].getFloat, level: some(s[1].getBiggestInt.int64),
      status: some(s[2].getStr), charger: s[3].getBiggestInt.int64,
      currentMa: some(s[4].getFloat), voltageV: some(s[5].getFloat),
      chargeMah: some(s[6].getFloat), usbMw: s[7].getFloat, lit: s[8].getBiggestInt.int64)
  var periods: seq[PeriodRow]
  for r in want["periods"]: periods.add (r[0].getFloat, r[1].getFloat, r[2].getStr)
  db.write(samples, periods, pending.usage, pending.groups)
  db.setMeta("calibration", grouper.calibration.toJson)
  db.write(usage = pending.usage)
  check("pruned rows", db.prune(want["now"].getFloat) == want["pruned"].getInt,
    $want["pruned"])
  db.close()
  let ro = openReadOnly(path)
  for table, rows in want["dump"]:
    var n = 0
    let columns = rows[0].len div 2
    var select: seq[string]
    let cols = case table
      of "meta": @["k", "v"]
      of "samples": @["t", "level", "status", "charger", "current_ma", "voltage_v",
        "charge_mah", "usb_mw", "lit"]
      of "periods": @["t0", "t1", "what"]
      of "usage": @["bucket", "kind", "key", "mah", "cpu_mah", "gpu_mah", "extra"]
      else: @["t0", "t1", "kind", "measured", "prior", "model", "scale"]
    check(table & " columns", cols.len == columns)
    for c in cols: select.add "typeof(" & c & "), " & c
    for row in ro.rows("SELECT " & select.join(", ") & " FROM " & table & " ORDER BY rowid"):
      if n >= rows.len:
        inc n
        continue
      let w = rows[n]
      for c in 0 ..< columns:
        let what = table & "[" & $n & "]." & cols[c]
        let kind = row.text((2 * c).cint)
        check(what & " type", kind == w[2 * c].getStr, kind & " != " & w[2 * c].getStr)
        case kind
        of "real": near(what, row.number((2 * c + 1).cint), w[2 * c + 1].getFloat)
        of "integer": check(what, row.integer((2 * c + 1).cint) == w[2 * c + 1].getBiggestInt)
        of "text": check(what, row.text((2 * c + 1).cint) == w[2 * c + 1].getStr,
          row.text((2 * c + 1).cint) & " != " & w[2 * c + 1].getStr)
        else: discard
      inc n
    check(table & " rows", n == rows.len, $n & " != " & $rows.len)
  ro.close()

block storeSemantics:
  # battery/tests/test_battery.py's Store cases
  let dir = getTempDir() / "duo-battery-semantics-" & $getCurrentProcessId()
  defer: removeDir(dir)
  createDir(dir)
  let path = dir / "usage.db"
  let db = store.connect(path)
  let now = 1_800_000_000.0
  let old = now - 8 * 86400
  var usage: OrderedTable[UsageKey, UsageRow]
  usage[(bucketOf(now), "battery", "app:a")] = UsageRow(mah: 1.0, cpuMah: 1.0,
    extra: {"cpu0_s": 3.0}.toOrderedTable)
  db.write(samples = [
      SampleRow(t: old, level: some(50'i64), status: some("Discharging"), currentMa: some(-300.0),
        voltageV: some(3.9), chargeMah: some(3000.0)),
      SampleRow(t: now, level: some(49'i64), status: some("Discharging"), currentMa: some(-300.0),
        voltageV: some(3.9), chargeMah: some(2990.0))],
    periods = [(old, old + 60, "screen")], usage = usage,
    groups = [GroupRow(t0: old, t1: old + 60, kind: "battery", measured: some(5.0), prior: 4,
      model: 4, scale: 1.25)])
  db.write(usage = usage)
  check("prune", db.prune(now) == 3)
  db.setMeta("calibration", %*{"groups": 3})
  check("meta text", db.getMeta("calibration") == %*{"groups": 3})
  check("missing meta", db.getMeta("nothing").isNil)
  db.clear()
  check("clear keeps the calibration", db.getMeta("calibration") == %*{"groups": 3})
  check("schema", db.getMeta("schema") == %1)
  db.close()
  let ro = openReadOnly(path)
  for row in ro.rows("SELECT count(*) FROM samples"): check("cleared", row.integer(0) == 0)
  ro.close()
  let again = store.connect(path) # an existing store opens unchanged
  again.close()
  check("bucket", bucketOf(1_800_000_299.9) == 1_800_000_000.0 and bucketOf(599.0) == 0.0)

block reprs:
  for (x, text) in [(3.0, "3.0"), (1e16, "1e+16"), (1e15, "1000000000000000.0"),
      (1e-5, "1e-05"), (1e-4, "0.0001"), (0.1, "0.1"), (2.5e-7, "2.5e-07"),
      (1.234e16, "1.234e+16"), (-0.0, "-0.0"), (5e-324, "5e-324"), (123456.789, "123456.789"),
      (9999999999999998.0, "9999999999999998.0"), (-1.5e300, "-1.5e+300")]:
    check("repr " & text, pyRepr(x) == text, pyRepr(x))
  check("python sum", pySum([1e16, 1.0, -1e16]) == 1.0)

echo "battery model parity: ", checks, " checks, ", exact, " of ", floatsCompared,
  " numbers bit-identical to Python, ", failures, " failed"
if failures > 0: quit 1
