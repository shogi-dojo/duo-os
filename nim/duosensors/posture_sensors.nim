# SPDX-License-Identifier: GPL-3.0-or-later
## SSC sensor discovery, subscription lifetime, and wake delivery for duo-posed.
import std/[options, strutils, tables]
import ./[posture_observations, ssc]

type
  SensorsNotYet* = object of CatchableError
  PostureSensors* = object
    client*: Client
    posture, hinge: Option[Sensor]
    halls: seq[Sensor]
    accels: OrderedTable[string, Sensor]
    lookup: Table[Suid, Sensor]
    accelOutputs: Table[Suid, string]
    enabled: OrderedTable[Suid, Sensor]
    streaming*, wakeDelivery: bool

proc log(text: string) =
  echo text
  stdout.flushFile()

proc first(sensors: seq[Sensor]): Option[Sensor] =
  if sensors.len > 0: some(sensors[0]) else: none(Sensor)

proc hardwareId(sensor: Sensor): Option[int64] =
  let value = sensor.attribute(AttrHardwareId)
  if value.isSome and value.get().kind == attrInteger:
    some(value.get().integer)
  else:
    none(int64)

proc enable(inputs: var PostureSensors, sensor: Sensor, rate = 10.0'f32,
            batch = none(uint64), wakeup = false) =
  inputs.client.enable(sensor, rateHz = rate, batchPeriod = batch, wakeup = wakeup)
  inputs.enabled[sensor.suid] = sensor

proc disable(inputs: var PostureSensors, sensor: Sensor) =
  inputs.client.disable(sensor)
  inputs.enabled.del(sensor.suid)

proc close*(inputs: var PostureSensors) =
  if inputs.client == nil:
    return
  for sensor in inputs.enabled.values:
    try:
      inputs.client.disable(sensor)
    except SscError, OSError:
      break
  inputs.client.close()
  inputs.client = nil
  inputs.enabled.clear()

proc open*(inputs: var PostureSensors, requested, left, right: string, leftHw: int64,
           wakeTypes: openArray[string], allowPartial: bool): string =
  inputs.client = openClient()
  try:
    inputs.posture = first(inputs.client.sensors("posture"))
    inputs.hinge = first(inputs.client.sensors("hinge_angle"))
    inputs.halls = inputs.client.sensors("hall")
    var accels: seq[Sensor]
    for sensor in inputs.client.sensors("accel"):
      if sensor.isStreaming():
        accels.add(sensor)
    var missing: seq[string]
    if inputs.posture.isNone: missing.add("posture")
    if inputs.hinge.isNone: missing.add("hinge_angle")
    if accels.len < 2: missing.add("two accelerometers")
    if missing.len > 0:
      if not allowPartial:
        raise newException(SensorsNotYet, "no " & missing.join(", ") & " on the SSC yet (SLPI starting?)")
      log("still no " & missing.join(", ") & " on the SSC: going on without")
    for sensor in accels:
      let output = if sensor.hardwareId() == some(leftHw): left else: right
      if output notin inputs.accels:
        inputs.accels[output] = sensor
        inputs.accelOutputs[sensor.suid] = output
        inputs.lookup[sensor.suid] = sensor

    result = requested
    if requested == "auto":
      result = if inputs.posture.isSome: "posture" elif inputs.hinge.isSome: "hinge" else: "accel"
    if (result == "posture" and inputs.posture.isNone) or (result == "hinge" and inputs.hinge.isNone):
      log("pose source " & result & ": no such sensor on the SSC, using the accelerometers")
      result = "accel"
    if result == "accel" and inputs.accels.len < 2:
      log("fewer than two accelerometers: no automatic pose")
      result = ""
    inputs.wakeDelivery = true
    var onchange: seq[Sensor]
    for sensor in [inputs.posture, inputs.hinge]:
      if sensor.isSome:
        onchange.add(sensor.get())
    onchange.add(inputs.halls)
    for sensor in onchange:
      let wakes = sensor.textAttribute(AttrType) in wakeTypes
      inputs.enable(sensor, wakeup = wakes)
      inputs.lookup[sensor.suid] = sensor
      log("on-change sensor" & (if wakes: " (may wake the phone): " else: ": ") & sensor.name())
    for output, sensor in inputs.accels:
      log("accelerometer behind " & output & ": " & sensor.name())
  except CatchableError:
    inputs.close()
    raise

proc haveAccels*(inputs: PostureSensors): bool = inputs.accels.len > 0

proc setStreaming*(inputs: var PostureSensors, readings: var Readings,
                   desired: bool, rate: float32, batchUs: uint64) =
  if desired == inputs.streaming:
    return
  for output, sensor in inputs.accels:
    if desired:
      inputs.enable(sensor, rate, if batchUs > 0: some(batchUs) else: none(uint64))
    else:
      inputs.disable(sensor)
      readings.stopAccel(output)
  inputs.streaming = desired
  if desired:
    log("accelerometers streaming " & formatFloat(rate, ffDecimal, 0).strip(chars = {'.'}) &
      " Hz, batches of " & $(batchUs div 1000) & " ms")
  else:
    log("accelerometers off")

proc setWakeDelivery*(inputs: var PostureSensors, desired: bool, wakeTypes: openArray[string]) =
  if desired == inputs.wakeDelivery:
    return
  var candidates = inputs.halls
  if inputs.posture.isSome:
    candidates.insert(inputs.posture.get(), 0)
  for sensor in candidates:
    if sensor.textAttribute(AttrType) in wakeTypes:
      try:
        inputs.disable(sensor)
        inputs.enable(sensor, wakeup = desired)
      except SscError, OSError:
        log("wake delivery " & sensor.name() & ": " & getCurrentExceptionMsg())
        return
  inputs.wakeDelivery = desired
  if desired:
    log("wake sensors: sent while asleep (closed: opening wakes the phone)")
  else:
    log("wake sensors: held while asleep (open: closing does not wake it)")

proc readEvents*(inputs: PostureSensors, readings: var Readings, debug: bool) =
  for event in inputs.client.events(500):
    if event.suid notin inputs.lookup:
      continue
    let sensor = inputs.lookup[event.suid]
    case event.id
    of MsgPostureEvent:
      log(readings.setPosture(stateEvent(event.payload)))
    of MsgHallEvent:
      let (near, _) = hallEvent(event.payload)
      let hardware = sensor.hardwareId()
      let key = "hall" & (if hardware.isSome: $hardware.get() else: "None")
      if key notin readings.hall or readings.hall[key] != near:
        log(key & (if near != 0: ": near" else: ": far"))
      readings.hall[key] = near
    of MsgStdSensorEvent:
      let (data, _) = stdEvent(event.payload)
      if inputs.posture.isSome and event.suid == inputs.posture.get().suid:
        let note = readings.postureSample(data)
        if note.len > 0:
          log(note)
      elif inputs.hinge.isSome and event.suid == inputs.hinge.get().suid and data.len > 0:
        for note in readings.hingeSample(float(data[0]), debug):
          log(note)
      elif event.suid in inputs.accelOutputs:
        readings.accelSample(inputs.accelOutputs[event.suid], data)
    else:
      discard
