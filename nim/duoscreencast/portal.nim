## A portal request returns a handle first, then a Response signal on it.
import std/[os, strutils]
import ./gio

const
  PortalName* = "org.freedesktop.portal.Desktop"
  PortalPath* = "/org/freedesktop/portal/desktop"
  ScreenCast* = "org.freedesktop.portal.ScreenCast"
  Screenshot* = "org.freedesktop.portal.Screenshot"
  Session* = "org.freedesktop.portal.Session"
  Request = "org.freedesktop.portal.Request"

type
  Portal* = object
    bus*: pointer
    sender: string
    sequence: int
  RequestWait = object
    loop, response: pointer
    timer: cuint
  Response* = tuple[code: uint32, values: pointer]
  GDBusConnection {.importc, header: "<gio/gio.h>", incompleteStruct.} = object
  GVariant {.importc, header: "<gio/gio.h>", incompleteStruct.} = object
  ConstString {.importc: "const char *", nodecl.} = distinct cstring
  SignalCallback = proc (bus: ptr GDBusConnection, sender, path, iface, signal: ConstString,
                         params: ptr GVariant, data: pointer) {.cdecl.}

{.push importc, header: "<gio/gio.h>".}
proc g_dbus_connection_get_unique_name(bus: pointer): cstring
proc g_dbus_connection_signal_subscribe(bus: pointer, sender, iface, member, path,
    arg0: cstring, flags: cuint, callback: SignalCallback, data, destroy: pointer): cuint
proc g_dbus_connection_signal_unsubscribe(bus: pointer, subscription: cuint)
proc g_main_loop_new(context: pointer, running: cint): pointer
proc g_main_loop_run(loop: pointer)
proc g_main_loop_quit(loop: pointer)
proc g_main_loop_unref(loop: pointer)
proc g_timeout_add_seconds(interval: cuint, callback: proc (data: pointer): cint {.cdecl.},
                           data: pointer): cuint
proc g_source_remove(id: cuint): cint
{.pop.}

proc openPortal*(): Portal =
  result.bus = sessionBus()
  let uniqueName = $g_dbus_connection_get_unique_name(result.bus)
  result.sender = uniqueName[1 .. ^1].replace('.', '_')

proc onResponse(bus: ptr GDBusConnection, sender, path, iface, signal: ConstString,
                params: ptr GVariant, data: pointer) {.cdecl.} =
  let wait = cast[ptr RequestWait](data)
  if wait.response == nil and $g_variant_get_type_string(params) == "(ua{sv})":
    wait.response = g_variant_ref(params)
    g_main_loop_quit(wait.loop)

proc onTimeout(data: pointer): cint {.cdecl.} =
  let wait = cast[ptr RequestWait](data)
  wait.timer = 0
  g_main_loop_quit(wait.loop)
  return 0

proc sessionPath*(values: pointer): string =
  # The portal returns an object path in a variant. Some versions return
  # the same path as a string for compatibility.
  let handle = lookup(values, "session_handle")
  if handle == nil:
    raise newException(IOError, "CreateSession returned no session handle")
  defer: g_variant_unref(handle)
  if $g_variant_get_type_string(handle) notin ["o", "s"]:
    raise newException(IOError, "CreateSession returned an invalid session handle")
  result = $g_variant_get_string(handle, nil)
  if g_variant_is_object_path(result.cstring) == 0:
    raise newException(IOError, "CreateSession returned an invalid session path")

proc request*(portal: var Portal, iface, member: string,
              arguments: proc (token: string): string): Response =
  inc portal.sequence
  let token = "duo_screencast_test_" & $getCurrentProcessId() & "_" & $portal.sequence
  let path = PortalPath & "/request/" & portal.sender & "/" & token
  var wait = RequestWait(loop: g_main_loop_new(nil, 0))
  defer: g_main_loop_unref(wait.loop)
  # Subscribe before issuing the method. A portal can answer immediately.
  let sub = g_dbus_connection_signal_subscribe(portal.bus, PortalName, Request,
    "Response", path.cstring, nil, 0, onResponse, addr wait, nil)
  defer:
    g_dbus_connection_signal_unsubscribe(portal.bus, sub)
    if wait.timer != 0:
      discard g_source_remove(wait.timer)
    if wait.response != nil:
      g_variant_unref(wait.response)
  let handle = busCall(portal.bus, PortalName, PortalPath, iface, member,
                       arguments(token), "(o)", 25000)
  g_variant_unref(handle)
  if wait.response == nil:
    wait.timer = g_timeout_add_seconds(180, onTimeout, addr wait)
    g_main_loop_run(wait.loop)
  if wait.response == nil:
    raise newException(IOError, iface & "." & member & ": no answer in 180 s")
  let code = g_variant_get_child_value(wait.response, 0)
  result = (g_variant_get_uint32(code), g_variant_get_child_value(wait.response, 1))
  g_variant_unref(code)
