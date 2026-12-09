# SPDX-License-Identifier: GPL-3.0-or-later
## QRTR service discovery and the Qualcomm Sensor Core request and event formats.
import std/[options, strutils, tables]
import ./protobuf

const
  QrtrControlPort* = 0xffff_fffe'u32
  QrtrNewServer* = 4'u32
  QrtrDelServer* = 5'u32
  QrtrNewLookup = 10'u32
  SscService* = 400'u32
  QmiRequest = 0x00
  QmiResponse = 0x02
  QmiIndication = 0x04
  QmiSscControl = 0x20
  QmiSscReportSmall = 0x21
  QmiSscReportLarge = 0x22

  MsgAttrReq* = 1'u32
  MsgAttrEvent* = 128'u32
  MsgErrorEvent* = 130'u32
  MsgSuidReq* = 512'u32
  MsgSuidEvent* = 768'u32
  MsgStdSensorConfig* = 513'u32
  MsgStdOnChangeConfig* = 514'u32
  MsgPhysicalConfigEvent* = 768'u32
  MsgStdSensorEvent* = 1025'u32
  MsgClientDisable* = 10'u32
  MsgHallEvent* = 770'u32
  MsgDeviceOrientEvent* = 776'u32
  MsgPostureEvent* = 7788'u32
  AttrName* = 0
  AttrVendor* = 1
  AttrType* = 2
  AttrAvailable* = 3
  AttrRates* = 6
  AttrStreamType* = 16
  AttrHardwareId* = 18
  AttrRigidBody* = 19
  AttrPlacement* = 20
  AttrPhysical* = 21
  PostureNames = ["closed", "peek_right", "peek_left", "read", "compose", "open_dpm",
    "open_dlm", "brochure_right", "tent_right", "flip_p_right", "flip_l_right",
    "flip_p_left", "flip_l_left", "brochure_left", "tent_left", "ramp_right", "ramp_left"]

type
  Suid* = tuple[low, high: uint64]
  Endpoint* = tuple[node, port: uint32]
  ServerAnnouncement* = tuple[command, service: uint32, endpoint: Endpoint]
  SensorEvent* = object
    suid*: Suid
    id*: uint32
    timestamp*: uint64
    payload*: string
  PacketKind* = enum otherPacket, controlReply, sensorReport
  Packet* = object
    kind*: PacketKind
    transaction*, code*, error*: uint16
    clientId*: uint32
    events*: seq[SensorEvent]
  AttributeKind* = enum attrArray, attrText, attrReal, attrInteger, attrBool
  AttributeValue* = object
    case kind*: AttributeKind
    of attrArray: items*: seq[AttributeValue]
    of attrText: text*: string
    of attrReal: real*: float32
    of attrInteger: integer*: int64
    of attrBool: boolean*: bool
  Attributes* = Table[int, seq[AttributeValue]]

const LookupSuid*: Suid = (0xabab_abab_abab_abab'u64, 0xabab_abab_abab_abab'u64)

proc lookupPacket*(): string =
  for word in [QrtrNewLookup, SscService, 0'u32, 0'u32, 0'u32]:
    result.appendLe(word, 4)

proc serverAnnouncement*(data: string): ServerAnnouncement =
  var cursor = 0
  result.command = uint32(readLe(data, cursor, 4))
  result.service = uint32(readLe(data, cursor, 4))
  discard readLe(data, cursor, 4) # service instance
  result.endpoint.node = uint32(readLe(data, cursor, 4))
  result.endpoint.port = uint32(readLe(data, cursor, 4))

proc clientRequest*(suid: Suid, id: uint32, payload = "",
                    batchPeriod = none(uint64), passive = false, wakeup = false): string =
  var address, suspend, request: string
  address.addFixed64(1, suid.low)
  address.addFixed64(2, suid.high)
  suspend.addVarint(1, 1) # applications processor
  suspend.addVarint(2, uint64(ord(not wakeup)))
  if batchPeriod.isSome:
    var batch: string
    batch.addVarint(1, batchPeriod.get())
    request.addBytes(1, batch)
  if payload.len > 0:
    request.addBytes(2, payload)
  if passive:
    request.addVarint(3, 1)
  result.addBytes(1, address)
  result.addFixed32(2, id)
  result.addBytes(3, suspend)
  result.addBytes(4, request)

proc frameControl*(transaction: uint16, request: string): string =
  if request.len > int(high(uint16)) - 9:
    raise newException(ValueError, "SSC control request is too large")
  result.add(char(QmiRequest))
  result.appendLe(transaction, 2)
  result.appendLe(QmiSscControl, 2)
  result.appendLe(uint64(request.len + 9), 2)
  result.add('\x01')
  result.appendLe(uint64(request.len + 2), 2)
  result.appendLe(uint64(request.len), 2)
  result.add(request)
  result.add("\x10\x01\x00\x01") # request large reports

proc decodeSuid(message: Message): Suid =
  (message.fixed64At(1), message.fixed64At(2))

proc eventReport(data: string): seq[SensorEvent] =
  var cursor = 0
  let length = int(readLe(data, cursor, 2))
  if length > data.len - cursor:
    raise newException(ValueError, "truncated SSC event report")
  let message = decode(data[cursor ..< cursor + length])
  let suid = decodeSuid(decode(message.bytesAt(1)))
  for event in message.nested(2):
    result.add(SensorEvent(suid: suid, id: uint32(event.numberAt(1)),
      timestamp: event.fixed64At(2), payload: event.bytesAt(3)))

proc decodePacket*(data: string): Packet =
  if data.len < 7:
    return
  var cursor = 0
  let flags = readLe(data, cursor, 1)
  result.transaction = uint16(readLe(data, cursor, 2))
  let id = readLe(data, cursor, 2)
  let length = int(readLe(data, cursor, 2))
  if flags == QmiResponse and id == QmiSscControl:
    result.kind = controlReply
  elif flags == QmiIndication and id in [uint64(QmiSscReportSmall), uint64(QmiSscReportLarge)]:
    result.kind = sensorReport
  else:
    return
  if length > data.len - cursor:
    raise newException(ValueError, "truncated QMI packet")
  let limit = cursor + length
  while cursor < limit:
    if limit - cursor < 3:
      raise newException(ValueError, "truncated QMI TLV header")
    let tag = readLe(data, cursor, 1)
    let size = int(readLe(data, cursor, 2))
    if size > limit - cursor:
      raise newException(ValueError, "truncated QMI TLV payload")
    let next = cursor + size
    if result.kind == sensorReport and tag == 0x02:
      result.events = eventReport(data[cursor ..< next])
    elif result.kind == controlReply:
      case tag
      of 0x02:
        if size < 4:
          raise newException(ValueError, "truncated QMI result")
        result.code = uint16(readLe(data, cursor, 2))
        result.error = uint16(readLe(data, cursor, 2))
      of 0x11:
        if size == 4:
          result.clientId = uint32(readLe(data, cursor, 4))
      else:
        discard
    cursor = next

proc lookupPayload*(dataType: string): string =
  result.addBytes(1, dataType)
  result.addVarint(2, 0)
  result.addVarint(3, 0)

proc decodeLookup*(payload: string): tuple[dataType: string, suids: seq[Suid]] =
  let data = decode(payload)
  result.dataType = data.bytesAt(1).strip(chars = {'\0'}, leading = false)
  for suid in data.nested(2):
    result.suids.add(decodeSuid(suid))

proc decodeValues(message: Message, depth = 0): seq[AttributeValue] =
  if depth > 24:
    raise newException(ValueError, "SSC attribute nesting is too deep")
  for item in message.nested(1):
    # The value is a oneof. The legacy reader uses the first recognized type.
    for number in 1 .. 5:
      var found = false
      for field in item:
        if field.number != number:
          continue
        case number
        of 1:
          if field.kind == lengthDelimited:
            result.add(AttributeValue(kind: attrArray,
              items: decodeValues(decode(field.data), depth + 1)))
            found = true
        of 2:
          if field.kind == lengthDelimited:
            result.add(AttributeValue(kind: attrText,
              text: field.data.strip(chars = {'\0'}, leading = false)))
            found = true
        of 3:
          let values = item.floatsAt(number)
          if values.len > 0:
            result.add(AttributeValue(kind: attrReal, real: values[0]))
            found = true
        of 4, 5:
          if field.kind != lengthDelimited:
            if number == 4:
              result.add(AttributeValue(kind: attrInteger, integer: cast[int64](field.word)))
            else:
              result.add(AttributeValue(kind: attrBool, boolean: field.word != 0))
            found = true
        else:
          discard
        if found:
          break
      if found:
        break

proc decodeAttributes*(payload: string): Attributes =
  for attribute in decode(payload).nested(1):
    let id = int(cast[int64](attribute.numberAt(1)))
    result[id] = decodeValues(decode(attribute.bytesAt(2)))

proc stdEvent*(payload: string): tuple[data: seq[float32], status: int] =
  let message = decode(payload)
  (message.floatsAt(1), int(message.numberAt(2)))

proc stateEvent*(payload: string): int =
  int(cast[int64](decode(payload).numberAt(1, high(uint64))))

proc hallEvent*(payload: string): tuple[near, status: int] =
  let message = decode(payload)
  (int(message.numberAt(1)), int(message.numberAt(2)))

proc postureName*(value: int, fallback = "?"): string =
  case value
  of -1: "unknown"
  of 0 .. 16: PostureNames[value]
  of 99: "undetermined"
  else: fallback
