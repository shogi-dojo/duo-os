import std/[os, strutils]
import ./gio

const
  Destination = "org.freedesktop.Notifications"
  ObjectPath = "/org/freedesktop/Notifications"
  NotifyArgs = "('Screen sharing', uint32 0, 'video-display-symbolic', " &
    "'Your screen is shared', 'An app sees the panel you picked, until it stops sharing.', " &
    "@as [], {'resident': <true>, 'urgency': <byte 1>, 'category': <'device'>}, 0)"

proc runNotify*(args: openArray[string]): int =
  if args.len == 0 or args[0] notin ["start", "stop"]:
    stderr.writeLine("usage: notify start|stop")
    return 2
  try:
    let bus = sessionBus()
    defer: g_object_unref(bus)
    let runtime = getEnv("XDG_RUNTIME_DIR")
    let path = (if runtime.len > 0: runtime else: "/tmp") / "duo-screencast.notify"
    if args[0] == "start":
      let reply = busCall(bus, Destination, ObjectPath, Destination, "Notify", NotifyArgs, "(u)")
      defer: g_variant_unref(reply)
      let id = g_variant_get_child_value(reply, 0)
      defer: g_variant_unref(id)
      writeFile(path, $g_variant_get_uint32(id) & "\n")
    else:
      var id: uint
      try:
        let value = readFile(path).strip()
        if value.len > 0:
          id = parseUInt(value)
          if id > uint(high(uint32)):
            return 0
        removeFile(path)
      except OSError, IOError, ValueError:
        return 0
      if id != 0:
        g_variant_unref(busCall(bus, Destination, ObjectPath, Destination, "CloseNotification", "(uint32 " & $id & ",)", "()"))
  except CatchableError as error:
    stderr.writeLine("notify: ", error.msg)
    return 1
