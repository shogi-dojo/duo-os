## Filter a Docker export without extracting files or rewriting retained tar records.
import std/[os, strutils, tables, tempfiles]
import tar_stream

const
  EspPrefix = "boot/efi/"
  Dropped = [".dockerenv", "etc/hostname", "etc/hosts", "etc/resolv.conf"]
  Usage = "usage: filter-export ROOTFS.tar [--esp ESP.tar]"

proc flushOutput(file: File): cint {.importc: "fflush", cdecl, header: "<stdio.h>".}

type
  OutputArchive = tuple[file: File, temporary: string]

proc paxPayload(metadata: Metadata): string =
  for key, value in metadata:
    let record = " " & key & "=" & value & "\n"
    var width = 1
    while ($(record.len + width)).len > width:
      inc width
    result.add $(record.len + width) & record

proc onEsp(name: string): bool =
  name.startsWith(EspPrefix) and name.strip(trailing = true, leading = false, chars = {'/'}) != "boot/efi"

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
  var reader = initTarReader(input)
  while true:
    var record = reader.readRecord()
    if record.isEnd:
      reader.drain()
      break
    if record.kind == 'g':
      root.write record.header, record.globalData
      if esp != nil:
        esp.write record.header, record.globalData
      continue

    let name = normalizedName(record.name)
    var output = root
    let moveToEsp = esp != nil and name.onEsp
    if name in Dropped:
      inc result.dropped
      output = nil
    else:
      var metadata = record.attributes
      if record.kind == '1' and esp != nil:
        let target = normalizedName(record.link)
        if target.onEsp != moveToEsp:
          fail "hard link crosses rootfs and ESP: " & name
        if moveToEsp:
          metadata["linkpath"] = target[EspPrefix.len .. ^1]
      if moveToEsp:
        for key in metadata.keys:
          if key.startsWith("GNU.sparse."):
            fail "unsupported sparse ESP entry: " & name
        output = esp
        output.espHeader(record.header, metadata, name[EspPrefix.len .. ^1])
        inc result.moved
      else:
        root.write record.prefix, record.header
        inc result.kept

    reader.copyPayload(record, output)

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
