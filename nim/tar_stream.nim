## Streaming records for the POSIX/PAX and GNU tar files produced by the image build.
import std/[strutils, tables]

const
  BlockSize = 512
  BufferSize = 64 * 1024
  MaxMetadata = 16 * 1024 * 1024
  ZeroBlock* = '\0'.repeat(BlockSize)

type
  Metadata* = OrderedTable[string, string]
  TarReader* = object
    input: File
    attributes: Metadata
    buffer: string
  TarRecord* = object
    header*, prefix*, globalData*, name*, link*: string
    local: Metadata
    size*: int64

proc fail*(message: string) {.noreturn.} =
  raise newException(IOError, message)

proc readExact(input: File, output: var string) =
  if output.len > 0 and input.readBuffer(addr output[0], output.len) != output.len:
    fail "truncated tar archive"

proc transfer(input, output: File, size: int64, chunk: var string) =
  var remaining = size
  while remaining > 0:
    chunk.setLen(min(remaining, BufferSize).int)
    input.readExact(chunk)
    if output != nil:
      output.write chunk
    remaining -= chunk.len

proc tarField(header: string, offset, width: int): string =
  let ending = header.find('\0', offset, offset + width - 1)
  header[offset ..< (if ending < 0: offset + width else: ending)]

proc tarNumber(field: string): int64 =
  if field[0] == '\x80':
    # GNU base-256 form for fields too large for the octal header.
    for value in field[1 .. ^1]:
      if result > (high(int64) - value.ord) div 256:
        fail "invalid tar number"
      result = result * 256 + value.ord
  else:
    for value in field.strip(chars = {'\0', ' '}):
      if value notin {'0'..'7'} or result > (high(int64) - 7) div 8:
        fail "invalid tar number"
      result = result * 8 + value.ord - '0'.ord

proc checksum(header: string): int =
  for i, value in header:
    result += (if i in 148 .. 155: ' '.ord else: value.ord)

proc putField*(header: var string, offset, width: int, content: string) =
  for i in 0 ..< width:
    header[offset + i] = if i < content.len: content[i] else: '\0'

proc refreshChecksum*(header: var string) =
  header.putField(148, 8, header.checksum.toOct(6) & "\0 ")

proc parsePax(payload: string, metadata: var Metadata) =
  var i = 0
  while i < payload.len:
    let separator = payload.find(' ', i)
    if separator < 0 or separator == i or separator - i > 8:
      fail "invalid PAX record length"
    let size = parseInt(payload[i ..< separator])
    if size > payload.len - i or size <= separator - i + 2:
      fail "invalid PAX record length"
    let ending = i + size - 1
    let equals = payload.find('=', separator + 1, ending - 1)
    if equals <= separator + 1 or payload[ending] != '\n':
      fail "invalid PAX record"
    metadata[payload[separator + 1 ..< equals]] = payload[equals + 1 ..< ending]
    i += size

proc padding*(size: int64): int64 =
  (BlockSize - size mod BlockSize) mod BlockSize

proc normalizedName*(path: string): string =
  result = path
  result.removePrefix("./")
  result = result.strip(leading = true, trailing = false, chars = {'/'})

proc entryName(header: string): string =
  result = header.tarField(0, 100)
  if header[257 .. 262] == "ustar\0":
    let prefix = header.tarField(345, 155)
    if prefix.len > 0:
      result = prefix & "/" & result


proc initTarReader*(input: File): TarReader =
  TarReader(input: input, buffer: newString(BufferSize))

proc kind*(record: TarRecord): char = record.header[156]
proc isEnd*(record: TarRecord): bool = record.header.len == 0
proc isRegular*(record: TarRecord): bool = record.kind in {'0', '\0', '7'}

proc entryNumber(attributes: Metadata, key, field: string): int64 =
  let value = attributes.getOrDefault(key)
  if value.len > 0: parseBiggestInt(value) else: tarNumber(field)

proc uid*(reader: TarReader, record: TarRecord): int64 =
  if record.local.hasKey("uid"): entryNumber(record.local, "uid", record.header[108 .. 115])
  else: entryNumber(reader.attributes, "uid", record.header[108 .. 115])

proc gid*(reader: TarReader, record: TarRecord): int64 =
  if record.local.hasKey("gid"): entryNumber(record.local, "gid", record.header[116 .. 123])
  else: entryNumber(reader.attributes, "gid", record.header[116 .. 123])

proc mode*(record: TarRecord): int64 =
  tarNumber(record.header[100 .. 107])

proc readRecord*(reader: var TarReader): TarRecord =
  var header = newString(BlockSize)
  while true:
    reader.input.readExact(header)
    if header == ZeroBlock:
      if result.prefix.len != 0:
        fail "tar metadata without an entry"
      reader.input.readExact(header)
      if header != ZeroBlock:
        fail "invalid tar terminator"
      return

    if header.checksum.int64 != tarNumber(header[148 .. 155]):
      fail "invalid tar header checksum"
    let headerSize = tarNumber(header[124 .. 135])
    if header[156] in {'g', 'x', 'L', 'K'}:
      if headerSize > MaxMetadata or result.prefix.len.int64 + headerSize > MaxMetadata:
        fail "oversized tar metadata"
      var payload = newString((headerSize + padding(headerSize)).int)
      reader.input.readExact(payload)
      case header[156]
      of 'g':
        var global: Metadata
        parsePax(payload[0 ..< headerSize.int], global)
        for key, value in global:
          if key in ["path", "linkpath", "size"] or key.startsWith("GNU.sparse."):
            fail "unsupported global PAX attribute: " & key
          if value.len > 0:
            reader.attributes[key] = value
          else:
            reader.attributes.del(key)
        if result.prefix.len != 0:
          fail "global PAX header within entry metadata"
        result.header = header
        result.globalData = payload
        return
      of 'x':
        parsePax(payload[0 ..< headerSize.int], result.local)
      else:
        let key = if header[156] == 'L': "path" else: "linkpath"
        result.local[key] = payload[0 ..< headerSize.int].strip(leading = false, chars = {'\0'})
      result.prefix.add header & payload
      continue

    if header[156] == 'S':
      fail "unsupported old GNU sparse tar entry"
    result.name = result.local.getOrDefault("path", header.entryName)
    result.link = result.local.getOrDefault("linkpath", header.tarField(157, 100))
    result.size = if result.local.hasKey("size"): parseBiggestInt(result.local["size"]) else: headerSize
    if result.size < 0 or result.size > high(int64) - BlockSize:
      fail "invalid tar entry size"
    result.header = header
    return

proc attributes*(record: TarRecord): Metadata =
  record.local

proc copyPayload*(reader: var TarReader, record: TarRecord, output: File) =
  reader.input.transfer(output, record.size + padding(record.size), reader.buffer)

proc skipPayload*(reader: var TarReader, record: TarRecord) =
  ## Use only with a seekable file. The next read validates the next header or terminator.
  reader.input.setFilePos(record.size + padding(record.size), fspCur)

proc readPayload*(reader: var TarReader, record: TarRecord): string =
  result = newString(record.size.int)
  reader.input.readExact(result)
  reader.input.setFilePos(padding(record.size), fspCur)

proc drain*(reader: var TarReader) =
  ## Keep reading after the terminator so a producer writing full records exits normally.
  reader.buffer.setLen(BufferSize)
  while reader.input.readBuffer(addr reader.buffer[0], BufferSize) > 0:
    discard
