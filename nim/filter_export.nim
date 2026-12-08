## Filter a Docker export without extracting files or rewriting retained tar records.
import std/[os, strutils, tables, tempfiles]

const
  BlockSize = 512
  BufferSize = 64 * 1024
  MaxMetadata = 16 * 1024 * 1024
  ZeroBlock = '\0'.repeat(BlockSize)
  EspPrefix = "boot/efi/"
  Dropped = [".dockerenv", "etc/hostname", "etc/hosts", "etc/resolv.conf"]
  Usage = "usage: filter-export ROOTFS.tar [--esp ESP.tar]"

proc flushOutput(file: File): cint {.importc: "fflush", cdecl, header: "<stdio.h>".}

type
  Metadata = OrderedTable[string, string]
  OutputArchive = tuple[file: File, temporary: string]

proc fail(message: string) {.noreturn.} =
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

proc putField(header: var string, offset, width: int, content: string) =
  for i in 0 ..< width:
    header[offset + i] = if i < content.len: content[i] else: '\0'

proc refreshChecksum(header: var string) =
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

proc paxPayload(metadata: Metadata): string =
  for key, value in metadata:
    let record = " " & key & "=" & value & "\n"
    var width = 1
    while ($(record.len + width)).len > width:
      inc width
    result.add $(record.len + width) & record

proc padding(size: int64): int64 =
  (BlockSize - size mod BlockSize) mod BlockSize

proc normalizedName(path: string): string =
  result = path
  result.removePrefix("./")
  result = result.strip(leading = true, trailing = false, chars = {'/'})

proc onEsp(name: string): bool =
  name.startsWith(EspPrefix) and name.strip(trailing = true, leading = false, chars = {'/'}) != "boot/efi"

proc entryName(header: string): string =
  result = header.tarField(0, 100)
  if header[257 .. 262] == "ustar\0":
    let prefix = header.tarField(345, 155)
    if prefix.len > 0:
      result = prefix & "/" & result

proc espHeader(output: File, header: var string, metadata: var Metadata, name: string) =
  metadata["path"] = name
  let payload = paxPayload(metadata)
  var pax = ZeroBlock
  pax.putField(0, 100, "PaxHeader")
  pax.putField(100, 8, "0000644")
  pax.putField(124, 12, payload.len.toOct(11))
  pax[156] = 'x'
  pax.putField(257, 8, "ustar\0" & "00")
  pax.refreshChecksum()
  output.write pax, payload, '\0'.repeat(payload.len.padding.int)

  if name.len <= 100:
    if header[257 .. 262] == "ustar\0":
      header.putField(345, 155, "")
    header.putField(0, 100, name)
    header.refreshChecksum()
  output.write header

proc copyArchive(input, root, esp: File): tuple[kept, dropped, moved: int] =
  var header = newString(BlockSize)
  var buffer = newString(BufferSize)
  var pending: string
  var local: Metadata

  while true:
    input.readExact(header)
    if header == ZeroBlock:
      if pending.len != 0:
        fail "tar metadata without an entry"
      input.readExact(header)
      if header != ZeroBlock:
        fail "invalid tar terminator"
      # Drain the pipe so a producer writing full tar records exits normally.
      var tail: array[BufferSize, byte]
      while input.readBuffer(addr tail[0], tail.len) > 0:
        discard
      break

    if header.checksum.int64 != tarNumber(header[148 .. 155]):
      fail "invalid tar header checksum"
    let headerSize = tarNumber(header[124 .. 135])
    if header[156] in {'g', 'x', 'L', 'K'}:
      if headerSize > MaxMetadata or pending.len.int64 + headerSize > MaxMetadata:
        fail "oversized tar metadata"
      var payload = newString((headerSize + padding(headerSize)).int)
      input.readExact(payload)
      case header[156]
      of 'g':
        var global: Metadata
        parsePax(payload[0 ..< headerSize.int], global)
        for key in global.keys:
          if key in ["path", "linkpath", "size"] or key.startsWith("GNU.sparse."):
            fail "unsupported global PAX attribute: " & key
        if pending.len != 0:
          fail "global PAX header within entry metadata"
        root.write header, payload
        if esp != nil:
          esp.write header, payload
      of 'x':
        parsePax(payload[0 ..< headerSize.int], local)
        pending.add header & payload
      else:
        let key = if header[156] == 'L': "path" else: "linkpath"
        local[key] = payload[0 ..< headerSize.int].strip(leading = false, chars = {'\0'})
        pending.add header & payload
      continue

    if header[156] == 'S':
      fail "unsupported old GNU sparse tar entry"
    let name = normalizedName(local.getOrDefault("path", header.entryName))
    var size = headerSize
    if local.hasKey("size"):
      size = parseBiggestInt(local["size"])
    if size < 0 or size > high(int64) - BlockSize:
      fail "invalid tar entry size"

    var output = root
    let moveToEsp = esp != nil and name.onEsp
    if name in Dropped:
      inc result.dropped
      output = nil
    else:
      if header[156] == '1' and esp != nil:
        let target = normalizedName(local.getOrDefault("linkpath", header.tarField(157, 100)))
        if target.onEsp != moveToEsp:
          fail "hard link crosses rootfs and ESP: " & name
        if moveToEsp:
          local["linkpath"] = target[EspPrefix.len .. ^1]
      if moveToEsp:
        for key in local.keys:
          if key.startsWith("GNU.sparse."):
            fail "unsupported sparse ESP entry: " & name
        output = esp
        output.espHeader(header, local, name[EspPrefix.len .. ^1])
        inc result.moved
      else:
        root.write pending, header
        inc result.kept

    input.transfer(output, size + padding(size), buffer)
    pending.setLen(0)
    local.clear()

  root.write ZeroBlock, ZeroBlock
  if esp != nil:
    esp.write ZeroBlock, ZeroBlock

proc discardOutput(output: var OutputArchive) =
  if output.file != nil:
    output.file.close()
  if output.temporary.len > 0:
    removeFile(output.temporary)

proc finish(output: var OutputArchive) =
  if output.file.flushOutput() != 0:
    raiseOSError(osLastError(), "flush archive output")
  output.file.close()
  output.file = nil

proc publish(output: var OutputArchive, destination: string) =
  moveFile(output.temporary, destination)
  output.temporary = ""

proc filter(rootPath, espPath: string) =
  var root, esp: OutputArchive
  defer: root.discardOutput()
  defer: esp.discardOutput()
  (root.file, root.temporary) = createTempFile(".filter-export-", ".tar", rootPath.parentDir)
  if espPath.len > 0:
    (esp.file, esp.temporary) = createTempFile(".filter-export-", ".tar", espPath.parentDir)

  let counts = copyArchive(stdin, root.file, esp.file)
  root.finish()
  if esp.file != nil:
    esp.finish()
    esp.publish(espPath)
  root.publish(rootPath)
  stderr.writeLine counts.kept, " entries kept, ", counts.dropped, " dropped, ",
    counts.moved, " moved to the ESP"

if paramCount() != 1 and (paramCount() != 3 or paramStr(2) != "--esp"):
  quit Usage
try:
  let rootPath = absolutePath(paramStr(1)).normalizedPath
  let espPath = if paramCount() == 3: absolutePath(paramStr(3)).normalizedPath else: ""
  if dirExists(rootPath) or (espPath.len > 0 and dirExists(espPath)):
    quit "filter-export: an output path is a directory"
  if rootPath == espPath:
    quit "filter-export: rootfs and ESP must use different output files"
  filter(rootPath, espPath)
except IOError, OSError, ValueError:
  quit "filter-export: " & getCurrentExceptionMsg()
