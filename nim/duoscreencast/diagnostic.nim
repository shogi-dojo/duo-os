## Exercise the same portal API, PipeWire descriptor, and streams as desktop apps.
import std/[math, monotimes, os, posix, strutils, times]
import ./[gio, glib, policy, portal]

const
  Usage = """Try the screencast and screenshot portals from the desktop session.

  duo-screencast-test record [SECONDS] [FILE]  Record a panel to WebM (default 10 s).
  duo-screencast-test stream [SECONDS]        Receive DMA-BUF frames without saving them.
  duo-screencast-test screenshot [--interactive]
                                            Print the screenshot URI."""
  GstFd = 3.cint
  SpawnDoNotReapChild = 1.cuint shl 1

proc g_spawn_async_with_pipes_and_fds(directory: cstring, argv, env: pointer,
    flags: cuint, setup, data: pointer, stdinFd, stdoutFd, stderrFd: cint,
    sourceFds, targetFds: ptr cint, count: csize_t, child: ptr Pid,
    stdinPipe, stdoutPipe, stderrPipe: ptr cint, error: ptr ptr GError): cint
    {.importc, header: "<glib.h>".}

proc quotePath(path: string): string =
  # sessionPath verifies this is a D-Bus object path before it reaches here.
  "objectpath '" & path & "'"

proc requestOptions(token, options: string): string =
  "{'handle_token': <'" & token & "'>" & options & "}"

proc showScreenshot(portal: var Portal, interactive: bool): int =
  let reply = portal.request(Screenshot, "Screenshot", proc (token: string): string =
    "('', " & requestOptions(token, ", 'interactive': <" & $interactive & ">") & ")")
  defer: g_variant_unref(reply.values)
  if reply.code != 0:
    echo "Screenshot: response ", reply.code, " (1 = cancelled, 2 = failed)"
    return 1
  let uri = lookup(reply.values, "uri", "s")
  if uri == nil:
    raise newException(IOError, "Screenshot returned no URI")
  defer: g_variant_unref(uri)
  echo $g_variant_get_string(uri, nil)

proc runGstreamer(fd: cint, seconds: float, args: seq[string]): int =
  let launcher = findExe("gst-launch-1.0")
  if launcher.len == 0:
    raise newException(IOError, "gst-launch-1.0 is unavailable")
  # timeout sends SIGINT so gst-launch -e can write EOS and finalize WebM.
  # A zero interval means an immediate interrupt, not an unlimited capture.
  let duration = $(max(seconds, 0.001)) & "s"
  let command = @["/usr/bin/timeout", "--foreground", "--preserve-status", "--signal=INT",
    "--kill-after=20s", duration, launcher] & args
  let argv = allocCStringArray(command)
  defer: deallocCStringArray(argv)
  var source = fd
  var target = GstFd
  var child: Pid
  var error: ptr GError
  if g_spawn_async_with_pipes_and_fds(nil, argv, nil, SpawnDoNotReapChild, nil, nil,
      -1, -1, -1, addr source, addr target, 1, addr child, nil, nil, nil, addr error) == 0:
    failGlib(error)
  # The recorder only inherits the requested PipeWire descriptor.
  var status: cint
  while waitpid(child, status, 0) < 0:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      raiseOSError(error)
  if WIFEXITED(status):
    return WEXITSTATUS(status)
  return 128 + WTERMSIG(status)

proc firstStream(values: pointer): tuple[node: uint32, size: tuple[width, height: int32]] =
  let streams = lookup(values, "streams", "a(ua{sv})")
  if streams == nil:
    raise newException(IOError, "Start: no stream")
  defer: g_variant_unref(streams)
  if g_variant_n_children(streams) == 0:
    raise newException(IOError, "Start: no stream")
  let stream = g_variant_get_child_value(streams, 0)
  defer: g_variant_unref(stream)
  let node = g_variant_get_child_value(stream, 0)
  defer: g_variant_unref(node)
  result.node = g_variant_get_uint32(node)
  let props = g_variant_get_child_value(stream, 1)
  defer: g_variant_unref(props)
  let dimensions = lookup(props, "size", "(ii)")
  if dimensions != nil:
    defer: g_variant_unref(dimensions)
    let width = g_variant_get_child_value(dimensions, 0)
    let height = g_variant_get_child_value(dimensions, 1)
    result.size = (g_variant_get_int32(width), g_variant_get_int32(height))
    g_variant_unref(width)
    g_variant_unref(height)

proc record(portal: var Portal, seconds: float, output: string, dmaBuf: bool): int =
  let created = portal.request(ScreenCast, "CreateSession", proc (token: string): string =
    "(" & requestOptions(token, ", 'session_handle_token': <'" & token & "_s'>") & ",)")
  defer: g_variant_unref(created.values)
  if created.code != 0:
    echo "CreateSession: response ", created.code
    return 1
  let session = sessionPath(created.values)
  let bus = portal.bus
  defer:
    try:
      g_variant_unref(busCall(bus, PortalName, session, Session, "Close", "()", "()"))
    except CatchableError as error:
      stderr.writeLine("Close: ", error.msg)
  echo "session ", session

  let selected = portal.request(ScreenCast, "SelectSources", proc (token: string): string =
    "(" & quotePath(session) & ", " & requestOptions(token,
      ", 'types': <uint32 1>, 'multiple': <false>, 'cursor_mode': <uint32 1>") & ")")
  g_variant_unref(selected.values)
  if selected.code != 0:
    echo "SelectSources: response ", selected.code
    return 1

  echo "pick a panel on the phone..."
  stdout.flushFile()
  let started = portal.request(ScreenCast, "Start", proc (token: string): string =
    "(" & quotePath(session) & ", '', " & requestOptions(token, "") & ")")
  defer: g_variant_unref(started.values)
  if started.code != 0:
    echo "Start: response ", started.code, " (1 = cancelled by the user)"
    return 1
  let (node, size) = firstStream(started.values)
  echo "stream: PipeWire node ", node
  if not dmaBuf and parentDir(output).len > 0:
    createDir(parentDir(output))
  let fd = receiveFd(bus, PortalName, PortalPath, ScreenCast, "OpenPipeWireRemote",
    "(" & quotePath(session) & ", @a{sv} {})")
  defer: discard posix.close(fd)
  let args = recordingArgs(GstFd, node, size, output, dmaBuf)

  echo "gst-launch-1.0 ", args.join(" ")
  stdout.flushFile()
  let start = getMonoTime()
  let status = runGstreamer(fd, seconds, args)
  let elapsed = formatFloat(float((getMonoTime() - start).inMilliseconds) / 1000.0, ffDecimal, 1)
  if dmaBuf:
    echo "streamed ", elapsed, " s (gst-launch exit ", status, ")"
    return if status == 0: 0 else: 1
  let length = if fileExists(output): getFileSize(output) else: 0
  let ok = status == 0 and length > 0
  echo (if ok: "recorded" else: "FAILED"), ": ", output, " (", length, " bytes, ", elapsed, " s)"
  return if ok: 0 else: 1

proc runDiagnostic*(args: openArray[string]): int =
  if args.len == 0 or args[0] notin ["screenshot", "stream", "record"]:
    echo Usage
    return 2
  let screenshot = args[0] == "screenshot"
  let seconds = if not screenshot and args.len > 1: parseFloat(args[1]) else: 10.0
  if classify(seconds) in {fcNan, fcInf, fcNegInf} or seconds < 0:
    raise newException(ValueError, "duration must be a finite, nonnegative number")
  var portal = openPortal()
  defer: g_object_unref(portal.bus)
  if screenshot:
    return showScreenshot(portal, "--interactive" in args)
  let output = if args[0] == "stream": ""
               elif args.len > 2: args[2]
               else: getHomeDir() / "Videos" / ("screencast-" & now().format("yyyyMMdd-HHmmss") & ".webm")
  return record(portal, seconds, output, args[0] == "stream")
