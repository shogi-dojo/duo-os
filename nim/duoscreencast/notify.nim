import std/[os, strutils]
import ./glib

{.push importc, header: "<gio/gio.h>".}
proc g_bus_get_sync(kind: cint, cancellable: pointer, error: ptr ptr GError): pointer
proc g_object_unref(target: pointer)
proc g_variant_parse(kind: pointer, text, limit: cstring, endptr: pointer,
                     error: ptr ptr GError): pointer
proc g_variant_take_ref(value: pointer): pointer
proc g_variant_unref(value: pointer)
proc g_variant_type_new(signature: cstring): pointer
proc g_variant_type_free(kind: pointer)
proc g_variant_get_child_value(value: pointer, index: csize_t): pointer
proc g_variant_get_uint32(value: pointer): uint32
proc g_dbus_connection_call_sync(bus: pointer, name, path, iface, member: cstring,
                                  params, replyType: pointer, flags, timeout: cint,
                                  cancellable: pointer, error: ptr ptr GError): pointer
{.pop.}

const
  BusSession = 2.cint
  Destination = "org.freedesktop.Notifications"
  ObjectPath = "/org/freedesktop/Notifications"
  NotifyArgs = "('Screen sharing', uint32 0, 'video-display-symbolic', " &
    "'Your screen is shared', 'An app sees the panel you picked, until it stops sharing.', " &
    "@as [], {'resident': <true>, 'urgency': <byte 1>, 'category': <'device'>}, 0)"

proc call(bus: pointer, member, arguments, replySignature: string): pointer =
  var error: ptr GError
  let variant = g_variant_parse(nil, arguments.cstring, nil, nil, addr error)
  if variant == nil:
    failGlib(error)
  let params = g_variant_take_ref(variant)
  defer: g_variant_unref(params)
  let replyType = g_variant_type_new(replySignature.cstring)
  defer: g_variant_type_free(replyType)
  result = g_dbus_connection_call_sync(bus, Destination, ObjectPath, Destination,
    member.cstring, params, replyType, 0, 5000, nil, addr error)
  if result == nil:
    failGlib(error)

proc runNotify*(args: openArray[string]): int =
  if args.len == 0 or args[0] notin ["start", "stop"]:
    stderr.writeLine("usage: notify start|stop")
    return 2
  try:
    var error: ptr GError
    let bus = g_bus_get_sync(BusSession, nil, addr error)
    if bus == nil:
      failGlib(error)
    defer: g_object_unref(bus)
    let runtime = getEnv("XDG_RUNTIME_DIR")
    let path = (if runtime.len > 0: runtime else: "/tmp") / "duo-screencast.notify"
    if args[0] == "start":
      let reply = call(bus, "Notify", NotifyArgs, "(u)")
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
        g_variant_unref(call(bus, "CloseNotification", "(uint32 " & $id & ",)", "()"))
  except CatchableError as error:
    stderr.writeLine("notify: ", error.msg)
    return 1
