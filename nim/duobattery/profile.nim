## The power figures the estimates start from (battery/duo2battery/profile.py).
##
## Android's power_profile.xml (currents in mA at the battery) when the owner
## installed it, the kernel's energy model for the CPU where the table has no
## figure, and our own round assumptions for the rest. The calibration scales
## them all (model.nim). `sources` says where each figure came from.
import std/[algorithm, json, os, parsexml, streams, strutils, tables]
import pycompat

const
  ProfilePaths* = ["/opt/duo2-power-profile/power_profile.xml"]
  EnergyModel* = "/sys/kernel/debug/energy_model"
  NominalV* = 3.85
  GpuMaxMa* = 700.0
  GpuMaxHz* = 840e6
  DefaultClusters* = @[@[0, 1, 2, 3], @[4, 5, 6], @[7]]

let assumed = {
  "screen.on": 120.0,
  "screen.full": 300.0,
  "cpu.active": 5.0,
  "wifi.controller.idle": 2.0,
  "wifi.controller.rx": 150.0,
  "wifi.controller.tx": 180.0,
  "modem.controller.idle": 8.0,
  "modem.controller.rx": 150.0,
  "modem.controller.tx": 180.0,
  "radio.on": 10.0,
  "bluetooth.on": 1.0,
  "bluetooth.active": 100.0,
  "dsp.audio": 20.0,
  "battery.capacity": 4400.0,
}.toTable

type
  TableValue* = object
    case isArray*: bool
    of false: number*: float
    of true: values*: seq[float]
  PowerTable* = Table[string, TableValue]
  Point* = tuple[x, y: float]
  Domain* = tuple[cpus: seq[int], states: seq[tuple[khz, microwatts: int]]]
  Profile* = ref object
    table*: PowerTable
    sources*: Table[string, string]
    em*: seq[Domain]
    clusters*: seq[seq[int]]
    cpuPoints*: seq[seq[Point]]

proc number(text: string): (bool, float) =
  try:
    (true, parseFloat(text.strip()))
  except ValueError:
    (false, 0.0)

proc parsePowerProfile*(text: string): PowerTable =
  ## {name: number | [number]} from the direct children of the root element,
  ## as ElementTree reads them: an element's own text is the text before
  ## its first child; an array's values are its direct `value` children.
  var parser: XmlParser
  parser.open(newStringStream(text), "power_profile.xml")
  defer: parser.close()
  var depth = 0
  var tag, name, own, child = ""
  var childTag = ""
  var hasChild = false
  var values: seq[float]
  proc started(tagName: string) =
    inc depth
    if depth == 2:
      (tag, name, own, hasChild, values) = (tagName, "", "", false, newSeq[float]())
    elif depth == 3:
      (childTag, child, hasChild) = (tagName, "", true)
  while true:
    parser.next()
    case parser.kind
    of xmlElementStart, xmlElementOpen:
      started(parser.elementName)
    of xmlAttribute:
      if depth == 2 and parser.attrKey == "name":
        name = parser.attrValue
    of xmlCharData, xmlWhitespace, xmlEntity, xmlCData:
      let piece = if parser.kind != xmlEntity: parser.charData
                  else: {"amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"}.toTable
                        .getOrDefault(parser.entityName, "&" & parser.entityName & ";")
      if depth == 2 and not hasChild: own.add piece
      elif depth == 3: child.add piece
    of xmlElementEnd:
      if depth == 3 and childTag == "value":
        let (ok, value) = number(child)
        if ok: values.add value
      elif depth == 2 and name != "":
        if tag == "item":
          let (ok, value) = number(own)
          if ok: result[name] = TableValue(isArray: false, number: value)
        elif tag == "array":
          if values.len == 0:
            let (ok, value) = number(own)
            if ok: values = @[value]
          result[name] = TableValue(isArray: true, values: values)
      dec depth
    of xmlError:
      raise newException(ValueError, parser.errorMsg())
    of xmlEof:
      break
    else:
      discard
  if depth != 0:
    raise newException(ValueError, "power_profile.xml: unclosed element")

proc parseCpuList*(text: string): seq[int] =
  for part in text.strip().split(','):
    if part.len == 0: continue
    let dash = part.find('-')
    if dash >= 0:
      for cpu in parseInt(part[0 ..< dash].strip()) .. parseInt(part[dash + 1 .. ^1].strip()):
        result.add cpu
    else:
      result.add parseInt(part.strip())

proc readEnergyModel*(base = EnergyModel): seq[Domain] =
  ## [(cpus, [(khz, microwatts)])] per perf domain, or [] (debugfs, root).
  var names: seq[string]
  try:
    for kind, path in walkDir(base, relative = true, checkDir = true):
      names.add path
  except OSError:
    return
  names.sort()
  for d in names:
    let path = base / d
    var cpus: seq[int]
    try:
      cpus = parseCpuList(readFile(path / "cpus"))
    except IOError, OSError, ValueError:
      continue
    var states: seq[tuple[khz, microwatts: int]]
    var entries: seq[string]
    try:
      for kind, entry in walkDir(path, relative = true, checkDir = true):
        entries.add entry
    except OSError:
      continue
    for ps in entries:
      if not ps.startsWith("ps:"): continue
      try:
        let khz = parseInt(readFile(path / ps / "frequency").strip())
        let uw = parseInt(readFile(path / ps / "power").strip())
        states.add (khz, uw)
      except IOError, OSError, ValueError:
        continue
    if cpus.len > 0 and states.len > 0:
      result.add (cpus, states.sorted())
  result.sort(proc (a, b: Domain): int = cmp(min(a.cpus), min(b.cpus)))

proc interpolate*(points: openArray[Point], x: float): (bool, float) =
  ## Linear interpolation over sorted points, clamped at the ends.
  if points.len == 0:
    return (false, 0.0)
  if x <= points[0].x:
    return (true, points[0].y)
  for i in 0 ..< points.len - 1:
    let (x0, y0) = points[i]
    let (x1, y1) = points[i + 1]
    if x <= x1:
      return (true, if x1 != x0: y0 + (y1 - y0) * (x - x0) / (x1 - x0) else: y1)
  (true, points[^1].y)

proc newProfile*(table = PowerTable(), energyModel: seq[Domain] = @[],
    clusters: seq[seq[int]] = @[]): Profile =
  result = Profile(table: table, em: energyModel, clusters: clusters)
  if result.clusters.len == 0:
    for domain in energyModel: result.clusters.add domain.cpus
  if result.clusters.len == 0:
    result.clusters = DefaultClusters
  for i, cpus in result.clusters:
    let speeds = table.getOrDefault("cpu.core_speeds.cluster" & $i)
    let power = table.getOrDefault("cpu.core_power.cluster" & $i)
    if speeds.isArray and power.isArray and speeds.values.len > 0 and
        speeds.values.len == power.values.len:
      var points: seq[Point]
      for j, speed in speeds.values: points.add (speed, power.values[j])
      result.cpuPoints.add points.sorted()
      result.sources["cpu.cluster" & $i] = "power_profile"
      continue
    var found = false
    for domain in energyModel:
      if domain.cpus.len > 0 and domain.cpus[0] in cpus:
        var points: seq[Point]
        for state in domain.states:
          points.add (state.khz.float, state.microwatts.float / 1000.0 / NominalV)
        result.cpuPoints.add points
        result.sources["cpu.cluster" & $i] = "energy model"
        found = true
        break
    if not found:
      result.cpuPoints.add @[(300000.0, 5.0), (3000000.0, 300.0)]
      result.sources["cpu.cluster" & $i] = "assumed"

proc loadProfile*(paths: openArray[string] = ProfilePaths, emBase = EnergyModel,
    clusters: seq[seq[int]] = @[]): Profile =
  var table: PowerTable
  for path in paths:
    try:
      table = parsePowerProfile(readFile(path))
      break
    except IOError, OSError, ValueError:
      continue
  newProfile(table, readEnergyModel(emBase), clusters)

proc has*(p: Profile, name: string): bool = name in p.table

proc value*(p: Profile, name: string): float =
  if name in p.table:
    let v = p.table[name]
    if not v.isArray or v.values.len > 0:
      if name notin p.sources: p.sources[name] = "power_profile"
      return if v.isArray: v.values[^1] else: v.number
  if name notin p.sources: p.sources[name] = "assumed"
  assumed.getOrDefault(name, 0.0)

proc cpuMa*(p: Profile, cluster: int, khz: float): float =
  ## mA one busy core of `cluster` draws at `khz` (interpolated).
  let points = if cluster < p.cpuPoints.len: p.cpuPoints[cluster] else: p.cpuPoints[^1]
  let (ok, value) = interpolate(points, khz)
  if ok: value else: 0.0

proc screen*(p: Profile): (float, float) =
  ## (on, full) mA for both panels together.
  (p.value("screen.on"), p.value("screen.full"))

proc radioOn*(p: Profile): float =
  let v = p.table.getOrDefault("radio.on")
  if v.isArray and v.values.len > 0:
    p.sources["radio.on"] = "power_profile"
    return v.values[^1] # the last signal bin: in service
  p.value("radio.on")

proc bluetooth*(p: Profile): (float, float) =
  let on = if p.has("bluetooth.controller.idle"): p.value("bluetooth.controller.idle")
           else: p.value("bluetooth.on")
  let active = if p.has("bluetooth.controller.rx"):
      (p.value("bluetooth.controller.rx") + p.value("bluetooth.controller.tx")) / 2
    else: p.value("bluetooth.active")
  (on, active)

proc dspMa*(p: Profile, name: string): float =
  if name in ["adsp", "cdsp"]:
    p.sources["dsp." & name] = if p.has("dsp.audio"): "power_profile (dsp.audio)" else: "assumed"
    return p.value("dsp.audio")
  p.sources["dsp." & name] = "assumed"
  6.0 # DSP_ASSUMED: the SLPI, and any other DSP

proc gpuMa*(p: Profile, hz: float): float =
  ## mA of the GPU busy at `hz` (assumed: scales with the frequency squared).
  p.sources["gpu"] = "assumed"
  let r = pyMax(0.0, pyMin(1.5, hz / GpuMaxHz))
  GpuMaxMa * (0.15 + 0.85 * r * r)

proc capacityMah*(p: Profile): float =
  if p.has("battery.typical.capacity"): p.value("battery.typical.capacity")
  else: p.value("battery.capacity")

proc summary*(p: Profile): JsonNode =
  ## What the report says about the figures' origins.
  var names: seq[string]
  for name in p.sources.keys: names.add name
  names.sort()
  var sources = newJObject()
  for name in names: sources[name] = %p.sources[name]
  %*{"file": p.table.len > 0, "sources": sources}
