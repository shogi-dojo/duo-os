## Battery usage report consumed by Duo Settings.
import std/[algorithm, json, math, strutils, tables]
import readonly_store

const
  FullLevel = 90
  GapSeconds = 600.0
  BucketSeconds = 600.0
  MaxPoints = 360

type
  Sample = tuple[t: float, level: int64, charging: bool]
  Period = tuple[start, finish: float, kind: string]
  Span = tuple[start, finish: float]
  Usage = object
    mah, cpu, gpu: float
    extra: OrderedTable[string, float]
  Calibration = object
    count: int
    measured, prior: float
    ratios: seq[float]
  BatteryClass = enum battery, charger

proc cSnprintf(buffer: cstring, size: csize_t, format: cstring): cint
  {.importc: "snprintf", header: "<stdio.h>", varargs.}

proc rounded(value: float, places: int): float =
  # A binary multiplication before rounding would change half-way results
  # such as 2.675. Format the original binary value at the requested scale.
  var buffer: array[384, char]
  let size = cSnprintf(cast[cstring](addr buffer[0]), buffer.len.csize_t, "%.*f", places.cint, value)
  if size < 0 or size.int >= buffer.len or value.classify in {fcNan, fcInf, fcNegInf}:
    raise newException(ValueError, "non-finite battery report value")
  parseFloat($cast[cstring](addr buffer[0]))

proc second(value: float): int64 =
  rounded(value, 0).int64

proc field(node: JsonNode, key: string): JsonNode =
  if node.kind == JObject and node.hasKey(key): node[key] else: newJNull()

proc samples(db: Database): seq[Sample] =
  for row in db.rows("SELECT t, level, charger FROM samples WHERE level IS NOT NULL ORDER BY t"):
    result.add (row.number(0), row.integer(1), row.integer(2) != 0)

proc window(history: openArray[Sample], now: float): tuple[index: int, start: float, reason: string] =
  if history.len == 0:
    return (0, now, "empty")
  result = (0, history[0].t, "oldest")
  for i in 1 ..< history.len:
    let before = history[i - 1]
    let after = history[i]
    if before.charging and not after.charging and max(before.level, after.level) >= FullLevel:
      result = (i, after.t, "full")

proc periods(db: Database, start: float, openPeriods: JsonNode): seq[Period] =
  for row in db.rows("SELECT t0, t1, what FROM periods WHERE t1 >= ? ORDER BY t0", start):
    result.add (row.number(0), row.number(1), row.text(2))
  if openPeriods.kind == JArray:
    for item in openPeriods:
      if item[1].getFloat >= start:
        result.add (max(item[0].getFloat, start), item[1].getFloat, item[2].getStr)

proc bridged(suspends: openArray[Span], starts: openArray[float], t0, t1: float): bool =
  if t1 - t0 <= GapSeconds:
    return true
  var covered = 0.0
  var last = t0
  for i in max(0, starts.upperBound(t0) - 1) ..< suspends.len:
    let period = suspends[i]
    if period.start >= t1:
      break
    let a = max(period.start, last)
    let b = min(period.finish, t1)
    if b > a:
      covered += b - a
      last = b
  t1 - t0 - covered <= GapSeconds

proc graph(history: openArray[Sample], periods: seq[Period]):
    tuple[data: JsonNode, onSeconds: float, usedPct: float] =
  var suspends: seq[Span]
  var starts: seq[float]
  var screen = newJArray()
  var suspended = newJArray()
  for span in periods:
    if span.kind == "screen":
      screen.add %*[second(span.start), second(span.finish)]
    elif span.kind == "suspend":
      suspended.add %*[second(span.start), second(span.finish)]
      suspends.add (span.start, span.finish)
  suspends.sort()
  for span in suspends:
    starts.add span.start

  var charging = newJArray()
  var chargeStart: float
  var inCharge = false
  var points = newJArray()
  for i, sample in history:
    let hasNext = i + 1 < history.len
    let near = hasNext and bridged(suspends, starts, sample.t, history[i + 1].t)
    let endTime = if near: history[i + 1].t else: sample.t
    if sample.charging:
      if not inCharge:
        chargeStart = sample.t
        inCharge = true
      if not near or not history[i + 1].charging:
        charging.add %*[second(chargeStart), second(endTime)]
        inCharge = false
    elif near and not history[i + 1].charging:
      result.onSeconds += endTime - sample.t
      result.usedPct += max(0'i64, sample.level - history[i + 1].level).float

  if history.len <= MaxPoints:
    for sample in history:
      points.add %*[second(sample.t), sample.level]
  else:
    let step = history.len.float / MaxPoints.float
    for i in 0 ..< MaxPoints:
      let sample = history[int(i.float * step)]
      points.add %*[second(sample.t), sample.level]
    let last = %*[second(history[^1].t), history[^1].level]
    if points[points.len - 1] != last:
      points.add last

  result.data = %*{"points": points, "charging": charging, "screen": screen, "suspended": suspended}

proc remaining(history: openArray[Sample]): JsonNode =
  if history.len == 0 or history[^1].charging:
    return newJNull()
  let last = history[^1]
  for sample in history:
    if sample.t >= last.t - 3600 and not sample.charging:
      let elapsed = last.t - sample.t
      let drop = sample.level - last.level
      if elapsed >= 900 and drop > 0:
        return %(last.level.float / (drop.float / (elapsed / 3600.0)))
      break
  newJNull()

proc usage(db: Database, start: float): tuple[entries: JsonNode, totals: array[BatteryClass, float]] =
  var buckets: array[BatteryClass, OrderedTable[string, Usage]]
  for row in db.rows(
      "SELECT kind, key, mah, cpu_mah, gpu_mah, extra FROM usage WHERE bucket + ? > ?",
      BucketSeconds, start):
    let kind = if row.text(0) == "battery": battery else: charger
    let key = row.text(1)
    let entry = addr buckets[kind].mgetOrPut(key, Usage())
    entry.mah += row.number(2)
    entry.cpu += row.number(3)
    entry.gpu += row.number(4)
    let extra = row.text(5)
    if extra.len > 0:
      let values = parseJson(extra)
      if values.kind == JObject:
        for key, value in values:
          entry.extra.mgetOrPut(key, 0.0) += value.getFloat

  result.entries = newJObject()
  for kind in BatteryClass:
    var sorted: seq[(string, Usage)]
    for key, entry in buckets[kind]:
      if entry.mah >= 0.0005 or entry.extra.getOrDefault("fg_s") != 0:
        sorted.add (key, entry)
    sorted.sort(proc(a, b: (string, Usage)): int = cmp(b[1].mah, a[1].mah))
    var items = newJArray()
    for (key, entry) in sorted:
      var extra = newJObject()
      for key, value in entry.extra:
        extra[key] = %rounded(value, 2)
      let mah = rounded(entry.mah, 3)
      result.totals[kind] += mah
      items.add %*{"key": key, "mah": mah, "cpu_mah": rounded(entry.cpu, 3),
        "gpu_mah": rounded(entry.gpu, 3), "extra": extra}
    result.entries[$kind] = items

proc calibration(db: Database, start: float, context: JsonNode): JsonNode =
  var groups: array[BatteryClass, Calibration]
  for row in db.rows("SELECT kind, measured, prior FROM groups WHERE t1 >= ?", start):
    let kind = row.text(0)
    let prior = row.number(2)
    if kind notin ["battery", "charger"] or row.isNull(1) or prior == 0:
      continue
    let group = addr groups[if kind == "battery": battery else: charger]
    let measured = row.number(1)
    inc group.count
    group.prior += prior
    group.measured += measured
    if prior > 0:
      group.ratios.add measured / prior

  result = newJObject()
  for kind in BatteryClass:
    let group = addr groups[kind]
    group.ratios.sort()
    let n = group.ratios.len
    result[$kind] = %*{
      "groups": group.count, "measured_mah": rounded(group.measured, 2), "prior_mah": rounded(group.prior, 2),
      "ratio": (if group.prior != 0: %rounded(group.measured / group.prior, 3) else: newJNull()),
      "ratio_p25": (if n > 0: %rounded(group.ratios[n div 4], 3) else: newJNull()),
      "ratio_median": (if n > 0: %rounded(group.ratios[n div 2], 3) else: newJNull()),
      "ratio_p75": (if n > 0: %rounded(group.ratios[(3 * n) div 4], 3) else: newJNull())
    }
  result["scales"] = context.field("scales")
  result["profile"] = context.field("profile")

proc buildReport*(db: Database, now: float, context: JsonNode): JsonNode =
  # A single read transaction keeps report sections on the same snapshot.
  for _ in db.rows("BEGIN"):
    discard
  defer:
    for _ in db.rows("ROLLBACK"):
      discard
  let history = samples(db)
  let win = window(history, now)
  let spans = periods(db, win.start, context.field("open_periods"))
  let usageData = usage(db, win.start)
  let chart = graph(history.toOpenArray(win.index, history.high), spans)
  let collector = context.field("collector")
  let haveSamples = history.len > 0
  result = %*{
    "version": 1, "generated": rounded(now, 1),
    "window": {"start": rounded(win.start, 1), "end": rounded(now, 1), "reason": win.reason,
      "start_level": (if haveSamples: %history[win.index].level else: newJNull())},
    "battery": {"level": (if haveSamples: %history[^1].level else: newJNull()),
      "charger": (if haveSamples: %history[^1].charging else: newJNull()), "status": context.field("status"),
      "on_battery_s": second(chart.onSeconds), "used_pct": rounded(chart.usedPct, 1),
      "used_mah": rounded(usageData.totals[battery], 1), "charger_mah": rounded(usageData.totals[charger], 1),
      "capacity_mah": context.field("capacity_mah"), "remaining_h": remaining(history)},
    "graph": chart.data, "entries": usageData.entries, "calibration": calibration(db, win.start, context),
    "collector": (if collector.kind == JObject: collector else: newJObject())
  }
