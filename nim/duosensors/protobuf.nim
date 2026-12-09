# SPDX-License-Identifier: GPL-3.0-or-later
## The proto2 wire types SSC uses, with bounded decoding for datagrams.
type
  WireKind* = enum variable = 0, fixed64 = 1, lengthDelimited = 2, fixed32 = 5
  Field* = object
    number*: int
    case kind*: WireKind
    of variable, fixed64, fixed32:
      word*: uint64
    of lengthDelimited:
      data*: string
  Message* = seq[Field]

proc appendLe*(output: var string, value: uint64, width: int) =
  for byteIndex in 0 ..< width:
    output.add(char((value shr (8 * byteIndex)) and 0xff))

proc readLe*(data: string, cursor: var int, width: int): uint64 =
  if width > data.len - cursor:
    raise newException(ValueError, "truncated little-endian field")
  for byteIndex in 0 ..< width:
    result = result or (uint64(ord(data[cursor + byteIndex])) shl (8 * byteIndex))
  cursor += width

proc appendVarint(output: var string, value: uint64) =
  var remaining = value
  while remaining >= 0x80:
    output.add(char((remaining and 0x7f) or 0x80))
    remaining = remaining shr 7
  output.add(char(remaining))

proc readVarint(data: string, cursor: var int): uint64 =
  for shift in countup(0, 63, 7):
    if cursor >= data.len:
      raise newException(ValueError, "truncated protobuf varint")
    let next = ord(data[cursor])
    inc cursor
    if shift == 63 and next > 1:
      raise newException(ValueError, "protobuf varint overflows uint64")
    result = result or (uint64(next and 0x7f) shl shift)
    if next < 0x80:
      return

proc appendKey(output: var string, number: int, kind: WireKind) =
  output.appendVarint((uint64(number) shl 3) or uint64(ord(kind)))

proc addVarint*(output: var string, number: int, value: uint64) =
  output.appendKey(number, variable)
  output.appendVarint(value)

proc addFixed32*(output: var string, number: int, value: uint32) =
  output.appendKey(number, fixed32)
  output.appendLe(value, 4)

proc addFixed64*(output: var string, number: int, value: uint64) =
  output.appendKey(number, fixed64)
  output.appendLe(value, 8)

proc addFloat*(output: var string, number: int, value: float32) =
  output.addFixed32(number, cast[uint32](value))

proc addBytes*(output: var string, number: int, data: string) =
  output.appendKey(number, lengthDelimited)
  output.appendVarint(uint64(data.len))
  output.add(data)

proc decode*(data: string): Message =
  var cursor = 0
  while cursor < data.len:
    let key = readVarint(data, cursor)
    let number = key shr 3
    if number == 0 or number > 0x1fff_ffff:
      raise newException(ValueError, "invalid protobuf field number")
    case key and 7
    of 0:
      result.add(Field(number: int(number), kind: variable, word: readVarint(data, cursor)))
    of 1:
      result.add(Field(number: int(number), kind: fixed64, word: readLe(data, cursor, 8)))
    of 2:
      let length = readVarint(data, cursor)
      if length > uint64(data.len - cursor):
        raise newException(ValueError, "truncated protobuf message")
      let stop = cursor + int(length)
      result.add(Field(number: int(number), kind: lengthDelimited, data: data[cursor ..< stop]))
      cursor = stop
    of 5:
      result.add(Field(number: int(number), kind: fixed32, word: readLe(data, cursor, 4)))
    else:
      raise newException(ValueError, "unsupported protobuf wire type " & $(key and 7))

proc numberAt*(message: Message, number: int, fallback = 0'u64): uint64 =
  for field in message:
    if field.number == number and field.kind != lengthDelimited:
      return field.word
  fallback

proc fixed64At*(message: Message, number: int): uint64 =
  for field in message:
    if field.number == number and field.kind == fixed64:
      return field.word

proc bytesAt*(message: Message, number: int): string =
  for field in message:
    if field.number == number and field.kind == lengthDelimited:
      return field.data

iterator nested*(message: Message, number: int): Message =
  for field in message:
    if field.number == number and field.kind == lengthDelimited:
      yield decode(field.data)

proc floatsAt*(message: Message, number: int): seq[float32] =
  for field in message:
    if field.number == number:
      case field.kind
      of fixed32:
        result.add(cast[float32](uint32(field.word)))
      of lengthDelimited:
        var cursor = 0
        while field.data.len - cursor >= 4:
          result.add(cast[float32](uint32(readLe(field.data, cursor, 4))))
      else:
        discard
