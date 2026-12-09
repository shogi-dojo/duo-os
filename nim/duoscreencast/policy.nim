## The output choices and the only arguments the screenshot gate forwards.
import std/[algorithm, json, net, os, strutils, tables]

const
  AllPanels* = "all"
  RealGrim* = "/usr/bin/grim"
  ValuedOptions = ["-s", "-g", "-t", "-q", "-l", "-o"]

type
  PanelChoice* = tuple[value, label: string]
  Refused* = object of CatchableError

proc queryOutputs*(path = "", timeout = 3000): JsonNode =
  let socketPath = if path.len > 0: path
                   else: getEnv("DUO_WC_SOCKET", "/run/duo-wc/duo-wc.sock")
  result = newJArray()
  try:
    let socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
    defer: socket.close()
    socket.connectUnix(if socketPath.len > 0: socketPath else: "/run/duo-wc/duo-wc.sock")
    socket.send("{\"id\":1,\"request\":\"get_outputs\"}\n")
    let outputs = parseJson(socket.recvLine(timeout)){ "ok", "outputs" }
    if outputs != nil and outputs.kind == JArray:
      result = outputs
  except CatchableError:
    discard

proc choices*(outputs: JsonNode, screenshot = false): seq[PanelChoice] =
  var named: seq[JsonNode]
  for output in outputs:
    let name = output{"name"}
    if name != nil and name.kind == JString:
      named.add(output)
  named.sort(proc (a, b: JsonNode): int =
    let ax = a{"x"}
    let bx = b{"x"}
    let aPositioned = ax != nil and ax.kind in {JInt, JFloat}
    let bPositioned = bx != nil and bx.kind in {JInt, JFloat}
    result = cmp(bPositioned, aPositioned)
    if result == 0 and aPositioned:
      result = cmp(ax.getFloat(), bx.getFloat())
    if result == 0:
      result = cmp(a{"name"}.getStr(), b{"name"}.getStr()))
  for index, output in named:
    let name = output{"name"}.getStr()
    var label = if named.len != 2: "Panel " & name
                elif index == 0: "Left panel"
                else: "Right panel"
    if output{"power"}.getStr() != "on":
      label.add(" (dark)")
    result.add((name, label))
  if screenshot and named.len > 1:
    result.add((AllPanels, "Both panels"))

proc validAnswer*(answer: string, options: openArray[PanelChoice]): bool =
  for option in options:
    if answer == option.value:
      return true

proc scaleOf*(outputs: JsonNode, answer: string): float =
  for output in outputs:
    let scale = output{"scale"}
    if (answer == AllPanels or answer == output{"name"}.getStr()) and
        scale != nil and scale.kind in {JInt, JFloat}:
      return scale.getFloat()

proc snprintf(destination: cstring, size: csize_t, format: cstring): cint
  {.importc, header: "<stdio.h>", varargs.}

proc grimCommand*(args: openArray[string], answer: string, scale = 0.0): seq[string] =
  var options: Table[string, string]
  var index = 0
  while index < args.len:
    let arg = args[index]
    if arg == "--":
      inc index
      break
    if arg in ValuedOptions:
      inc index
      if index == args.len:
        raise newException(Refused, arg & " needs a value")
      options[arg] = args[index]
    elif arg in ["-c", "-h"]:
      options[arg] = ""
    elif arg.startsWith("-") and arg != "-":
      raise newException(Refused, "unknown option " & arg)
    else:
      break
    inc index
  if args.len - index > 1:
    raise newException(Refused, "more than one output file")
  if "-h" in options:
    raise newException(Refused, "help")
  if options.getOrDefault("-t") == "ppm" and (index == args.len or args[index] == "-"):
    raise newException(Refused, "colour picking is not available")
  if index == args.len:
    raise newException(Refused, "no output file")

  result = @[RealGrim]
  if "-s" in options:
    result.add(["-s", options["-s"]])
  elif scale != 0.0:
    var formatted: array[32, char]
    let buffer = cast[cstring](addr formatted[0])
    discard snprintf(buffer, csize_t(formatted.len), "%g", scale)
    result.add(["-s", $buffer])
  for flag in ["-t", "-q", "-l"]:
    if flag in options:
      result.add([flag, options[flag]])
  if "-c" in options:
    result.add("-c")
  if answer != AllPanels:
    result.add(["-o", answer])
  result.add(["--", args[index]])

proc recordingArgs*(fd: cint, node: uint32, size: tuple[width, height: int32],
              output: string, dmaBuf: bool): seq[string] =
  result = @["-e", "pipewiresrc", "fd=" & $fd, "path=" & $node, "do-timestamp=true"]
  if dmaBuf:
    result.add(["!", "video/x-raw(memory:DMABuf)", "!", "fakesink", "sync=false"])
  else:
    result.add(["keepalive-time=1000", "always-copy=true", "!", "videoconvert", "!", "videoscale"])
    if size.width > 0 and size.height > 0:
      let width = size.width div 4 * 2
      let height = size.height div 4 * 2
      if width > 0 and height > 0:
        result.add(["!", "video/x-raw,width=" & $width & ",height=" & $height])
    result.add(["!", "videorate", "!", "video/x-raw,framerate=15/1", "!",
      "vp8enc", "deadline=1", "cpu-used=8", "threads=4", "!", "webmmux",
      "!", "filesink", "location=" & output])
