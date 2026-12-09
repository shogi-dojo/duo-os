# SPDX-License-Identifier: GPL-3.0-or-later
## Fold, rotation, and touch decisions shared by the posture daemon and tests.
import std/[algorithm, json, math, options, strutils, tables]

{.localPassC: "-ffp-contract=off".}

const
  Gravity* = 9.80665
  TouchHingeStep* = 1.0
  Rotations = [(0, 0.0), (90, -90.0), (180, 180.0), (270, 90.0)]
  DefaultBands = [("closed", 0.0, 12.0), ("peek", 12.0, 40.0), ("open", 40.0, 215.0),
                  ("convex", 215.0, 330.0), ("flipped", 330.0, 361.0)]
  PosturePoses* = [
    ("closed", "blank"), ("peek_right", ""), ("peek_left", ""),
    ("read", "dual"), ("compose", "dual"), ("open_dpm", "dual"), ("open_dlm", "dual"),
    ("brochure_right", "single active"), ("brochure_left", "single active"),
    ("tent_right", "single active"), ("tent_left", "single active"),
    ("flip_p_right", "single right"), ("flip_l_right", "single right"),
    ("flip_p_left", "single left"), ("flip_l_left", "single left"),
    ("ramp_right", "single right"), ("ramp_left", "single left"),
    ("unknown", ""), ("undetermined", "")]

type
  # x points right, y to the top, and z out of the panel's face.
  Accel* = tuple[x, y, z: float]
  Accels* = Table[string, Option[Accel]]
  HingeBand* = tuple[name: string, low, high: float]
  HingeClassifier* = object
    margin: float
    bands: seq[HingeBand]
    current*: Option[string]
  Debounce*[T] = object
    settle: float
    value*, pending: Option[T]
    since: float
  Smooth* = object
    value*: Option[Accel]
  TouchPose* = object
    display*, hand*: Option[string]
    hinge*: Option[float]
    rotation*: Option[int]

proc wrap(angle: float): float =
  let turn = angle mod 360.0
  if turn < 0.0: turn + 360.0 else: turn

proc angleDistance(a, b: float): float =
  abs(wrap(a - b + 180.0) - 180.0)

proc tilt*(acc: Accel): float =
  let inPlane = acc.x * acc.x + acc.y * acc.y
  let magnitude = sqrt(inPlane + acc.z * acc.z)
  if magnitude < 0.3 * Gravity:
    return 0.0
  sqrt(inPlane) / magnitude

proc rotationCandidate*(acc: Option[Accel], current: Option[int],
                        minTilt = 0.45, hysteresis = 15.0): Option[int] =
  if acc.isNone or tilt(acc.get()) < minTilt:
    return none(int)
  let value = acc.get()
  let angle = radToDeg(arctan2(value.x, value.y))
  var best = 0
  var distance = 360.0
  for (rotation, centre) in Rotations:
    let candidate = angleDistance(angle, centre)
    if candidate < distance:
      best = rotation
      distance = candidate
  if current.isNone or current.get() == best or distance <= 45.0 - hysteresis:
    return some(best)
  current

proc initDebounce*[T](settle: float): Debounce[T] =
  Debounce[T](settle: settle)

proc feed*[T](filter: var Debounce[T], value: Option[T], now: float): Option[T] =
  if value.isNone or value == filter.value:
    filter.pending = none(T)
    return
  if value != filter.pending:
    filter.pending = value
    filter.since = now
  if now - filter.since >= filter.settle:
    filter.value = value
    filter.pending = none(T)
    return value

proc initHinge*(margin = 6.0, bands: openArray[HingeBand] = []): HingeClassifier =
  HingeClassifier(margin: margin, bands: if bands.len > 0: @bands else: @DefaultBands)

proc classify*(hinge: var HingeClassifier, angle: Option[float]): Option[string] =
  if angle.isNone:
    return hinge.current
  let degrees = angle.get()
  if hinge.current.isSome:
    for band in hinge.bands:
      if band.name == hinge.current.get() and
          band.low - hinge.margin <= degrees and degrees < band.high + hinge.margin:
        return hinge.current
  for band in hinge.bands:
    if band.low <= degrees and degrees < band.high:
      hinge.current = some(band.name)
      break
  hinge.current

proc poseFromPosture*(posture: string, outputs: Table[string, string],
                      overrides: Table[string, string] = default(Table[string, string])): Option[string] =
  var pose = ""
  if posture in overrides:
    pose = overrides[posture]
  else:
    for (name, value) in PosturePoses:
      if name == posture:
        pose = value
        break
  if pose.len == 0 or pose == "keep":
    return none(string)
  if pose.startsWith("single "):
    let parts = pose.splitWhitespace()
    if parts.len < 2:
      return none(string)
    let side = parts[1]
    if side == "active" and outputs.getOrDefault("active").len == 0:
      return none(string)
    return some("single " & outputs.getOrDefault(side, side))
  some(pose)

proc poseFromHinge*(hinge: Option[string], front: string): Option[string] =
  case hinge.get("")
  of "closed":
    some("blank")
  of "open":
    some("dual")
  of "convex", "flipped":
    if front.len > 0: some("single " & front) else: none(string)
  else:
    none(string)

proc hingeFromAccels*(left, right: Option[Accel], minProjection = 0.5): Option[float] =
  if left.isNone or right.isNone:
    return none(float)
  let a = left.get()
  let b = right.get()
  for sample in [a, b]:
    if hypot(sample.x, sample.z) < minProjection * Gravity:
      return none(float)
  # With gravity along the hinge there is no usable x-z projection.
  let leftAngle = radToDeg(arctan2(a.x, a.z))
  let rightAngle = radToDeg(arctan2(b.x, b.z))
  let difference = wrap(rightAngle - leftAngle + 180.0) - 180.0
  some(wrap(180.0 - difference))

proc feed*(filter: var Smooth, sample: Accel): Accel =
  if filter.value.isSome:
    let old = filter.value.get()
    result = (old.x + 0.3 * (sample.x - old.x), old.y + 0.3 * (sample.y - old.y),
              old.z + 0.3 * (sample.z - old.z))
  else:
    result = sample
  filter.value = some(result)

proc reset*(filter: var Smooth) =
  filter.value = none(Accel)

proc facingOutput*(accels: Accels, fallback: string): string =
  var
    face: string
    first = -Inf
    second = -Inf
    count = 0
  for output, value in accels:
    if value.isSome:
      inc count
      let up = value.get().z
      if up > first:
        second = first
        first = up
        face = output
      elif up > second:
        second = up
  if count >= 2 and first - second > 0.6 * Gravity: face else: fallback

proc rotationSource*(pose: string, accels: Accels): Option[string] =
  if pose.startsWith("single "):
    let parts = pose.splitWhitespace()
    if parts.len >= 2:
      return some(parts[1])
  var bestTilt = -1.0
  var outputs: seq[string]
  for output in accels.keys:
    outputs.add(output)
  outputs.sort()
  for output in outputs:
    let value = accels[output]
    if value.isSome:
      let candidate = tilt(value.get())
      if candidate > bestTilt:
        bestTilt = candidate
        result = some(output)

proc touchDisplay*(lit: openArray[string], blanked: bool, left, right: string,
                   posture = ""): Option[string] =
  if blanked or lit.len == 0:
    return none(string)
  # Tapping the dark panel of a tent or brochure must still reach duo-wc.
  if posture.startsWith("tent") or posture.startsWith("brochure") or (left in lit and right in lit):
    return some("both")
  if left in lit:
    return some("left")
  if right in lit:
    return some("right")

proc androidRotation*(rotation: Option[int]): Option[int] =
  if rotation.isSome:
    let turn = rotation.get() mod 360
    return some((360 - turn) mod 360)

proc touchPose*(display: Option[string], hinge: Option[float], rotation: Option[int],
                hand: string): TouchPose =
  result.display = display
  if hinge.isSome:
    result.hinge = some(parseFloat(formatFloat(hinge.get(), ffDecimal, 1)))
  result.rotation = androidRotation(rotation)
  if hand in ["left", "right"]:
    result.hand = some(hand)

proc touchPoseText*(pose: TouchPose): string =
  result = "# duo-posed -> duo2-touchd: what Android tells the stock touch HAL\n"
  if pose.display.isSome:
    result.add("display " & pose.display.get() & "\n")
  if pose.hinge.isSome:
    result.add("hinge " & formatFloat(pose.hinge.get(), ffDecimal, 1) & "\n")
  if pose.rotation.isSome:
    result.add("rotation " & $pose.rotation.get() & "\n")
  if pose.hand.isSome:
    result.add("hand " & pose.hand.get() & "\n")

proc touchPoseChanged*(old: Option[TouchPose], next: TouchPose, step = TouchHingeStep): bool =
  if old.isNone:
    return next.display.isSome or next.hinge.isSome or next.rotation.isSome or next.hand.isSome
  let previous = old.get()
  (next.display.isSome and next.display != previous.display) or
    (next.rotation.isSome and next.rotation != previous.rotation) or
    (next.hand.isSome and next.hand != previous.hand) or
    (next.hinge.isSome and
      (previous.hinge.isNone or abs(next.hinge.get() - previous.hinge.get()) >= step))

proc panelOverride*(pose: Option[string], panels: string,
                    outputs: Table[string, string]): Option[string] =
  if pose.isNone or pose.get() == "blank" or panels notin ["left", "right"]:
    return pose
  some("single " & outputs.getOrDefault(panels, panels))

proc freshSession*(seen: var int, generation: int): bool =
  result = generation != seen
  seen = generation

proc streamState*(message: JsonNode): JsonNode =
  if message == nil or message.kind != JObject:
    return nil
  let state = if message.hasKey("event"):
                (if message{"event"}.getStr() == "state": message{"state"} else: nil)
              else:
                message{"ok", "state"}
  if state != nil and state.kind == JObject:
    return state
