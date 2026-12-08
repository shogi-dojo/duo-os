## The estimate: what each part of the phone and each app drew over an
## interval, and the calibration that makes the parts add up to what the
## battery measured (battery/duo2battery/model.py, whose docstring explains
## each part). Pure: no I/O. Sums follow CPython's compensated `sum()` and the
## same operation order, so the learned coefficients match the old collector.
import std/[json, math, options, tables]
import profile, pycompat

type
  Group* = enum
    idle, standby, screen, cpu, gpu, radio, dsp
  Scales* = array[Group, float]
  Entry* = object
    parts*: OrderedTable[Group, float]
    extra*: OrderedTable[string, float]
  Entries* = OrderedTable[string, Entry]
  ProcUse* = object
    cpuS*: seq[float]
    fgS*, bgS*: float
    gpuNs*, gpuCycles*: float
  WifiUse* = object
    upS*, rxBytes*, txBytes*, rxPkts*, txPkts*: float
  ModemUse* = object
    upS*, awakeS*, rxBytes*, txBytes*: float
  BluetoothUse* = object
    onS*, bytes*, pkts*: float
  Interval* = object
    dt*, awakeS*, suspendedS*, offAwakeS*: float
    litS*, brightS*: seq[float]
    tis*: seq[OrderedTable[int, float]] ## per cluster: khz -> seconds
    irqS*, busy*: seq[float]
    procs*: OrderedTable[string, ProcUse]
    dspAwakeS*: OrderedTable[string, float]
    wifi*: Option[WifiUse]
    modem*: Option[ModemUse]
    bluetooth*: Option[BluetoothUse]
  BatterySample* = object
    ## One battery reading; a missing value is none (Python's None).
    level*, currentUa*, voltageUv*, chargeUah*, usbUa*, usbUv*: Option[float]
    usbOnline*: bool
    status*: Option[string]
  IntervalKind* = enum
    kindBattery = "battery", kindCharger = "charger", kindCharging = "charging",
    kindMixed = "mixed"
  Calibration* = object
    xtx*: array[Group, array[Group, float]]
    xty*: array[Group, float]
    groups*: int
  AllocationSummary* = object
    measured*: Option[float]
    prior*, model*, scale*: float

const
  IdlePriorMa* = 100.0
  StandbyPriorMa* = 40.0
  WifiRateBps* = 100e6
  WifiPktS* = 0.0005
  ModemRateBps* = 20e6
  ModemTailS* = 10.0
  BtRateBps* = 1e6
  BtPktS* = 0.000625
  Ridge* = 100.0
  Forget* = 0.995
  ScaleMin* = 0.2
  ScaleMax* = 5.0
  ChargerEfficiency* = 0.88

proc orZero(value: Option[float]): float = value.get(0.0)

# -- CPU -----------------------------------------------------------------------

proc clusterRates*(p: Profile, tis: openArray[OrderedTable[int, float]],
    cpuActive = none(float)): seq[float] =
  ## mA per busy core-second of each cluster over an interval.
  let active = if cpuActive.isSome: cpuActive.get else: p.value("cpu.active")
  for c, states in tis:
    var seconds: seq[float]
    for s in states.values: seconds.add s
    let total = pySum(seconds)
    var r: float
    if total > 0:
      var weighted: seq[float]
      for khz, s in states: weighted.add s * p.cpuMa(c, khz.float)
      r = pySum(weighted) / total
    else:
      let points = p.cpuPoints[min(c, p.cpuPoints.len - 1)]
      r = points[points.len div 2].y
    result.add r + active

proc splitClusters*(rows: openArray[tuple[total: float, prior: seq[float]]],
    busy: openArray[float], iterations = 40, floor = 0.02): seq[seq[float]] =
  ## Spread each row's CPU seconds over the clusters: every row keeps its
  ## total; the column sums follow `busy` (iterative proportional fitting).
  let n = busy.len
  for row in rows:
    var p = newSeq[float](n)
    for c in 0 ..< n:
      p[c] = pyMax(0.0, if c < row.prior.len: row.prior[c] else: 0.0)
    let s = pySum(p)
    for c in 0 ..< n:
      p[c] = if s > 0: p[c] / s else: 1.0 / n.float
    for c in 0 ..< n:
      p[c] = (1 - floor) * p[c] + floor / n.float
    var cells = newSeq[float](n)
    for c in 0 ..< n: cells[c] = row.total * p[c]
    result.add cells
  var totals: seq[float]
  for row in rows: totals.add row.total
  let t = pySum(totals)
  let b = pySum(busy)
  if t <= 0 or b <= 0:
    return
  var target = newSeq[float](n)
  for c in 0 ..< n: target[c] = busy[c] * t / b
  for _ in 0 ..< iterations:
    for c in 0 ..< n:
      var column: seq[float]
      for r in result: column.add r[c]
      let col = pySum(column)
      if col > 0:
        let f = target[c] / col
        for r in result.mitems: r[c] *= f
    for i, r in result.mpairs:
      let s = pySum(r)
      if s > 0:
        let f = rows[i].total / s
        for c in 0 ..< n: r[c] *= f

# -- one interval --------------------------------------------------------------

proc addPart*(entries: var Entries, key: string, group: Group, mah: float,
    extra: openArray[(string, float)] = []) =
  if key notin entries:
    entries[key] = Entry()
  let e = addr entries[key]
  if mah != 0:
    e.parts[group] = e.parts.getOrDefault(group, 0.0) + mah
  for (k, v) in extra:
    e.extra[k] = e.extra.getOrDefault(k, 0.0) + v

proc intervalModel*(iv: Interval, p: Profile): Entries =
  ## The uncalibrated estimate of one interval: per key, mAh per group and
  ## the extra figures the report shows.
  let h = 1 / 3600.0
  var tis = iv.tis
  if tis.len == 0:
    tis = newSeq[OrderedTable[int, float]](p.clusters.len)
  let rates = clusterRates(p, tis)
  proc rateOf(c: int): float = rates[min(c, rates.len - 1)]

  # CPU and GPU, per app
  for key, use in iv.procs:
    var terms: seq[float]
    var extra: seq[(string, float)]
    for c, s in use.cpuS:
      terms.add s * rateOf(c)
      if s != 0: extra.add ("cpu" & $c & "_s", s)
    if use.fgS != 0: extra.add ("fg_s", use.fgS)
    if use.bgS != 0: extra.add ("bg_s", use.bgS)
    result.addPart(key, cpu, pySum(terms) * h, extra)
    if use.gpuNs != 0:
      let gs = use.gpuNs / 1e9
      let hz = if gs > 0 and use.gpuCycles != 0: use.gpuCycles / gs else: 0.6 * 840e6
      result.addPart(key, gpu, gs * p.gpuMa(hz) * h, [("gpu_s", gs)])
  var anyIrq = false
  for s in iv.irqS:
    if s != 0: anyIrq = true
  if anyIrq:
    var terms: seq[float]
    for c, s in iv.irqS: terms.add s * rateOf(c)
    result.addPart("system:kernel", cpu, pySum(terms) * h, [("irq_s", pySum(iv.irqS))])

  # the screen
  let (on, full) = p.screen()
  let scr = pySum(iv.litS) * on / 2 * h + pySum(iv.brightS) * full / 2 * h
  if scr != 0:
    var extra: seq[(string, float)]
    for i, s in iv.litS:
      if s != 0: extra.add ("panel" & $i & "_s", s)
    result.addPart("comp:screen", screen, scr, extra)

  # idle (awake, panels off) and standby (suspended)
  if iv.offAwakeS != 0:
    result.addPart("comp:idle", idle, iv.offAwakeS * IdlePriorMa * h,
      [("time_s", iv.offAwakeS)])
  if iv.suspendedS != 0:
    result.addPart("comp:standby", standby, iv.suspendedS * StandbyPriorMa * h,
      [("time_s", iv.suspendedS)])

  # Wi-Fi
  if iv.wifi.isSome and iv.wifi.get.upS != 0:
    let w = iv.wifi.get
    let rxS = w.rxBytes * 8 / WifiRateBps + w.rxPkts * WifiPktS
    let txS = w.txBytes * 8 / WifiRateBps + w.txPkts * WifiPktS
    let mah = (w.upS * p.value("wifi.controller.idle") + rxS * p.value("wifi.controller.rx") +
      txS * p.value("wifi.controller.tx")) * h
    result.addPart("comp:wifi", radio, mah,
      [("up_s", w.upS), ("rx_bytes", w.rxBytes), ("tx_bytes", w.txBytes)])

  # the modem
  if iv.modem.isSome and (iv.modem.get.upS != 0 or iv.modem.get.awakeS != 0):
    let m = iv.modem.get
    let nbytes = m.rxBytes + m.txBytes
    let active = pyMin(if iv.awakeS != 0: iv.awakeS else: ModemTailS,
      nbytes * 8 / ModemRateBps + (if nbytes != 0: ModemTailS else: 0.0))
    let upMa = m.upS * p.radioOn()
    let awakeMa = m.awakeS * p.value("modem.controller.idle")
    let activeMa = active * p.value(
      if p.has("radio.active"): "radio.active" else: "modem.controller.rx")
    result.addPart("comp:modem", radio, (upMa + awakeMa + activeMa) * h,
      [("up_s", m.upS), ("awake_s", m.awakeS), ("rx_bytes", m.rxBytes), ("tx_bytes", m.txBytes)])

  # Bluetooth
  if iv.bluetooth.isSome and iv.bluetooth.get.onS != 0:
    let b = iv.bluetooth.get
    let (bon, bact) = p.bluetooth()
    let active = b.bytes * 8 / BtRateBps + b.pkts * BtPktS
    result.addPart("comp:bluetooth", radio, (b.onS * bon + active * bact) * h,
      [("on_s", b.onS), ("bytes", b.bytes)])

  # the DSPs
  for name, awake in iv.dspAwakeS:
    if awake != 0:
      result.addPart("comp:dsp", dsp, awake * p.dspMa(name) * h, [(name & "_s", awake)])

proc features*(entries: Entries): array[Group, float] =
  ## The calibration's feature vector: estimated mAh per group.
  for e in entries.values:
    for g, v in e.parts:
      result[g] += v

# -- calibration ---------------------------------------------------------------

proc solve*(a: seq[seq[float]], b: seq[float]): Option[seq[float]] =
  ## Gaussian elimination with partial pivoting (small dense systems).
  let n = b.len
  var m = newSeq[seq[float]](n)
  for i in 0 ..< n: m[i] = a[i] & b[i]
  for col in 0 ..< n:
    var piv = col
    for r in col + 1 ..< n:
      if abs(m[r][col]) > abs(m[piv][col]): piv = r
    if abs(m[piv][col]) < 1e-12:
      return none(seq[float])
    swap(m[col], m[piv])
    for r in 0 ..< n:
      if r != col and m[r][col] != 0:
        let f = m[r][col] / m[col][col]
        for c in col .. n:
          m[r][c] -= f * m[col][c]
  var x = newSeq[float](n)
  for i in 0 ..< n: x[i] = m[i][n] / m[i][i]
  some(x)

proc update*(cal: var Calibration, x: array[Group, float], y: float) =
  for i in Group:
    cal.xty[i] = cal.xty[i] * Forget + x[i] * y
    for j in Group:
      cal.xtx[i][j] = cal.xtx[i][j] * Forget + x[i] * x[j]
  inc cal.groups

proc scales*(cal: Calibration): Scales =
  ## One scale per group: ridge regression towards 1, bounded.
  var a = newSeq[seq[float]]()
  var b = newSeq[float]()
  for i in Group:
    var row: seq[float]
    for j in Group:
      row.add cal.xtx[i][j] + (if i == j: Ridge else: 0.0)
    a.add row
    b.add cal.xty[i] + Ridge * 1.0
  let beta = solve(a, b)
  for g in Group:
    if beta.isNone:
      result[g] = 1.0
    else:
      let v = beta.get[g.ord]
      result[g] = if v.classify in {fcNan, fcInf, fcNegInf}: 1.0
                  else: pyMin(ScaleMax, pyMax(ScaleMin, v))

proc toJson*(cal: Calibration): JsonNode =
  ## The `calibration` meta value, as the Python collector stored it.
  var xtx = newJArray()
  for i in Group:
    var row = newJArray()
    for j in Group: row.add %cal.xtx[i][j]
    xtx.add row
  var xty = newJArray()
  for i in Group: xty.add %cal.xty[i]
  %*{"xtx": xtx, "xty": xty, "groups": cal.groups}

proc calibrationFrom*(state: JsonNode): Calibration =
  ## Python's `Calibration(state)`: missing or empty parts start at zero.
  if state.isNil or state.kind != JObject:
    return
  let xtx = state{"xtx"}
  if not xtx.isNil and xtx.kind == JArray and xtx.len > 0:
    for i in Group:
      for j in Group:
        result.xtx[i][j] = xtx[i.ord][j.ord].getFloat
  let xty = state{"xty"}
  if not xty.isNil and xty.kind == JArray and xty.len > 0:
    for i in Group: result.xty[i] = xty[i.ord].getFloat
  result.groups = state{"groups"}.getInt(0)

proc adjustedSum(beta: Scales, e: Entry): float =
  var terms: seq[float]
  for g, v in e.parts: terms.add beta[g] * v
  pySum(terms)

proc allocate*(intervals: openArray[Entries], measured: Option[float],
    cal: var Calibration, learn = true):
    (seq[OrderedTable[string, float]], AllocationSummary) =
  ## Calibrate one group of intervals; with a measurement the allocations
  ## add up to it exactly.
  let beta = cal.scales()
  var adjusted: seq[OrderedTable[string, float]]
  for entries in intervals:
    var a: OrderedTable[string, float]
    for k, e in entries: a[k] = adjustedSum(beta, e)
    adjusted.add a
  var priors, models: seq[float]
  for entries in intervals: priors.add pySum(features(entries))
  for a in adjusted:
    var values: seq[float]
    for v in a.values: values.add v
    models.add pySum(values)
  let priorTotal = pySum(priors)
  let modelTotal = pySum(models)
  var scale = 1.0
  if measured.isSome:
    let m = pyMax(0.0, measured.get)
    scale = if modelTotal > 0: m / modelTotal else: 0.0
    if learn and modelTotal > 0 and m > 0:
      var x: array[Group, float]
      for entries in intervals:
        let f = features(entries)
        for g in Group: x[g] += f[g]
      cal.update(x, m)
  var shares: seq[OrderedTable[string, float]]
  for a in adjusted:
    var s: OrderedTable[string, float]
    for k, v in a: s[k] = v * scale
    shares.add s
  (shares, AllocationSummary(measured: measured, prior: priorTotal, model: modelTotal,
    scale: scale))

proc measuredDrain*(kind: IntervalKind, a, b: BatterySample, dtS: float,
    frozenEst = 0.0): (Option[float], float) =
  ## The phone's own draw over an interval in mAh (none: not measurable) and
  ## the new frozen-counter carry.
  let h = dtS / 3600.0
  case kind
  of kindBattery:
    let current = -(a.currentUa.orZero + b.currentUa.orZero) / 2000.0
    let byCurrent = pyMax(0.0, current * h)
    if a.chargeUah.isNone or b.chargeUah.isNone:
      return (some(byCurrent), frozenEst)
    let dcc = (a.chargeUah.get - b.chargeUah.get) / 1000.0
    if dcc <= 0 and byCurrent >= 2.0:
      return (some(byCurrent), frozenEst + byCurrent)
    if dcc > 0 and frozenEst != 0:
      return (some(pyMax(0.0, dcc - frozenEst)), 0.0)
    (some(pyMax(0.0, dcc)), 0.0)
  of kindCharger:
    let v = (a.voltageUv.orZero + b.voltageUv.orZero) / 2e6
    if v <= 0:
      return (none(float), 0.0)
    let usbMw = (a.usbUv.orZero * a.usbUa.orZero + b.usbUv.orZero * b.usbUa.orZero) / 2e9
    let intoBattery = (a.currentUa.orZero + b.currentUa.orZero) / 2000.0
    (some(pyMax(0.0, (ChargerEfficiency * usbMw / v - intoBattery) * h)), 0.0)
  else:
    (none(float), 0.0)

proc intervalKind*(a, b: BatterySample): IntervalKind =
  ## battery | charger | charging | mixed, from the samples at both ends.
  proc one(s: BatterySample): IntervalKind =
    if not s.usbOnline: kindBattery
    elif s.currentUa.orZero <= 100000: kindCharger
    else: kindCharging
  if a.level.isNone or b.level.isNone:
    return kindMixed # the battery manager not answering (early boot)
  let (ka, kb) = (one(a), one(b))
  if ka == kb: ka else: kindMixed
