## The collector's pure parts (battery/duo2battery/collector.py): when the
## 10 s look, the sample and the store are due, and the calibration groups
## that turn interval estimates into stored usage.
import std/[options, tables]
import model, pycompat, store

const
  PollS* = 10.0
  SampleS* = 60.0
  FlushS* = 600.0
  GroupMah* = 10.0
  GroupMaxS* = 1800.0

type
  Step* = enum stepNone, stepPoll, stepSample
  Timers* = object
    ## The look and the sample on CLOCK_MONOTONIC (they need not run while
    ## the phone sleeps: the sleep hook samples around every suspend), the
    ## store on CLOCK_BOOTTIME (the time asleep counts).
    poll*, sample*, flush*: float
  GroupInterval* = tuple[t0, t1: float, entries: Entries]
  OpenGroup* = object
    kind*: IntervalKind ## kindBattery, kindCharger or kindCharging
    t0*, t1*: float
    measured*: Option[float]
    intervals*: seq[GroupInterval]
  Pending* = object
    samples*: seq[SampleRow]
    periods*: seq[PeriodRow]
    usage*: OrderedTable[UsageKey, UsageRow]
    groups*: seq[GroupRow]
  Grouper* = object
    group*: Option[OpenGroup]
    calibration*: Calibration
    pending*: Pending

proc sampled*(t: var Timers, mono: float) =
  t.poll = mono + PollS
  t.sample = mono + SampleS

proc polled*(t: var Timers, mono: float) =
  t.poll = mono + PollS

proc stored*(t: var Timers, boot: float) =
  t.flush = boot + FlushS

proc initTimers*(mono, boot: float): Timers =
  result.sampled(mono)
  result.stored(boot)

proc timeout*(t: Timers, mono, boot: float): float =
  pyMax(0.0, min(min(t.poll - mono, t.sample - mono), t.flush - boot))

proc due*(t: Timers, mono, boot: float): (Step, bool) =
  ## (the step due, whether the store is due).
  let step = if mono >= t.sample: stepSample elif mono >= t.poll: stepPoll else: stepNone
  (step, boot >= t.flush)

proc closeGroup*(g: var Grouper) =
  ## Calibrate the open group and add its allocations to the pending usage.
  if g.group.isNone: return
  let group = g.group.get
  g.group = none(OpenGroup)
  if group.intervals.len == 0: return
  var intervals: seq[Entries]
  for iv in group.intervals: intervals.add iv.entries
  let (alloc, summary) = allocate(intervals, group.measured, g.calibration,
    learn = group.kind == kindBattery)
  let cls = if group.kind == kindBattery: "battery" else: "charger"
  let beta = g.calibration.scales()
  for i, iv in group.intervals:
    let bucket = bucketOf((iv.t0 + iv.t1) / 2)
    for key, e in iv.entries:
      let k: UsageKey = (bucket, cls, key)
      if k notin g.pending.usage:
        g.pending.usage[k] = UsageRow()
      let u = addr g.pending.usage[k]
      let mah = alloc[i].getOrDefault(key, 0.0)
      u.mah += mah
      var terms: seq[float]
      for grp, v in e.parts: terms.add beta[grp] * v
      let adj = pySum(terms)
      if adj > 0:
        u.cpuMah += mah * beta[cpu] * e.parts.getOrDefault(cpu, 0.0) / adj
        u.gpuMah += mah * beta[gpu] * e.parts.getOrDefault(gpu, 0.0) / adj
      u.extra = mergeExtra(u.extra, e.extra)
  g.pending.groups.add GroupRow(t0: group.t0, t1: group.t1,
    kind: if group.kind == kindCharging: "charging" else: cls,
    measured: summary.measured, prior: summary.prior, model: summary.model,
    scale: summary.scale)

proc add*(g: var Grouper, kind: IntervalKind, measured: Option[float], entries: Entries,
    t0, t1: float) =
  ## One interval into the open group (a mixed interval counts as charging);
  ## the group closes at 10 mAh measured, after 30 minutes, or when the kind
  ## changes.
  let cls = if kind in {kindBattery, kindCharger}: kind else: kindCharging
  if g.group.isSome and g.group.get.kind != cls:
    g.closeGroup()
  if g.group.isNone:
    g.group = some(OpenGroup(kind: cls, t0: t0, t1: t1,
      measured: if measured.isSome: some(0.0) else: none(float)))
  let open = addr g.group.get
  open.t1 = t1
  if measured.isNone:
    open.measured = none(float)
  elif open.measured.isSome:
    open.measured = some(open.measured.get + measured.get)
  open.intervals.add (t0, t1, entries)
  if open.measured.get(0.0) >= GroupMah or t1 - open.t0 >= GroupMaxS:
    g.closeGroup()

proc takePending*(g: var Grouper): Pending =
  result = move g.pending
  g.pending = Pending()
