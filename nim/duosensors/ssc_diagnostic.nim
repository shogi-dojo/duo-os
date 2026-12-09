# SPDX-License-Identifier: GPL-3.0-or-later
## The list, watch, and readiness commands for the Qualcomm Sensor Core.
import std/[algorithm, math, monotimes, options, os, posix, strformat, strutils, tables]
import ./[protobuf, ssc]

const
  Help = """Inspect the Surface Duo 2's sensors on the SLPI.

Usage:
  duo2-ssc list [-v | --verbose] [TYPE ...]
  duo2-ssc watch [-r HZ | --rate HZ] [-t SECS | --time SECS] TYPE[:N] ...
  duo2-ssc wait [-t SECS | --time SECS] TYPE ...
  duo2-ssc registry GROUP ...

list prints sensors and attributes. watch enables the selected sensors, with
an optional zero-based index per type. wait polls for all requested types."""
  DefaultTypes = ["accel", "gyro", "mag", "ambient_light", "proximity", "hall",
    "hinge_angle", "posture", "device_orient", "sensor_temperature", "gravity",
    "pressure", "sar_posture", "fold", "flip", "device_state", "display_state", "facing"]

type
  Command* = enum showHelp, listSensors, watchSensors, waitSensors, readRegistry
  Arguments* = object
    command*: Command
    verbose*: bool
    seconds*, rate*: float
    types*: seq[string]
  SensorSelection* = tuple[dataType: string, index: Option[int]]
  CliError = object of CatchableError

var interrupted {.volatile.}: cint

proc interrupt(_: cint) {.noconv.} =
  interrupted = 1

proc clock(): float = float(getMonoTime().ticks) / 1_000_000_000.0

proc numeric(value, flag: string): float =
  try:
    result = parseFloat(value)
    if classify(result) notin {fcNan, fcInf, fcNegInf}:
      return
  except ValueError:
    discard
  raise newException(ValueError, flag & " needs a finite number")

proc parseArguments*(args: openArray[string]): Arguments =
  if args.len == 0:
    raise newException(ValueError, "a command is required")
  case args[0]
  of "-h", "--help":
    return
  of "list":
    result.command = listSensors
  of "watch":
    result.command = watchSensors
    result.rate = 5.0
  of "wait":
    result.command = waitSensors
    result.seconds = 60.0
  of "registry":
    result.command = readRegistry
  else:
    raise newException(ValueError, "unknown command " & args[0])

  var index = 1
  while index < args.len:
    let argument = args[index]
    inc index
    if argument == "--":
      result.types.add(args[index ..< args.len])
      break
    if argument in ["-h", "--help"]:
      return default(Arguments)
    var parts = argument.split('=', 1)
    var flag = parts[0]
    if flag.len > 2 and flag[0] == '-' and flag[1] in {'r', 't'}:
      parts = @[flag[0 .. 1], argument[2 .. ^1]]
      flag = parts[0]
    case flag
    of "-v", "--verbose":
      if result.command != listSensors or parts.len > 1:
        raise newException(ValueError, "unsupported option " & argument)
      result.verbose = true
    of "-r", "--rate", "-t", "--time":
      let isRate = flag in ["-r", "--rate"]
      if result.command notin [watchSensors, waitSensors] or (isRate and result.command != watchSensors):
        raise newException(ValueError, "unsupported option " & argument)
      if parts.len == 1:
        if index >= args.len:
          raise newException(ValueError, flag & " needs a value")
        parts.add(args[index])
        inc index
      let value = numeric(parts[1], flag)
      if isRate:
        if abs(value) > 3.4028234663852886e38:
          raise newException(ValueError, flag & " is outside the sensor rate range")
        result.rate = value
      else:
        result.seconds = value
    else:
      if argument.startsWith("-") and argument != "-":
        raise newException(ValueError, "unknown option " & argument)
      result.types.add(argument)
  if result.command != listSensors and result.types.len == 0:
    let subject = if result.command == readRegistry: "registry group" else: "sensor type"
    raise newException(ValueError, "at least one " & subject & " is required")

proc parseSelection*(spec: string): SensorSelection =
  let parts = spec.split(':', 1)
  result.dataType = parts[0]
  if result.dataType.len == 0:
    raise newException(ValueError, "sensor type is empty")
  if parts.len > 1 and parts[1].len > 0:
    result.index = some(parseInt(parts[1]))

proc tupleIndex*(requested, count: int): int =
  result = if requested < 0: count + requested else: requested
  if result < 0 or result >= count:
    raise newException(CliError, "sensor index " & $requested & " is outside the available range")

proc repr(value: AttributeValue, quoted = false): string

proc repr(values: seq[AttributeValue]): string =
  var parts: seq[string]
  for value in values:
    parts.add(repr(value, quoted = true))
  "[" & parts.join(", ") & "]"

proc repr(value: AttributeValue, quoted = false): string =
  case value.kind
  of attrArray:
    repr(value.items)
  of attrText:
    if quoted:
      "'" & value.text.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n")
        .replace("\r", "\\r").replace("\t", "\\t") & "'"
    else:
      value.text
  of attrReal:
    $value.real
  of attrInteger:
    $value.integer
  of attrBool:
    if value.boolean: "True" else: "False"

proc attributeText(sensor: Sensor, number: int): string =
  let value = sensor.attribute(number)
  if value.isSome: repr(value.get()) else: "None"

proc enumText(sensor: Sensor, number: int, names: openArray[string], fallback: string): string =
  let value = sensor.attribute(number)
  if value.isSome and value.get().kind == attrInteger and value.get().integer in 0 .. names.high:
    return names[int(value.get().integer)]
  fallback

proc describe*(sensor: Sensor): string =
  let stream = enumText(sensor, AttrStreamType, ["streaming", "on-change", "single"], "?")
  let rigid = enumText(sensor, AttrRigidBody, ["display", "keyboard", "external"],
    attributeText(sensor, AttrRigidBody))
  let rates = if AttrRates in sensor.attrs: repr(sensor.attrs[AttrRates]) else: "None"
  &"{sensor.name()} ({sensor.textAttribute(AttrType)}, {stream}, vendor {attributeText(sensor, AttrVendor)}, " &
    &"hw_id {attributeText(sensor, AttrHardwareId)}, rigid body {rigid}, " &
    &"available {attributeText(sensor, AttrAvailable)}, rates {rates})"

proc describeEvent*(event: SensorEvent, dataType = ""): string =
  case event.id
  of MsgStdSensorEvent:
    let (data, status) = stdEvent(event.payload)
    var parts: seq[string]
    var any = false
    for value in data:
      parts.add(&"{value:.3f}")
      any = any or value != 0
    result = "data " & parts.join(" ") & " status " & $status
    if dataType == "posture" and any and data[0] >= -1000 and data[0] <= 1000:
      let previous = floor(data[0])
      let remainder = data[0] - previous
      let posture = int(previous) +
        ord(remainder > 0.5 or (remainder == 0.5 and int(previous) mod 2 != 0))
      result.add(&" = posture {posture} ({postureName(posture)})")
  of MsgPostureEvent:
    let posture = stateEvent(event.payload)
    result = &"posture {posture} ({postureName(posture)})"
  of MsgHallEvent:
    let (near, status) = hallEvent(event.payload)
    result = "hall " & (if near != 0: "near" else: "far") & " status " & $status
  of MsgDeviceOrientEvent:
    result = "device orientation " & $stateEvent(event.payload)
  of MsgPhysicalConfigEvent:
    let rates = decode(event.payload).floatsAt(1)
    var parts: seq[string]
    for rate in rates:
      parts.add($rate)
    result = "physical config: rate " & (if parts.len > 0: "[" & parts.join(", ") & "]" else: "-")
  of MsgErrorEvent:
    let message = decode(event.payload)
    result = "error " & $message.numberAt(1)
  of MsgAttrEvent:
    result = "attributes"
  else:
    result = "msg " & $event.id & ": " & event.payload.toHex().toLowerAscii()

proc list(client: Client, args: Arguments) =
  let types = if args.types.len > 0: args.types else: @DefaultTypes
  for dataType in types:
    try:
      let found = client.sensors(dataType)
      if found.len == 0:
        echo alignLeft(dataType, 18), " -"
      for index, sensor in found:
        echo alignLeft(dataType, 18), " [", index, "] ", sensor.describe()
        if args.verbose:
          var numbers: seq[int]
          for id in sensor.attrs.keys:
            numbers.add(id)
          numbers.sort()
          for id in numbers:
            echo repeat(' ', 23), "attr ", id, " = ", repr(sensor.attrs[id])
    except SscError as error:
      echo alignLeft(dataType, 18), " error: ", error.msg

proc watch(client: Client, args: Arguments) =
  var selected: seq[Sensor]
  for text in args.types:
    let (dataType, index) = parseSelection(text)
    let options = client.sensors(dataType)
    if options.len == 0:
      raise newException(CliError, "no " & dataType & " sensor")
    if index.isSome:
      selected.add(options[tupleIndex(index.get(), options.len)])
    else:
      selected.add(options)
  var enabled: seq[Sensor]
  defer:
    for sensor in enabled:
      try:
        client.disable(sensor)
      except CatchableError:
        discard

  var bySuid: Table[Suid, Sensor]
  for sensor in selected:
    if interrupted != 0:
      return
    let rate = if args.rate == 0: 10.0 else: args.rate
    client.enable(sensor, rateHz = float32(rate))
    enabled.add(sensor)
    bySuid[sensor.suid] = sensor
    echo "enabled ", sensor.describe()
    stdout.flushFile()

  let start = clock()
  while interrupted == 0 and (args.seconds <= 0 or clock() - start < args.seconds):
    for event in client.events(500):
      var name = "unknown sensor"
      var dataType = ""
      if event.suid in bySuid:
        let sensor = bySuid[event.suid]
        name = sensor.name() & "/hw" & attributeText(sensor, AttrHardwareId)
        dataType = sensor.textAttribute(AttrType)
      try:
        echo &"{clock() - start:8.3f} {name:<28} {describeEvent(event, dataType)}"
        stdout.flushFile()
      except ValueError as error:
        stderr.writeLine("duo2-ssc: ", error.msg)

proc waitForSensors(args: Arguments): int =
  let start = clock()
  var missing = args.types
  while interrupted == 0:
    try:
      let client = openClient(5000)
      defer: client.close()
      var stillMissing: seq[string]
      for dataType in missing:
        if client.lookup(dataType, eventTimeoutMs = 3000).len == 0:
          stillMissing.add(dataType)
      missing = move(stillMissing)
    except SscError, OSError, ValueError:
      discard
    if missing.len == 0:
      echo &"SSC sensors present after {clock() - start:.1f} s: ", args.types.join(" ")
      return 0
    if clock() - start >= args.seconds:
      let seconds = formatFloat(args.seconds, ffDecimal, 0).strip(leading = false, chars = {'.'})
      echo "SSC sensors still missing after ", seconds, " s: ", missing.join(" ")
      return 1
    sleep(1000)
  return 1

proc registryLines*(data: Message, depth = 0): seq[string] =
  if depth > 24:
    raise newException(ValueError, "SSC registry nesting is too deep")
  let indent = repeat(' ', (depth + 1) * 2)
  for item in data.nested(3):
    let name = item.bytesAt(1).strip(chars = {'\0'}, leading = false)
    var handled = false
    for field in item:
      if field.number == 10 and field.kind == lengthDelimited:
        result.add(indent & name & ":")
        result.add(registryLines(decode(field.data), depth + 1))
        handled = true
        break
    if handled:
      continue
    for field in item:
      case field.number
      of 11:
        if field.kind == lengthDelimited:
          let value = field.data.strip(chars = {'\0'}, leading = false)
          result.add(indent & name & " = " & repr(AttributeValue(kind: attrText, text: value), quoted = true))
          handled = true
      of 12:
        let values = item.floatsAt(12)
        if values.len > 0:
          result.add(indent & name & " = " & formatFloat(values[0], ffDefault, 6))
          handled = true
      of 13:
        if field.kind != lengthDelimited:
          result.add(indent & name & " = " & $cast[int64](field.word))
          handled = true
      else:
        discard
      if handled:
        break
    if not handled:
      result.add(indent & name & " = ?")

proc registry(client: Client, groups: openArray[string]) =
  const readRequest = 512'u32
  const readEvent = 514'u32
  let sensors = client.sensors("registry")
  if sensors.len == 0:
    raise newException(CliError, "no registry sensor")
  for group in groups:
    if interrupted != 0:
      break
    var query: string
    query.addBytes(1, group)
    discard client.request(sensors[0].suid, readRequest, query)
    let endTime = clock() + 4.0
    var got = false
    while clock() < endTime and not got and interrupted == 0:
      for event in client.events(500):
        if event.suid == sensors[0].suid and event.id == readEvent:
          let reply = decode(event.payload)
          let name = reply.bytesAt(1).strip(chars = {'\0'}, leading = false)
          if name.len > 0 and name != group:
            continue
          echo group, ":"
          for line in registryLines(decode(reply.bytesAt(2))):
            echo line
          got = true
          break
    if not got and interrupted == 0:
      echo group, ": no answer"

proc runDiagnostic*(argv: openArray[string]): int =
  var args: Arguments
  try:
    args = parseArguments(argv)
  except ValueError as error:
    stderr.writeLine("duo2-ssc: ", error.msg)
    stderr.writeLine(Help)
    return 2
  if args.command == showHelp:
    echo Help
    return 0
  discard signal(SIGINT, interrupt)
  discard signal(SIGTERM, interrupt)
  if args.command == waitSensors:
    return waitForSensors(args)
  let client = openClient()
  defer: client.close()
  case args.command
  of listSensors:
    client.list(args)
  of watchSensors:
    client.watch(args)
  of readRegistry:
    client.registry(args.types)
  else:
    discard
