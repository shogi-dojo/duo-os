# SPDX-License-Identifier: GPL-3.0-or-later
## Surface Duo posture and rotation daemon.
import std/[json, monotimes, options, os, posix, strformat, strutils, tables]
import ./[posture_observations, posture_policy, posture_sensors, ssc, wc_connection]

const
  ConfigPath = "/etc/duo-posed.conf"
  Help = """Usage: duo-posed [--config PATH] [--dry-run] [--debug] [--monitor] [--fake]

--fake reads posture, hinge, and accel lines from stdin.
--monitor displays sensor readings without acting on the compositor.
--dry-run logs compositor actions."""
  Defaults = [
    ("enabled", "on"), ("auto_pose", "on"), ("panels", "both"), ("auto_rotate", "on"),
    ("pose_source", "auto"), ("closed_action", "blank"), ("wake_on_open", "on"),
    ("left_output", "DSI-1"), ("right_output", "DSI-2"), ("accel_left", "1"),
    ("accel_rate", "26"), ("accel_batch_ms", "100"), ("rotation_settle_ms", "350"),
    ("rotation_hysteresis_deg", "15"), ("rotation_min_tilt", "0.45"),
    ("pose_settle_ms", "500"), ("hinge_margin_deg", "6"), ("hinge_min_proj", "0.5"),
    ("state_poll_s", "3"), ("forward_posture", "on"), ("flip_facing", "posture"),
    ("socket", "/run/duo-wc/admin.sock"), ("touch_pose", "on"),
    ("touch_pose_file", "/run/duo-posed/touch"), ("touch_handedness", ""),
    ("wake_sensors", "hall,posture"), ("wake_sensors_when", "always")]

type
  Config = Table[string, string]
  Arguments = object
    configPath: string
    fake, dryRun, monitor, debug, help: bool
  RotationChoice = tuple[pose: string, degrees: int]
  Posed = object
    config: Config
    args: Arguments
    wc: WcConnection
    state: JsonNode
    observations: Readings
    sensors: PostureSensors
    outputs, overrides: Table[string, string]
    left, right, source, forwarded: string
    hinge: HingeClassifier
    poses: Debounce[string]
    rotations: Debounce[RotationChoice]
    degrees: Table[string, int]
    wanted, applied: Option[string]
    touchSent: Option[TouchPose]
    touchFailed: bool
    wakeTypes: seq[string]
    generation: int
    lastPoll, lastMonitor: float
  FakeInput = object
    pending: string
    eofAt: Option[float]

var stopRequested, reloadRequested {.volatile.}: cint

proc signalReceived(signal: cint) {.noconv.} =
  if signal == SIGHUP:
    reloadRequested = 1
  else:
    stopRequested = 1

proc clock(): float = float(getMonoTime().ticks) / 1_000_000_000.0

proc log(text: string) =
  echo text
  stdout.flushFile()

proc configuration(path: string): Config =
  result = Defaults.toTable()
  if not fileExists(path):
    log("no " & path & ": defaults")
    return
  var index = 0
  for line in lines(path):
    inc index
    let value = line.split('#', 1)[0].strip()
    if value.len == 0:
      continue
    let fields = value.split('=', 1)
    let key = fields[0].strip()
    if fields.len != 2 or (key notin result and not key.startsWith("posture.")):
      log(&"{path}:{index}: ignored: {value}")
    else:
      result[key] = fields[1].strip()

proc enabled(config: Config, key: string): bool =
  config[key].toLowerAscii() in ["on", "1", "yes", "true"]

proc number(config: Config, key: string): float =
  parseFloat(config[key])

proc parseArguments(argv: openArray[string]): Arguments =
  result.configPath = ConfigPath
  var index = 0
  while index < argv.len:
    let arg = argv[index]
    inc index
    case arg
    of "-h", "--help":
      result.help = true
      return
    of "--dry-run": result.dryRun = true
    of "--monitor": result.monitor = true
    of "--debug": result.debug = true
    of "--fake": result.fake = true
    of "--config":
      if index >= argv.len:
        raise newException(ValueError, "--config needs a path")
      result.configPath = argv[index]
      inc index
    else:
      if arg.startsWith("--config="):
        result.configPath = arg[9 ..< arg.len]
      else:
        raise newException(ValueError, "unknown argument " & arg)

proc initPosed(cfg: Config, args: Arguments): Posed =
  result.config = cfg
  result.args = args
  result.wc = initWcConnection(cfg["socket"], args.dryRun or args.monitor or not cfg.enabled("enabled"))
  result.left = cfg["left_output"]
  result.right = cfg["right_output"]
  result.outputs = {"left": result.left, "right": result.right}.toTable()
  for key, value in cfg:
    if key.startsWith("posture."):
      result.overrides[key[8 ..< key.len]] = value
  result.hinge = initHinge(cfg.number("hinge_margin_deg"))
  result.poses = initDebounce[string](cfg.number("pose_settle_ms") / 1000.0)
  result.rotations = initDebounce[RotationChoice](cfg.number("rotation_settle_ms") / 1000.0)
  for word in cfg["wake_sensors"].split(','):
    if word.strip().len > 0:
      result.wakeTypes.add(word.strip())

proc refreshState(posed: var Posed, now: float, force = false) =
  if not force and posed.wc.snapshot != nil:
    posed.state = posed.wc.snapshot
  elif force or now - posed.lastPoll >= posed.config.number("state_poll_s"):
    posed.lastPoll = now
    try:
      let state = posed.wc.call("get_state")
      if state != nil and state.kind == JObject:
        posed.state = state
    except CatchableError as error:
      log("duo-wc not reachable: " & error.msg)

proc litPanels(state: JsonNode): seq[string] =
  let lit = state{"lit"}
  if lit != nil and lit.kind == JArray:
    for output in lit:
      if output.kind == JString:
        result.add(output.getStr())

proc hingeEstimate(posed: Posed): Option[float] =
  if posed.source == "hinge":
    return posed.observations.angle
  hingeFromAccels(posed.observations.acc.getOrDefault(posed.left),
    posed.observations.acc.getOrDefault(posed.right), posed.config.number("hinge_min_proj"))

proc postureLabel(posed: Posed): string =
  case posed.source
  of "posture":
    if posed.observations.posture notin ["unknown", "undetermined"]:
      result = posed.observations.posture
  of "hinge", "accel": result = posed.hinge.current.get("")
  else: discard

proc forwardPosture(posed: var Posed) =
  if not posed.config.enabled("forward_posture"):
    return
  let name = posed.postureLabel()
  if name.len == 0:
    return
  let lost = not posed.wc.dryRun and posed.wc.snapshot != nil and
    posed.state{"posture"}.getStr() != name
  if posed.forwarded != name or lost:
    try:
      posed.wc.act("set_posture", %*{"posture": name})
      posed.forwarded = name
    except CatchableError as error:
      log("posture: " & error.msg)

proc sensorPose(posed: var Posed): Option[string] =
  case posed.source
  of "posture":
    if posed.observations.posture.len == 0:
      return
    var outputs = posed.outputs
    let active = posed.state{"active_output"}.getStr()
    if active.len > 0:
      outputs["active"] = active
    result = poseFromPosture(posed.observations.posture, outputs, posed.overrides)
    if result.isSome and result.get().startsWith("single ") and
        posed.observations.posture.startsWith("flip") and posed.config["flip_facing"] == "accel":
      result = some("single " & facingOutput(posed.observations.acc, result.get()[7 .. ^1]))
  of "hinge", "accel":
    let hinge = posed.hingeEstimate()
    let kind = posed.hinge.classify(hinge)
    let active = posed.state{"active_output"}.getStr()
    let front = facingOutput(posed.observations.acc, if active.len > 0: active else: posed.left)
    result = poseFromHinge(kind, front)
  else:
    return
  if result == some("blank") and posed.config["closed_action"] != "blank":
    return none(string)
  result = panelOverride(result, posed.config["panels"], posed.outputs)

proc updateTouch(posed: var Posed, lit: seq[string]) =
  if not posed.config.enabled("touch_pose") or posed.args.monitor:
    return
  let display = touchDisplay(lit, posed.state{"blanked"}.getBool(), posed.left, posed.right,
    posed.postureLabel())
  let hinge = if posed.observations.angle.isNone and posed.source == "accel":
                posed.hingeEstimate()
              else: posed.observations.angle
  let reference = if lit.len == 1: lit[0] else: posed.left
  let rotation = if reference in posed.degrees: some(posed.degrees[reference]) else: none(int)
  var touch = touchPose(display, hinge, rotation, posed.config["touch_handedness"].strip())
  if not touchPoseChanged(posed.touchSent, touch):
    return
  if posed.touchSent.isSome:
    let previous = posed.touchSent.get()
    if touch.display.isNone: touch.display = previous.display
    if touch.hinge.isNone: touch.hinge = previous.hinge
    if touch.rotation.isNone: touch.rotation = previous.rotation
    if touch.hand.isNone: touch.hand = previous.hand
  let rendered = touchPoseText(touch)
  let path = posed.config["touch_pose_file"]
  try:
    writeFile(path & ".tmp", rendered)
    moveFile(path & ".tmp", path)
  except IOError, OSError:
    if not posed.touchFailed:
      log("touch pose: " & getCurrentExceptionMsg())
    posed.touchFailed = true
    return
  if posed.touchFailed or posed.touchSent.isNone or touch.display != posed.touchSent.get().display:
    log("touch pose: " & rendered.split('\n', 1)[1].strip().replace("\n", ", "))
  posed.touchFailed = false
  posed.touchSent = some(touch)

proc applyPose(posed: var Posed, pose: string, now: float) =
  posed.refreshState(now, force = true)
  if posed.state == nil:
    return
  let blanked = posed.state{"blanked"}.getBool()
  if pose == "blank":
    if not blanked:
      posed.wc.act("set_power", %*{"output": "all", "power": "off"})
    posed.applied = some(pose)
    return
  let closed = posed.applied == some("blank")
  if blanked and not (closed and posed.config.enabled("wake_on_open")):
    log("screen dark: pose " & pose & " waits for the screen")
    return
  if posed.state{"pose"}.getStr() != pose:
    let parts = pose.split(' ', 1)
    let request = %*{"pose": parts[0]}
    if parts.len == 2 and parts[1].len > 0:
      request["output"] = %parts[1]
    posed.wc.act("set_pose", request)
  elif blanked:
    posed.wc.act("set_power", %*{"output": "all", "power": "on"})
  posed.applied = some(pose)
  posed.refreshState(now, force = true)

proc setRotation(posed: var Posed, output: string, rotation: int) =
  posed.wc.act("set_rotation", %*{"output": output, "rotation": rotation})
  posed.degrees[output] = rotation

proc updateRotation(posed: var Posed, lit: seq[string], now: float) =
  if lit.len == 0:
    return
  let name = posed.postureLabel()
  if posed.state{"ambient"}.getBool() or name == "closed" or name.startsWith("peek"):
    for output in [posed.left, posed.right]:
      if posed.degrees.getOrDefault(output) != 0:
        try:
          posed.setRotation(output, 0)
          log("rotation 0 on " & output & " (closed / peek)")
        except CatchableError as error:
          log("rotation reset: " & error.msg)
    return
  let statePose = posed.state{"pose"}.getStr()
  let pose = if statePose.len > 0: statePose else: "dual"
  let source = rotationSource(pose, posed.observations.acc)
  if source.isNone:
    return
  let output = source.get()
  let acc = posed.observations.acc.getOrDefault(output)
  let current = if output in posed.degrees: some(posed.degrees[output]) else: none(int)
  let want = rotationCandidate(acc, current, posed.config.number("rotation_min_tilt"),
    posed.config.number("rotation_hysteresis_deg"))
  let accepted = posed.rotations.feed(
    if want.isSome: some((pose, want.get())) else: none(RotationChoice), now)
  if accepted.isNone:
    return
  let rotation = accepted.get().degrees
  let targets = if pose.startsWith("single "): @[pose.splitWhitespace()[1]] else: @[posed.left, posed.right]
  log(&"rotation {rotation} from {output} (tilt {tilt(acc.get()):.2f})")
  for target in targets:
    if target notin posed.degrees or posed.degrees[target] != rotation:
      try:
        posed.setRotation(target, rotation)
      except CatchableError as error:
        log("rotation " & target & ": " & error.msg)

proc renderReading(value: Option[float]): string =
  if value.isSome: formatFloat(value.get(), ffDecimal, 0).strip(chars = {'.'}) else: "-"

proc monitor(posed: var Posed, now: float) =
  if now - posed.lastMonitor < 1.0:
    return
  posed.lastMonitor = now
  let estimate = renderReading(posed.hingeEstimate())
  let sensorAngle = renderReading(posed.observations.angle)
  let kind = posed.hinge.current.get("None")
  var summary = &"monitor: hinge {estimate} sensor {sensorAngle} class {kind}"
  for output in [posed.left, posed.right]:
    let acc = posed.observations.acc.getOrDefault(output)
    if acc.isSome:
      let (x, y, z) = acc.get()
      let rotation = rotationCandidate(acc, none(int))
      let candidate = if rotation.isSome: $rotation.get() else: "None"
      summary.add(&" | {output} ({x:5.2f} {y:5.2f} {z:5.2f}) tilt {tilt(acc.get()):.2f} rot {candidate}")
    else:
      summary.add(" | " & output & " - tilt - rot None")
  let halls = if posed.observations.hall.len > 0: $posed.observations.hall else: "-"
  let posture = if posed.observations.posture.len > 0: posed.observations.posture else: "None"
  let want = posed.sensorPose().get("None")
  log(summary & &" | halls {halls} | posture {posture} | would pose {want}")

proc tick(posed: var Posed, now: float) =
  if not posed.args.fake and posed.observations.posture.len > 0:
    let posture = posed.observations.posture
    let wake = posed.config["wake_sensors_when"] != "closed" or
      posture == "closed" or posture.startsWith("peek")
    posed.sensors.setWakeDelivery(wake, posed.wakeTypes)
  posed.wc.refresh(now)
  if freshSession(posed.generation, posed.wc.generation):
    posed.forwarded = ""
    posed.applied = none(string)
    posed.degrees.clear()
    posed.rotations = initDebounce[RotationChoice](posed.config.number("rotation_settle_ms") / 1000.0)
    posed.state = nil
    log("duo-wc restarted: sending the state again")
  posed.refreshState(now)
  posed.forwardPosture()
  posed.updateTouch(litPanels(posed.state))
  let autoPose = posed.config.enabled("auto_pose")
  if posed.source.len > 0 and (autoPose or posed.config["closed_action"] == "blank"):
    var want = posed.sensorPose()
    if not autoPose and want != some("blank"):
      let current = posed.state{"pose"}.getStr()
      want = if current.len > 0: some(current) else: none(string)
    let next = posed.poses.feed(want, now)
    if next.isSome:
      posed.wanted = next
      let hinge = renderReading(posed.hingeEstimate())
      log("sensors say: " & next.get() & " (source " & posed.source &
        ", posture " & posed.observations.posture & ", hinge " & hinge & ")")
      try:
        posed.applyPose(next.get(), now)
      except CatchableError as error:
        log("pose: " & error.msg)
    elif posed.wanted.isSome and posed.wanted != some("blank") and posed.state != nil and
        not posed.state{"blanked"}.getBool() and posed.applied != posed.wanted:
      try:
        posed.applyPose(posed.wanted.get(), now)
      except CatchableError as error:
        log("pose: " & error.msg)
  let lit = litPanels(posed.state)
  let autoRotate = posed.config.enabled("auto_rotate")
  if not posed.args.fake:
    let needRotation = autoRotate and lit.len > 0
    let needPose = autoPose and posed.source == "accel" and (lit.len > 0 or posed.applied == some("blank"))
    let stream = posed.sensors.haveAccels() and (needRotation or needPose or posed.args.monitor)
    posed.sensors.setStreaming(posed.observations, stream, float32(posed.config.number("accel_rate")),
      uint64(max(0.0, posed.config.number("accel_batch_ms") * 1000.0)))
  if (posed.args.fake or posed.sensors.streaming) and autoRotate:
    posed.updateRotation(lit, now)
  if posed.args.monitor:
    posed.monitor(now)

proc readFake(input: var FakeInput, posed: var Posed) =
  if input.eofAt.isSome:
    sleep(200)
    return
  var descriptor = TPollfd(fd: STDIN_FILENO, events: POLLIN)
  let available = poll(addr descriptor, Tnfds(1), 200)
  if available == 0:
    return
  if available < 0:
    if osLastError() != OSErrorCode(EINTR):
      raiseOSError(osLastError())
    return
  var data = newString(4096)
  let count = posix.read(STDIN_FILENO, addr data[0], data.len)
  if count < 0:
    if osLastError() != OSErrorCode(EINTR):
      raiseOSError(osLastError())
    return
  if count == 0:
    input.eofAt = some(clock())
    return
  input.pending.add(data[0 ..< count])
  var first = 0
  while true:
    let ending = input.pending.find('\n', first)
    if ending < 0:
      break
    let note = posed.observations.fakeLine(input.pending[first ..< ending], posed.outputs)
    if note.len > 0:
      log(note)
    first = ending + 1
  input.pending = input.pending[first ..< input.pending.len]

proc run(posed: var Posed, incompleteSince: var Option[float]) =
  defer:
    posed.sensors.close()
    posed.wc.close()
  posed.refreshState(clock(), force = true)
  let requested = posed.config["pose_source"]
  if posed.args.fake:
    posed.source = if requested == "auto": "posture" else: requested
    log("fake sensors from stdin (pose from " & posed.source & ")")
  else:
    posed.source = posed.sensors.open(requested, posed.left, posed.right,
      parseBiggestInt(posed.config["accel_left"]), posed.wakeTypes,
      incompleteSince.isSome and clock() - incompleteSince.get() >= 180.0)
    incompleteSince = none(float)
  let activity = if posed.wc.dryRun: "dry run (enabled = off)" else: "ACTING"
  log("duo-posed: " & activity & ", pose from " & posed.source &
    ", auto_pose " & posed.config["auto_pose"] & ", auto_rotate " & posed.config["auto_rotate"])
  var input: FakeInput
  while stopRequested == 0 and reloadRequested == 0:
    if posed.args.fake:
      input.readFake(posed)
      if input.eofAt.isSome and clock() - input.eofAt.get() > 2.0:
        return
    else:
      posed.sensors.readEvents(posed.observations, posed.args.debug)
    posed.tick(clock())

proc pause(seconds: float) =
  let retry = clock() + seconds
  while stopRequested == 0 and reloadRequested == 0 and clock() < retry:
    sleep(200)

proc runPosed*(argv: openArray[string]): int =
  var args: Arguments
  try:
    args = parseArguments(argv)
  except ValueError as error:
    stderr.writeLine("duo-posed: ", error.msg)
    stderr.writeLine(Help)
    return 2
  if args.help:
    echo Help
    return
  for signal in [SIGTERM, SIGINT, SIGHUP]:
    discard posix.signal(signal, signalReceived)
  var cfg = configuration(args.configPath)
  var incompleteSince = none(float)
  var backoff = 2.0
  while stopRequested == 0:
    if reloadRequested != 0:
      reloadRequested = 0
      cfg = configuration(args.configPath)
      log("configuration read again (SIGHUP)")
    let started = clock()
    try:
      var posed = initPosed(cfg, args)
      posed.run(incompleteSince)
      if reloadRequested == 0:
        return
    except SensorsNotYet as error:
      if incompleteSince.isNone:
        incompleteSince = some(clock())
        log("SSC: " & error.msg & "; asking again every 5 s")
      pause(5.0)
    except SscError, OSError, IOError:
      if args.fake:
        raise
      if clock() - started > 60:
        backoff = 2.0
        incompleteSince = none(float)
      log(getCurrentExceptionMsg() & "; again in " & $int(backoff) & " s")
      pause(backoff)
      backoff = min(backoff * 2.0, 60.0)
