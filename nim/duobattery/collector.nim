## The collector's readings (battery/duo2battery/collector.py): the 10 s look
## at the screen, the minute's sample of the battery, CPUs, GPU, DSPs and
## radios, the calibration groups, the store and the report.
##
## No timer of ours wakes the phone: the run loop waits on CLOCK_MONOTONIC,
## which stands still in suspend. The time an interval spent suspended is
## CLOCK_BOOTTIME - CLOCK_MONOTONIC, and the sleep hook asks for a sample
## right before and right after every suspend.
import std/[json, options, os, posix, sequtils, sets, strutils, tables, times]
import classify, collect, model, profile, pycompat, readonly_store, report, sources, store

const
  RunDir* = "/run/duo2-battery"
  Brokers = ["seatd", "systemd-logind"]
  Airplane = "/var/lib/duo2/airplane"

type
  Clocks* = tuple[wall, boot, mono: float]
  Proc = object
    start: int64
    key, comm: string
    total, child: int64
    ppid: int64
    threads: Table[int, int64]
    readAt: Option[float]
  Snapshot = object
    wall, boot: float
    bat: Battery
    stat: OrderedTable[int, CpuTicks]
    tis: seq[OrderedTable[int, float]]
    qcom: OrderedTable[string, Option[QcomStat]]
    qnow: float
    rproc: Table[string, bool]
    wifi, mnet: Option[NetStat]
    bt: Option[BtStat]
    airplane: bool
  Acc* = object
    litS*, brightS*: array[2, float]
    offAwakeS*, awakeS*, suspendedS*: float
    fg*, shown*: OrderedTable[string, float]
  Collector* = ref object
    dbPath*, reportPath*: string
    policies: seq[tuple[dir: string, cpus: seq[int]]]
    ncl: int
    clusterOf: Table[int, int]
    profile*: Profile
    db: Writer
    grouper*: Grouper
    ticks: TickClock
    procs: OrderedTable[int, Proc]
    deadChild: Table[int64, int64]
    drm: OrderedTable[int64, tuple[pid, fd: int]]
    drmPrev: Table[int64, tuple[ns, cycles: int64]]
    drmRetry: Table[int64, float]
    drmKnown: HashSet[int64]
    prev: Option[Snapshot]
    frozen: float
    screen*: seq[tuple[lit: bool, brightness: float]]
    visible*, visibleAliases*: OrderedSet[string]
    aliasCache: Table[string, seq[string]]
    screenSince*: Option[float]
    pollBoot*, pollMono*: float
    acc*: Acc
    clusterBusy: seq[float]
    startedMono, selfCpu0: float
    # the readers the tests replace
    clocks*: proc (): Clocks
    readScreen*: proc (): seq[tuple[lit: bool, brightness: float]]
    wcState*: proc (): JsonNode

var CLOCK_MONOTONIC_ID {.importc: "CLOCK_MONOTONIC", header: "<time.h>".}: ClockId
when defined(linux):
  var CLOCK_BOOTTIME_ID {.importc: "CLOCK_BOOTTIME", header: "<time.h>".}: ClockId
else: # host tests only: the collector itself runs on Linux
  let CLOCK_BOOTTIME_ID = CLOCK_MONOTONIC_ID

proc clock(id: ClockId): float =
  var ts: Timespec
  discard clock_gettime(id, ts)
  ts.tv_sec.float + ts.tv_nsec.float / 1e9

proc monoBoot*(): (float, float) =
  (clock(CLOCK_MONOTONIC_ID), clock(CLOCK_BOOTTIME_ID))

proc systemClocks*(): Clocks =
  (epochTime(), clock(CLOCK_BOOTTIME_ID), clock(CLOCK_MONOTONIC_ID))

proc log*(parts: varargs[string, `$`]) =
  stderr.writeLine "duo2-battery-stats: " & parts.join(" ")
  stderr.flushFile()

proc tick(): float = clkTck.float

# -- the 10 s look -------------------------------------------------------------

proc resetAcc*(c: Collector) =
  c.acc = Acc()

proc aliases(c: Collector, appId: string): seq[string] =
  if appId notin c.aliasCache:
    if c.aliasCache.len > 256: c.aliasCache.clear()
    c.aliasCache[appId] = windowAliases(appId)
  c.aliasCache[appId]

proc poll*(c: Collector) =
  let (wall, boot, mono) = c.clocks()
  let (dboot, dmono) = (boot - c.pollBoot, mono - c.pollMono)
  var susp = dboot - dmono
  if susp < 0.5: susp = 0.0 # the two clocks read a moment apart
  let awake = pyMax(0.0, dboot - susp)
  (c.pollBoot, c.pollMono) = (boot, mono)
  var litAny = false
  for i, (lit, b) in c.screen:
    if i >= 2: break
    if lit:
      litAny = true
      c.acc.litS[i] += awake
      c.acc.brightS[i] += awake * b
  if not litAny: c.acc.offAwakeS += awake
  c.acc.awakeS += awake
  c.acc.suspendedS += susp
  for key in c.visible: c.acc.fg[key] = c.acc.fg.getOrDefault(key, 0.0) + awake
  for key in c.visibleAliases: c.acc.shown[key] = c.acc.shown.getOrDefault(key, 0.0) + awake
  if susp > 5:
    c.grouper.pending.periods.add (wall - susp, wall, "suspend")
  # the state from now on
  c.screen = c.readScreen()
  var litNow = false
  for (lit, _) in c.screen: litNow = litNow or lit
  c.visible.clear()
  c.visibleAliases.clear()
  if litNow:
    for appId in visibleApps(c.wcState()).keys:
      let key = windowKey(appId)
      if key.isSome: c.visible.incl key.get
      for alias in c.aliases(appId): c.visibleAliases.incl alias
    if c.screenSince.isNone: c.screenSince = some(wall)
  elif c.screenSince.isSome:
    c.grouper.pending.periods.add (c.screenSince.get, wall, "screen")
    c.screenSince = none(float)

# -- processes -----------------------------------------------------------------

proc threadPrior(c: Collector, pid: int, p: var Proc, st: PidStat): seq[float] =
  ## Seconds per cluster of the threads that ran (each at the cluster it last
  ## ran on): the prior for the cluster split.
  result = newSeq[float](c.ncl)
  if st.threads <= 1 or (st.flags and PfKthread) != 0:
    result[c.clusterOf.getOrDefault(st.processor.int, 0)] = 1.0
    return
  let base = "/proc" / $pid / "task"
  var threads: Table[int, int64]
  for kind, t in walkDir(base, relative = true):
    let ts = readPidStat(base / t / "stat")
    if ts.isNone: continue
    let tot = ts.get.utime + ts.get.stime
    let tid = try: parseInt(t) except ValueError: continue
    threads[tid] = tot
    var dt = 0'i64
    if tid in p.threads: dt = tot - p.threads[tid]
    elif p.readAt.isSome and ts.get.start.float >= p.readAt.get: dt = tot
    if dt > 0:
      result[c.clusterOf.getOrDefault(ts.get.processor.int, 0)] += dt.float
  p.threads = threads
  p.readAt = some(clock(CLOCK_BOOTTIME_ID) * tick())
  var any = false
  for v in result: any = any or v != 0
  if not any:
    result[c.clusterOf.getOrDefault(st.processor.int, 0)] = 1.0

proc findDrmHolders(c: Collector, wanted: HashSet[int64], openers: seq[int]):
    Table[int64, tuple[pid, fd: int]] =
  var found: OrderedTable[int64, seq[tuple[pid, fd: int]]]
  var candidates: seq[int]
  for pid in openers:
    if pid notin candidates: candidates.add pid
  proc good(pid: int): bool = pid in c.procs and c.procs[pid].comm notin Brokers
  for round in 0 ..< 2:
    for pid in candidates:
      for (fd, cid) in drmFds(pid):
        if cid in wanted:
          found.mgetOrPut(cid, @[]).add (pid, fd)
    var all = true
    for cid in wanted:
      var ok = false
      if cid in found:
        for h in found[cid]: ok = ok or good(h.pid)
      all = all and ok
    if all: break
    # passed on (seatd opens the card for duo-wc): every user process
    var next: seq[int]
    for pid, pr in c.procs:
      if pid notin candidates and pr.key != "system:kernel": next.add pid
    candidates = next
  for cid, holders in found:
    var best = none(tuple[pid, fd: int])
    for h in holders:
      if good(h.pid) and (best.isNone or h < best.get): best = some(h)
    if best.isNone:
      for h in holders:
        if best.isNone or h < best.get: best = some(h)
    result[cid] = best.get

proc scanGpu(c: Collector, output: var OrderedTable[string, ProcUse], first: bool) =
  let clients = readDrmClients()
  for cid in toSeq(c.drm.keys):
    if cid.int notin clients:
      c.drm.del cid
      c.drmPrev.del cid
  let mono = clock(CLOCK_MONOTONIC_ID)
  for cid in toSeq(c.drmRetry.keys):
    if cid.int notin clients: c.drmRetry.del cid
  var wanted: HashSet[int64]
  var openers: seq[int]
  for cid, pid in clients:
    if cid.int64 notin c.drm and c.drmRetry.getOrDefault(cid.int64, 0.0) <= mono:
      wanted.incl cid.int64
      openers.add pid
  if wanted.len > 0:
    for cid, holder in c.findDrmHolders(wanted, openers): c.drm[cid] = holder
    for cid in wanted:
      if cid notin c.drm: c.drmRetry[cid] = mono + 600 # a holder we cannot see
  for cid in toSeq(c.drm.keys):
    let (pid, fd) = c.drm[cid]
    let info = parseDrmFdinfo(read("/proc" / $pid / "fdinfo" / $fd, 4096).get(""))
    if info.isNone or info.get.cid != cid:
      c.drm.del cid # closed or reused: found again next time
      continue
    let (_, ns, cycles) = info.get
    if cid notin c.drmPrev:
      # a client that appeared since the last scan: all its time is this
      # interval's; one we only found now: from here on
      c.drmPrev[cid] = if not first and cid notin c.drmKnown: (0'i64, 0'i64) else: (ns, cycles)
    let (ns0, cy0) = c.drmPrev[cid]
    c.drmPrev[cid] = (ns, cycles)
    if first or pid notin c.procs or ns <= ns0: continue
    let key = c.procs[pid].key
    if key notin output: output[key] = ProcUse(cpuS: newSeq[float](c.ncl))
    output[key].gpuNs += (ns - ns0).float
    output[key].gpuCycles += max(0'i64, cycles - cy0).float
  c.drmKnown.clear()
  for cid in clients.keys: c.drmKnown.incl cid.int64

proc scanProcs(c: Collector, prevBoot: Option[float]): OrderedTable[string, ProcUse] =
  ## CPU seconds per cluster (and GPU time) per key since the last scan; the
  ## first scan only sets the baselines.
  let first = prevBoot.isNone
  let bornAfter = prevBoot.get(0.0) * tick()
  var rows: seq[tuple[total: float, prior: seq[float]]]
  var rowKeys: seq[string]
  var seen: HashSet[int]
  for kind, name in walkDir("/proc", relative = true):
    if name.len == 0 or not name.allCharsInSet(Digits): continue
    let pid = parseInt(name)
    let stOpt = readPidStat("/proc" / name / "stat")
    if stOpt.isNone: continue
    let st = stOpt.get
    seen.incl pid
    let total = st.utime + st.stime
    let child = st.cutime + st.cstime
    if pid notin c.procs or c.procs[pid].start != st.start:
      let info = readInfo(pid, st)
      let parentKey = if st.ppid.int in c.procs: c.procs[st.ppid.int].key else: ""
      let key = if info.isSome: classify(info.get, parentKey) else: "system:services"
      let new = not first and st.start.float >= bornAfter
      c.procs[pid] = Proc(start: st.start, key: key, total: if new: 0 else: total,
        child: if new: 0 else: child, ppid: st.ppid, comm: st.comm)
    var p = c.procs[pid]
    let d = total - p.total
    var dead = 0'i64
    if c.deadChild.pop(pid.int64, dead): discard
    let dchild = max(0'i64, child - p.child - dead)
    (p.total, p.child, p.ppid) = (total, child, st.ppid)
    if not first:
      if d > 0:
        rows.add (d.float / tick(), c.threadPrior(pid, p, st))
        rowKeys.add p.key
      if dchild > 0:
        var even = newSeq[float](c.ncl)
        for v in even.mitems: v = 1.0
        rows.add (dchild.float / tick(), even)
        rowKeys.add p.key
    c.procs[pid] = p
  for pid in toSeq(c.procs.keys):
    if pid notin seen:
      let p = c.procs[pid]
      c.procs.del pid
      c.deadChild[p.ppid] = c.deadChild.getOrDefault(p.ppid, 0) + p.total + p.child
  for pid in toSeq(c.deadChild.keys):
    if pid.int notin c.procs: c.deadChild.del pid
  if not first:
    let split = splitClusters(rows, c.clusterBusy)
    for i, key in rowKeys:
      if key notin result: result[key] = ProcUse(cpuS: newSeq[float](c.ncl))
      for cl, s in split[i]: result[key].cpuS[cl] += s
  c.scanGpu(result, first)

# -- one sample ----------------------------------------------------------------

proc snapshot(c: Collector): Snapshot =
  let (wall, boot, _) = c.clocks()
  let qcom = readQcomStats()
  c.ticks.observe(boot, qcom)
  result = Snapshot(wall: wall, boot: boot, bat: readBattery(),
    stat: parseProcStat(read("/proc/stat").get("")), qcom: qcom, qnow: c.ticks.now(boot),
    rproc: remoteprocStates(), wifi: readNet(WifiIf), mnet: readNet(ModemIf),
    bt: readBluetooth(), airplane: read(Airplane, 16).get("").strip() == "on")
  for (dir, _) in c.policies:
    result.tis.add parseTimeInState(read(dir / "stats" / "time_in_state").get(""))

proc toSample(b: Battery): BatterySample =
  proc f(x: Option[int64]): Option[float] = (if x.isSome: some(x.get.float) else: none(float))
  BatterySample(level: f(b.level), currentUa: f(b.currentUa), voltageUv: f(b.voltageUv),
    chargeUah: f(b.chargeUah), usbUa: f(b.usbUa), usbUv: f(b.usbUv), usbOnline: b.usbOnline,
    status: some(b.status))

proc interval(c: Collector, a, b: Snapshot, procs: var OrderedTable[string, ProcUse]): Interval =
  let dt = pyMax(0.0, b.boot - a.boot)
  var busy, irq = newSeq[float](c.ncl)
  for cpu, (task, irqt) in b.stat:
    if cpu in a.stat:
      let cl = c.clusterOf.getOrDefault(cpu, 0)
      busy[cl] += max(0'i64, task - a.stat[cpu].task).float / tick()
      irq[cl] += max(0'i64, irqt - a.stat[cpu].irq).float / tick()
  var tis: seq[OrderedTable[int, float]]
  for i in 0 ..< min(a.tis.len, b.tis.len):
    var d: OrderedTable[int, float]
    for k, v in b.tis[i]: d[k] = pyMax(0.0, v - a.tis[i].getOrDefault(k, 0.0))
    tis.add d
  var dsp: OrderedTable[string, float]
  var modemAwake = 0.0
  for name in Subsystems:
    let (sa, sb) = (a.qcom.getOrDefault(name), b.qcom.getOrDefault(name))
    if sa.isNone or sb.isNone or not a.rproc.getOrDefault(name) or
        not b.rproc.getOrDefault(name):
      continue
    let slept = (sleepTicks(sb.get, b.qnow) - sleepTicks(sa.get, a.qnow)) / QcomTickHz
    let awake = pyMin(dt, pyMax(0.0, dt - slept))
    if name == "modem": modemAwake = awake
    else: dsp[name] = awake
  for key, p in procs.mpairs:
    if key in c.acc.fg: p.fgS = c.acc.fg[key]
    if key.startsWith("app:") or key.startsWith("exe:") or key.startsWith("android:"):
      # active in the interval, minus the time a window of it was shown
      p.bgS = pyMax(0.0, c.acc.awakeS - c.acc.shown.getOrDefault(key, 0.0))
  for key, fg in c.acc.fg:
    if key notin procs: procs[key] = ProcUse(cpuS: newSeq[float](c.ncl), fgS: fg)
  result = Interval(dt: dt, awakeS: c.acc.awakeS, suspendedS: c.acc.suspendedS,
    offAwakeS: c.acc.offAwakeS, litS: @(c.acc.litS), brightS: @(c.acc.brightS), tis: tis,
    irqS: irq, busy: busy, procs: procs, dspAwakeS: dsp)
  if a.wifi.isSome and b.wifi.isSome:
    let (x, y) = (a.wifi.get, b.wifi.get)
    result.wifi = some(WifiUse(upS: if x.up and y.up: dt else: 0.0,
      rxBytes: max(0'i64, y.rxBytes - x.rxBytes).float, txBytes: max(0'i64, y.txBytes - x.txBytes).float,
      rxPkts: max(0'i64, y.rxPkts - x.rxPkts).float, txPkts: max(0'i64, y.txPkts - x.txPkts).float))
  var modem = ModemUse(awakeS: modemAwake)
  if a.mnet.isSome and b.mnet.isSome:
    modem.rxBytes = max(0'i64, b.mnet.get.rxBytes - a.mnet.get.rxBytes).float
    modem.txBytes = max(0'i64, b.mnet.get.txBytes - a.mnet.get.txBytes).float
  if a.rproc.getOrDefault("modem") and b.rproc.getOrDefault("modem") and not b.airplane:
    modem.upS = dt
  result.modem = some(modem)
  if a.bt.isSome and b.bt.isSome:
    result.bluetooth = some(BluetoothUse(onS: if a.bt.get.up and b.bt.get.up: dt else: 0.0,
      bytes: max(0'i64, b.bt.get.bytes - a.bt.get.bytes).float,
      pkts: max(0'i64, b.bt.get.pkts - a.bt.get.pkts).float))

proc sample*(c: Collector, forceClose = false) =
  c.poll()
  let snap = c.snapshot()
  # cluster busy time: scanProcs splits by it
  c.clusterBusy = newSeq[float](c.ncl)
  if c.prev.isSome:
    for cpu, (task, _) in snap.stat:
      if cpu in c.prev.get.stat:
        c.clusterBusy[c.clusterOf.getOrDefault(cpu, 0)] +=
          max(0'i64, task - c.prev.get.stat[cpu].task).float / tick()
  var procs = c.scanProcs(if c.prev.isSome: some(c.prev.get.boot) else: none(float))
  let bat = snap.bat
  var litMask = 0'i64
  for i, (lit, _) in c.screen:
    if lit: litMask += 1'i64 shl i
  let usbMw = if bat.usbOnline: bat.usbUv.get(0).float * bat.usbUa.get(0).float / 1e9 else: 0.0
  if bat.level.isSome:
    proc scaled(x: Option[int64], by: float): Option[float] =
      if x.isSome: some(x.get.float / by) else: none(float)
    c.grouper.pending.samples.add SampleRow(t: pyRound(snap.wall, 1), level: bat.level,
      status: some(bat.status), charger: if bat.usbOnline: 1 else: 0,
      currentMa: scaled(bat.currentUa, 1000.0), voltageV: scaled(bat.voltageUv, 1e6),
      chargeMah: scaled(bat.chargeUah, 1000.0), usbMw: usbMw, lit: litMask)
  if c.prev.isSome and snap.boot > c.prev.get.boot:
    let a = c.prev.get
    let iv = c.interval(a, snap, procs)
    let entries = intervalModel(iv, c.profile)
    let (sa, sb) = (a.bat.toSample, bat.toSample)
    let kind = intervalKind(sa, sb)
    let (measured, frozen) = measuredDrain(kind, sa, sb, iv.dt, c.frozen)
    c.frozen = frozen
    c.grouper.add(kind, measured, entries, a.wall, snap.wall)
  c.prev = some(snap)
  c.resetAcc()
  if forceClose: c.grouper.closeGroup()

# -- the store and the report ----------------------------------------------------

proc flush*(c: Collector) =
  if c.screenSince.isSome:
    # a lit stretch is stored in pieces, so a stop (or a crash) keeps it
    let now = epochTime()
    c.grouper.pending.periods.add (c.screenSince.get, now, "screen")
    c.screenSince = some(now)
  let p = c.grouper.takePending()
  c.db.write(p.samples, p.periods, p.usage, p.groups)
  c.db.setMeta("calibration", c.grouper.calibration.toJson)
  discard c.db.prune(epochTime())

proc ownCpu(): (float, int) =
  var r: Rusage
  discard getrusage(RUSAGE_SELF, addr r)
  (r.ru_utime.tv_sec.float + r.ru_utime.tv_usec.float / 1e6 + r.ru_stime.tv_sec.float +
    r.ru_stime.tv_usec.float / 1e6, r.ru_maxrss.int)

proc collectorInfo(c: Collector): JsonNode =
  let (cpuNow, rss) = ownCpu()
  let cpu = cpuNow - c.selfCpu0
  let up = max(1.0, clock(CLOCK_MONOTONIC_ID) - c.startedMono)
  %*{"cpu_s": pyRound(cpu, 2), "awake_s": pyRound(up, 0).int64,
     "cpu_pct_of_core": pyRound(100.0 * cpu / up, 3), "rss_kb": rss}

proc reportContext*(p: Profile, cal: Calibration, now: float, openPeriods: JsonNode,
    collector: JsonNode, status: JsonNode): JsonNode =
  ## What the report needs besides the store (Python's report.build context).
  var scales = newJObject()
  let s = cal.scales
  for g in model.Group: scales[$g] = %s[g]
  %*{"now": now, "open_periods": openPeriods, "collector": collector,
     "capacity_mah": p.capacityMah(), "profile": p.summary(), "scales": scales,
     "status": status}

proc buildReportFile*(dbPath: string, context: JsonNode): JsonNode =
  ## The report of a store; raises IOError when there is none.
  if not fileExists(dbPath):
    raise newException(IOError, "unable to open database file: " & dbPath)
  let db = openReadOnly(dbPath)
  defer: db.close()
  buildReport(db, context["now"].getFloat, context)

proc writeReport*(c: Collector) =
  let now = epochTime()
  var openPeriods = newJArray()
  if c.screenSince.isSome: openPeriods.add %*[c.screenSince.get, now, "screen"]
  let status = if c.prev.isSome: %c.prev.get.bat.status else: newJNull()
  let rep = buildReportFile(c.dbPath, reportContext(c.profile, c.grouper.calibration, now,
    openPeriods, c.collectorInfo(), status))
  let tmp = c.reportPath & ".tmp"
  writeFile(tmp, $rep)
  moveFile(tmp, c.reportPath) # rename(2): readers see the old or the new file

proc clear*(c: Collector) =
  c.grouper.group = none(OpenGroup)
  c.grouper.pending = Pending()
  c.screenSince = none(float)
  c.db.clear()
  c.resetAcc()
  (c.pollMono, c.pollBoot) = monoBoot()
  c.prev = none(Snapshot) # the next sample is a fresh baseline
  discard c.scanProcs(none(float))

proc touch*(path: string) =
  try:
    writeFile(path, formatFloat(epochTime(), ffDecimal, 3) & "\n")
  except IOError, OSError:
    discard

proc newCollector*(dbPath = DbPath, reportPath = RunDir / "report.json"): Collector =
  result = Collector(dbPath: dbPath, reportPath: reportPath, clocks: systemClocks,
    readScreen: proc (): seq[tuple[lit: bool, brightness: float]] = sources.readScreen(),
    wcState: proc (): JsonNode = sources.wcState())
  result.policies = cpufreqPolicies()
  var clusters: seq[seq[int]]
  for (_, cpus) in result.policies: clusters.add cpus
  if clusters.len == 0: clusters = DefaultClusters
  result.ncl = clusters.len
  for i, cpus in clusters:
    for cpu in cpus: result.clusterOf[cpu] = i
  result.profile = loadProfile(clusters = clusters)
  ensureDir(dbPath)
  result.db = store.connect(dbPath)
  result.grouper.calibration = calibrationFrom(result.db.getMeta("calibration"))
  result.screen = result.readScreen()
  let (_, boot, mono) = result.clocks()
  (result.pollBoot, result.pollMono) = (boot, mono)
  result.startedMono = mono
  result.selfCpu0 = ownCpu()[0]

proc newTestCollector*(clocks: proc (): Clocks,
    readScreen: proc (): seq[tuple[lit: bool, brightness: float]],
    wcState: proc (): JsonNode): Collector =
  ## A collector without a store or system readings (the Polling tests).
  result = Collector(clocks: clocks, readScreen: readScreen, wcState: wcState, ncl: 3)
  result.screen = @[(false, 0.0), (false, 0.0)]
  let (_, boot, mono) = clocks()
  (result.pollBoot, result.pollMono) = (boot, mono)

proc close*(c: Collector) =
  c.db.close()
