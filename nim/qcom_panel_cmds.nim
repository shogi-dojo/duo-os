## Decode command packets from downstream Qualcomm device trees.
import std/strutils

const
  Usage = "usage: qcom-panel-cmds PANEL.dts NODE PROPERTY [TIMING]"
  DcsNames = [
    (0x01, "soft reset"), (0x10, "enter sleep mode"), (0x11, "exit sleep mode"),
    (0x13, "normal display mode on"), (0x28, "display off"), (0x29, "display on"),
    (0x2a, "column address"), (0x2b, "page address"), (0x2c, "write memory start"),
    (0x34, "tear off"), (0x35, "tear on"), (0x36, "address mode"),
    (0x3a, "pixel format"), (0x44, "tear scanline"), (0x51, "brightness"),
    (0x53, "write control display"), (0x55, "write power save"),
    (0x5e, "CABC min brightness"), (0x9d, "compression mode")
  ]

proc blockOf(text, name: string): string =
  let header = text.find(name & " {")
  if header < 0:
    raise newException(ValueError, "node not found: " & name)
  let opening = header + name.len + 1
  var depth = 0
  for i in opening ..< text.len:
    case text[i]
    of '{': inc depth
    of '}':
      dec depth
      if depth == 0:
        return text[opening + 1 ..< i]
    else: discard
  raise newException(ValueError, "unbalanced braces in " & name)

proc property(text, name: string): string =
  var cursor = text.find(name)
  while cursor >= 0:
    let afterName = cursor + name.len
    let beforeName = cursor == 0 or text[cursor - 1] in Whitespace + {';', '{', '}'}
    if beforeName:
      let suffix = text[afterName .. ^1].strip(leading = true, trailing = false)
      if suffix.startsWith("="):
        let value = suffix[1 .. ^1].strip(leading = true, trailing = false)
        if value.len > 0 and value[0] in {'[', '<'}:
          let closing = value.find(if value[0] == '[': ']' else: '>')
          if closing >= 0 and value[closing + 1 .. ^1].strip.startsWith(";"):
            return value[0 .. closing]
    cursor = text.find(name, afterName)

proc readBytes(value: string): seq[byte] =
  let cells = value[0] == '<'
  for token in value[1 ..< value.high].splitWhitespace:
    let entry =
      if not cells or token.startsWith("0x") or token.startsWith("0X"):
        parseHexInt(token)
      else:
        parseInt(token)
    let limit = if cells: 0xffff_ffff'i64 else: 0xff'i64
    if token.len > (if cells: 16 else: 8) or entry < 0 or entry.int64 > limit:
      raise newException(ValueError, "value out of range: " & token)
    if cells:
      for shift in [24, 16, 8, 0]:
        result.add byte((entry shr shift) and 0xff)
    else:
      result.add byte(entry)

proc hexByte(value: byte): string =
  "0x" & value.int.toHex(2).toLowerAscii

proc renderPackets(data: openArray[byte]): seq[string] =
  var i = 0
  while i + 7 <= data.len:
    let dtype = data[i]
    let wait = data[i + 4]
    let size = data[i + 5].int * 256 + data[i + 6].int
    let start = i + 7
    i = start + size
    if i > data.len:
      raise newException(ValueError, "truncated payload at byte " & $(start - 7))
    var payload: seq[string]
    for b in data[start ..< i]:
      payload.add hexByte(b)
    let bytes = payload.join(", ")
    case dtype
    of 0x05, 0x15, 0x39:
      var line = "\tmipi_dsi_dcs_write_seq_multi(&dsi_ctx, " & bytes & ");"
      if size > 0:
        for (code, name) in DcsNames:
          if code == data[start].int:
            line.add " /* " & name & " */"
            break
      result.add line
    of 0x03, 0x13, 0x23, 0x29:
      result.add "\tmipi_dsi_generic_write_seq_multi(&dsi_ctx, " & bytes & ");"
    of 0x0a:
      result.add "\t/* PPS packet (" & $size & " bytes) left to the driver's drm_dsc_config */"
    of 0x07:
      result.add "\t/* compression mode " & bytes & " left to mipi_dsi_compression_mode_multi() */"
    else:
      result.add "\t/* UNKNOWN dtype " & hexByte(dtype) & ": " & bytes & " */"
    if wait != 0:
      result.add "\tmipi_dsi_msleep(&dsi_ctx, " & $wait & ");"
  if i < data.len:
    var hex: string
    for b in data[i .. ^1]:
      hex.add b.int.toHex(2).toLowerAscii
    if hex.strip(chars = {'0'}).len > 0:
      raise newException(ValueError, "trailing bytes: " & hex)

proc panelCommands*(text, node, name: string, timing = "timing@0"): seq[string] =
  if node.len == 0 or name.len == 0:
    raise newException(ValueError, "node and property must be nonempty")
  let panel = blockOf(text, node)
  let timingStart = panel.find(timing & " {")
  var value = property(if timingStart < 0: panel else: panel[0 ..< timingStart], name)
  if value.len == 0:
    value = property(blockOf(panel, timing), name)
  if value.len == 0:
    raise newException(ValueError, "property not found: " & name)
  renderPackets(readBytes(value))

when isMainModule:
  import std/os

  if paramCount() notin 3 .. 4:
    quit Usage
  try:
    let timing = if paramCount() == 4: paramStr(4) else: "timing@0"
    for line in panelCommands(readFile(paramStr(1)), paramStr(2), paramStr(3), timing):
      echo line
  except IOError, ValueError:
    quit getCurrentExceptionMsg()
