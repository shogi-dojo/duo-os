# SPDX-License-Identifier: GPL-3.0-or-later
## Readings from the firmware or from duo-vm's line protocol.
import std/[math, options, strformat, strutils, tables]
import ./[posture_policy, ssc_messages]

type Readings* = object
  posture*: string
  angle*: Option[float]
  hall*: Table[string, int]
  acc*: Accels
  held: string
  fromHinge: bool
  filtered: Table[string, Smooth]

proc fakeLine*(readings: var Readings, line: string, outputs: Table[string, string]): string =
  let words = line.splitWhitespace()
  if words.len == 0 or words[0].startsWith("#"):
    return
  try:
    case words[0]
    of "posture":
      if words.len == 2:
        if words[1] != readings.posture:
          result = "posture " & words[1] & " (fake)"
        readings.posture = words[1]
        return
    of "hinge":
      if words.len == 2:
        readings.angle = some(parseFloat(words[1]))
        return
    of "accel":
      if words.len == 5 and words[1] in outputs:
        readings.acc[outputs[words[1]]] =
          some((parseFloat(words[2]), parseFloat(words[3]), parseFloat(words[4])))
        return
    else:
      discard
  except ValueError:
    discard
  result = "fake: not understood: " & line.strip()

proc setPosture*(readings: var Readings, value: int): string =
  readings.posture = postureName(value, "state" & $value)
  readings.fromHinge = false
  "posture " & readings.posture

proc postureSample*(readings: var Readings, data: openArray[float32]): string =
  if data.len == 0 or classify(data[0]) in {fcNan, fcInf, fcNegInf} or abs(data[0]) > 10000:
    return
  var hasValue = false
  for axis in data:
    hasValue = hasValue or axis != 0.0
  if not hasValue:
    return # the firmware can emit a zeroed sample before it has an angle
  let previous = floor(data[0])
  let remainder = data[0] - previous
  let value = int(previous) + ord(remainder > 0.5 or (remainder == 0.5 and int(previous) mod 2 != 0))
  let posture = postureName(value, "state" & $value)
  if readings.angle.isNone and readings.posture.len == 0 and (data.len <= 5 or data[5] == 0):
    readings.held = posture
    return "posture " & posture & " (hinge 0) before any hinge angle: held"
  readings.held = ""
  if posture != readings.posture:
    let hinge = if data.len > 5: data[5] else: -1.0'f32
    result = "posture " & posture & " (hinge " & formatFloat(hinge, ffDecimal, 0).strip(chars = {'.'}) & ")"
  readings.posture = posture
  readings.fromHinge = false

proc hingeSample*(readings: var Readings, angle: float, debug: bool): seq[string] =
  let previous = readings.angle
  readings.angle = some(angle)
  if debug or previous.isNone or abs(previous.get() - angle) >= 10:
    result.add(&"hinge sensor {angle:.1f}")
  let formatted = formatFloat(angle, ffDecimal, 0).strip(chars = {'.'})
  if readings.held.len > 0 and readings.posture.len == 0:
    if angle < 15:
      result.add("posture " & readings.held & " (held, the hinge says " & formatted & ")")
      readings.posture = readings.held
    readings.held = ""
  if readings.posture.len == 0 and angle < 15:
    result.add("posture closed (the posture sensor is silent, the hinge says " & formatted & ")")
    readings.posture = "closed"
    readings.fromHinge = true
  elif readings.fromHinge and readings.posture == "closed" and angle > 30:
    result.add("posture open_dpm (the posture sensor is silent, the hinge says " & formatted & ")")
    readings.posture = "open_dpm"

proc accelSample*(readings: var Readings, output: string, data: openArray[float32]) =
  if data.len >= 3:
    readings.acc[output] = some(readings.filtered.mgetOrPut(output, default(Smooth)).feed(
      (float(data[0]), float(data[1]), float(data[2]))))

proc stopAccel*(readings: var Readings, output: string) =
  readings.acc[output] = none(Accel)
  readings.filtered.del(output)
