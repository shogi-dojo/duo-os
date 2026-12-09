# SPDX-License-Identifier: GPL-3.0-or-later
## Automatic brightness entry points, using only the kernel backlight API.
import std/[algorithm, atomics, json, monotimes, net, options, os, posix, sets,
            strformat, strutils, tables, times]
import ./[brightness, ssc]

const
  Config = "/etc/duo2/brightness.conf"
  State = "/var/lib/duo2-brightness/state"
  BacklightRoot = "/sys/class/backlight"
  WcSocket = "/run/duo-wc/admin.sock"
  LightTypes = ["lightfusion", "ambient_light_oc", "ambient_light"]
  LightRate = 4.0'f32 # Android's automatic brightness samples every 250 ms

type
  PanelPower* = enum unreported, lit, dark
  Backlight = tuple[path: string, maximum: int]
  Backlights* = object
    devices: seq[Backlight]
    written: Option[int]
  LightSensor = object
    client: Client
    enabled: seq[Sensor]
    values: OrderedTable[Suid, float]
    unknown: HashSet[uint32]

var
  panelPower: Atomic[PanelPower]
  stopping {.volatile.}: cint

proc stopHandler(_: cint) {.noconv.} =
  stopping = 1

proc clock(): float =
  float(getMonoTime().ticks) / 1_000_000_000.0

proc log(message: string) =
  echo message
  stdout.flushFile()

proc readSwitch*(path: string): bool =
  try:
    for line in lines(path):
      let text = line.split('#', 1)[0]
      let fields = text.split('=', 1)
      if fields.len == 2 and fields[0].strip() == "auto":
        result = fields[1].strip().toLowerAscii() in ["on", "1", "yes", "true"]
  except IOError, OSError:
    discard

proc openBacklights*(root: string): Backlights =
  var entries: seq[string]
  try:
    for _, path in walkDir(root):
      entries.add(path)
  except OSError:
    return
  entries.sort()
  for path in entries:
    try:
      let maximum = parseInt(readFile(path / "max_brightness").strip())
      if maximum > 0:
        result.devices.add((path, maximum))
    except IOError, OSError, ValueError:
      discard

proc readLevel*(lights: Backlights): Option[tuple[level, maximum: int]] =
  if lights.devices.len > 0:
    let (path, maximum) = lights.devices[0]
    try:
      return some((parseInt(readFile(path / "brightness").strip()), maximum))
    except IOError, OSError, ValueError:
      discard

proc writeLevel*(lights: var Backlights, fraction: float) =
  for index, (path, maximum) in lights.devices:
    let value = level(fraction, maximum)
    try:
      writeFile(path / "brightness", $value)
      if index == 0:
        lights.written = some(value)
    except IOError, OSError:
      log(path & ": " & getCurrentExceptionMsg())

proc powerFrom*(message: JsonNode): Option[PanelPower] =
  var state = message{"state"}
  if state == nil or state.kind != JObject or state.len == 0:
    state = message{"ok", "state"}
  let panels = if state == nil: nil else: state{"lit"}
  if panels != nil:
    if panels.kind == JArray:
      return some(if panels.len > 0: lit else: dark)
    if panels.kind == JNull:
      return some(dark)

proc watchPanels() {.thread.} =
  while true:
    try:
      let socket = newSocket(net.AF_UNIX, net.SOCK_STREAM, net.IPPROTO_IP)
      defer: socket.close()
      socket.connectUnix(WcSocket)
      socket.send("{\"id\":1,\"request\":\"subscribe\"}\n")
      while true:
        let line = socket.recvLine()
        if line.len == 0:
          break
        let power = powerFrom(parseJson(if line == "\r\n": "{}" else: line))
        if power.isSome:
          panelPower.store(power.get())
    except CatchableError:
      discard
    panelPower.store(unreported)
    sleep(2000)

proc close(sensor: var LightSensor) =
  if sensor.client != nil:
    for enabled in sensor.enabled:
      try:
        sensor.client.disable(enabled)
      except CatchableError:
        discard
    sensor.client.close()
    sensor.client = nil
    sensor.enabled.setLen(0)

proc open(sensor: var LightSensor) =
  sensor.client = openClient(5000)
  try:
    for sensorType in LightTypes:
      let found = sensor.client.sensors(sensorType)
      if found.len > 0:
        for candidate in found:
          sensor.client.enable(candidate, rateHz = LightRate)
          sensor.enabled.add(candidate)
        sensor.values.clear()
        var names: seq[string]
        for candidate in sensor.enabled:
          names.add(candidate.name())
        log("light: " & sensorType & " (" & names.join("; ") & ")")
        return
    raise newException(SscError, "no light sensor (" & LightTypes.join(", ") & ")")
  except CatchableError:
    sensor.close()
    raise

proc readLux(sensor: var LightSensor, milliseconds: int): Option[float] =
  var updated = false
  for event in sensor.client.events(milliseconds):
    var ours = false
    for enabled in sensor.enabled:
      if enabled.suid == event.suid:
        ours = true
        break
    if not ours:
      continue
    if event.id == MsgStdSensorEvent:
      let reading = stdEvent(event.payload)
      if reading.data.len > 0:
        sensor.values[event.suid] = float(reading.data[0])
        updated = true
    elif event.id notin [MsgPhysicalConfigEvent, MsgAttrEvent] and
         not sensor.unknown.containsOrIncl(event.id):
      log("light: message " & $event.id & " not understood")
  if updated:
    var highest = none(float)
    for lux in sensor.values.values():
      if highest.isNone or lux > highest.get():
        highest = some(lux)
    return highest

proc readOffset*(path: string): float =
  try:
    for line in lines(path):
      let fields = line.split('=', 1)
      if fields.len == 2 and fields[0].strip() == "offset":
        return parseFloat(fields[1].strip())
  except IOError, OSError, ValueError:
    discard

proc storeOffset*(path: string, offset: float) =
  try:
    createDir(parentDir(path))
    let temporary = path & ".new"
    writeFile(temporary, &"offset = {offset:.2f}\n")
    moveFile(temporary, path)
  except IOError, OSError:
    log(path & ": " & getCurrentExceptionMsg())

proc monitor() =
  var sensor: LightSensor
  sensor.open()
  defer: sensor.close()
  var light: Light
  let lights = openBacklights(BacklightRoot)
  let offset = readOffset(State)
  var lastPrint = 0.0
  var lux = none(float)
  while stopping == 0:
    let reading = sensor.readLux(250)
    let now = clock()
    if reading.isSome:
      lux = reading
      light.feed(reading.get(), now)
    if lux.isSome and now - lastPrint >= 1.0:
      lastPrint = now
      let reference = light.settled(now).get()
      let wanted = target(reference, offset)
      let current = lights.readLevel()
      let text = if current.isSome: $current.get().level & "/" & $current.get().maximum else: "?"
      var parts: seq[string]
      for value in sensor.values.values():
        parts.add(&"{value:.2f}")
      let perSensor = parts.join(" ")
      log(&"lux {lux.get():8.2f}  per sensor {perSensor}  smooth {light.smooth.get():8.2f}" &
          &"  reference {reference:8.2f}  curve {curve(reference):5.1f}  target {wanted:5.1f}" &
          &" (backlight {100.0 * toFraction(wanted):.0f} %)  now {text}")

proc daemon() =
  var thread: Thread[void]
  createThread(thread, watchPanels)
  var
    sensor: LightSensor
    light: Light
    ramp: Ramp
    lights = openBacklights(BacklightRoot)
    offset = readOffset(State)
    configTime: Option[times.Time]
    auto = false
    retryAt = 0.0
    jumpAtReading = false
    last = clock()
  defer: sensor.close()
  if lights.devices.len == 0:
    log("no backlight in " & BacklightRoot & ": nothing to do")
  log(&"duo-brightness: {lights.devices.len} backlight(s), offset {offset:.1f}")
  while stopping == 0:
    var now = clock()
    var mtime = none(times.Time)
    try:
      mtime = some(getLastModificationTime(Config))
    except OSError:
      discard
    if mtime != configTime:
      configTime = mtime
      let desired = readSwitch(Config)
      if desired != auto:
        log("automatic brightness " & (if desired: "on" else: "off"))
      auto = desired

    if not auto or lights.devices.len == 0 or panelPower.load() == dark:
      if sensor.client != nil:
        sensor.close()
        log("light sensor off (" & (if not auto: "switched off" else: "screen dark") & ")")
      ramp = default(Ramp)
      lights.written = none(int)
      sleep(500)
      last = clock()
      continue

    if sensor.client == nil:
      if now < retryAt:
        sleep(500)
        continue
      try:
        sensor.open()
      except CatchableError as error:
        log("light sensor: " & error.msg & "; again in 30 s")
        retryAt = now + 30
        continue
      light.reset()
      let current = lights.readLevel()
      if current.isSome:
        let (value, maximum) = current.get()
        ramp.jump(toPerceptual(value / maximum))
        lights.written = some(value)
      else:
        ramp.jump(50.0)
        lights.written = none(int)
      jumpAtReading = true

    var reading: Option[float]
    try:
      let moving = ramp.value.isSome and light.reference.isSome and
        abs(ramp.value.get() - target(light.reference.get(), offset)) > 0.05
      reading = sensor.readLux(if moving: 50 else: 500)
    except CatchableError as error:
      log("light sensor: " & error.msg)
      sensor.close()
      retryAt = now + 5
      continue
    now = clock()
    let elapsed = now - last
    last = now
    if reading.isSome:
      light.feed(reading.get(), now)
      if jumpAtReading:
        jumpAtReading = false
        ramp.jump(target(reading.get(), offset))

    let current = lights.readLevel()
    if current.isSome and lights.written.isSome and current.get().level != lights.written.get() and
        light.reference.isSome:
      let (value, maximum) = current.get()
      let reference = light.reference.get()
      let fraction = value / maximum
      offset = offsetFor(fraction, reference)
      storeOffset(State, offset)
      ramp.jump(toPerceptual(fraction))
      lights.written = some(value)
      log(&"the user set {value}/{maximum} at {reference:.1f} lux: offset {offset:.1f}")
      continue
    let reference = light.settled(now)
    if reference.isSome:
      discard ramp.step(target(reference.get(), offset), elapsed)
      let fraction = toFraction(ramp.value.get())
      if current.isNone or level(fraction, current.get().maximum) != current.get().level:
        lights.writeLevel(fraction)

proc runBrightness*(args: openArray[string]): int =
  discard signal(SIGINT, stopHandler)
  discard signal(SIGTERM, stopHandler)
  if "--monitor" in args:
    monitor()
  elif args.len == 0:
    daemon()
  else:
    stderr.writeLine("usage: duo-brightness [--monitor]")
    return 2
