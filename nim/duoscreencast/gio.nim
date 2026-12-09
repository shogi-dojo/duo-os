## The synchronous Gio calls shared by the portal client and notification hook.
import ./glib

type GUnixFDList {.importc, header: "<gio/gio.h>", incompleteStruct.} = object

{.push importc, header: "<gio/gio.h>".}
proc g_bus_get_sync(kind: cint, cancellable: pointer, error: ptr ptr GError): pointer
proc g_object_unref*(target: pointer)
proc g_variant_parse(kind: pointer, text, limit: cstring, endptr: pointer,
                     error: ptr ptr GError): pointer
proc g_variant_take_ref(value: pointer): pointer
proc g_variant_ref*(value: pointer): pointer
proc g_variant_unref*(value: pointer)
proc g_variant_type_new(signature: cstring): pointer
proc g_variant_type_free(kind: pointer)
proc g_variant_get_child_value*(value: pointer, index: csize_t): pointer
proc g_variant_get_uint32*(value: pointer): uint32
proc g_variant_get_int32*(value: pointer): int32
proc g_variant_get_handle(value: pointer): cint
proc g_variant_get_string*(value: pointer, length: ptr csize_t): cstring
proc g_variant_get_type_string*(value: pointer): cstring
proc g_variant_n_children*(value: pointer): csize_t
proc g_variant_lookup_value(value: pointer, key: cstring, kind: pointer): pointer
proc g_variant_is_object_path*(path: cstring): cint
proc g_dbus_connection_call_sync(bus: pointer, name, path, iface, member: cstring,
                                 params, replyType: pointer, flags, timeout: cint,
                                 cancellable: pointer, error: ptr ptr GError): pointer
proc g_dbus_connection_call_with_unix_fd_list_sync(bus: pointer,
    name, path, iface, member: cstring, params, replyType: pointer, flags, timeout: cint,
    fds: ptr GUnixFDList, replyFds: ptr ptr GUnixFDList, cancellable: pointer, error: ptr ptr GError): pointer
proc g_unix_fd_list_get(fds: ptr GUnixFDList, index: cint, error: ptr ptr GError): cint
{.pop.}

proc sessionBus*(): pointer =
  var error: ptr GError
  result = g_bus_get_sync(2, nil, addr error) # G_BUS_TYPE_SESSION
  if result == nil:
    failGlib(error)

proc parameters(text: string): pointer =
  var error: ptr GError
  let value = g_variant_parse(nil, text.cstring, nil, nil, addr error)
  if value == nil:
    failGlib(error)
  g_variant_take_ref(value)

proc busCall*(bus: pointer, destination, path, iface, member, arguments,
              replySignature: string, timeout = 5000.cint): pointer =
  var error: ptr GError
  let params = parameters(arguments)
  defer: g_variant_unref(params)
  let replyType = g_variant_type_new(replySignature.cstring)
  defer: g_variant_type_free(replyType)
  result = g_dbus_connection_call_sync(bus, destination.cstring, path.cstring,
    iface.cstring, member.cstring, params, replyType, 0, timeout, nil, addr error)
  if result == nil:
    failGlib(error)

proc lookup*(dictionary: pointer, key: string, signature = ""): pointer =
  if signature.len == 0:
    return g_variant_lookup_value(dictionary, key.cstring, nil)
  let kind = g_variant_type_new(signature.cstring)
  defer: g_variant_type_free(kind)
  g_variant_lookup_value(dictionary, key.cstring, kind)

proc receiveFd*(bus: pointer, destination, path, iface, member, arguments: string): cint =
  var error: ptr GError
  let params = parameters(arguments)
  defer: g_variant_unref(params)
  let replyType = g_variant_type_new("(h)")
  defer: g_variant_type_free(replyType)
  var fds: ptr GUnixFDList
  let reply = g_dbus_connection_call_with_unix_fd_list_sync(bus, destination.cstring,
    path.cstring, iface.cstring, member.cstring, params, replyType, 0, 5000,
    nil, addr fds, nil, addr error)
  if reply == nil:
    failGlib(error)
  defer: g_variant_unref(reply)
  if fds == nil:
    raise newException(IOError, member & " returned no file descriptors")
  defer: g_object_unref(fds)
  let handle = g_variant_get_child_value(reply, 0)
  defer: g_variant_unref(handle)
  let index = g_variant_get_handle(handle)
  if index < 0:
    raise newException(IOError, member & " returned an invalid file descriptor index")
  result = g_unix_fd_list_get(fds, index, addr error)
  if result < 0:
    failGlib(error)
