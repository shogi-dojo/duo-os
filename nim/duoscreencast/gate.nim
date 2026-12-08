import std/[json, os, posix, strutils]
import ./[glib, policy]

proc askChooser(path: string): string =
  let argv = allocCStringArray(["/usr/bin/timeout", "--kill-after=5s", "120s", path, "--screenshot"])
  defer: deallocCStringArray(argv)
  # By default GLib closes inherited descriptors in the child. The original
  # capture factory stays in the gate for the eventual exec of duoctl.
  let environment = g_environ_unsetenv(g_get_environ(), "DUO_WC_TRUST_FD")
  defer: g_strfreev(environment)
  var output: cstring
  var status: cint
  var error: ptr GError
  if g_spawn_sync(nil, argv, environment, 0, nil, nil, addr output, nil,
                  addr status, addr error) == 0:
    failGlib(error)
  defer: g_free(output)
  if g_spawn_check_wait_status(status, addr error) == 0:
    failGlib(error)
  if output != nil:
    result = ($output).strip()

proc runGate*(args: openArray[string]): int =
  try:
    discard grimCommand(args, "DSI-1") # refuse malformed requests before asking
    let lib = getAppDir()
    let answer = askChooser(lib / "chooser")
    let outputs = queryOutputs()
    if answer.len == 0 or not validAnswer(answer, choices(outputs, screenshot = true)):
      stderr.writeLine("grim (duo2-os): cancelled")
      return 1

    let command = grimCommand(args, answer, scaleOf(outputs, answer))
    sleep(300) # let the chooser's window leave the capture before taking it
    stderr.writeLine("grim (duo2-os): ", $(%command))
    let argv = allocCStringArray(@["duoctl", "exec-trusted", "--capture", "--"] & command)
    defer: deallocCStringArray(argv)
    discard execvp("duoctl", argv)
    raiseOSError(osLastError())
  except CatchableError as error:
    stderr.writeLine("grim (duo2-os): ", error.msg)
    return 1
