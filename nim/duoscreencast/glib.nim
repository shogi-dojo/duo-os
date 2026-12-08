## GLib calls shared by the screenshot gate and the notification hook.
type
  GError* {.importc, header: "<glib.h>", bycopy.} = object
    domain: cuint
    code: cint
    message*: cstring

{.push importc, header: "<glib.h>".}
proc g_error_free*(error: ptr GError)
proc g_free*(memory: pointer)
proc g_get_environ*(): cstringArray
proc g_environ_unsetenv*(environment: cstringArray, name: cstring): cstringArray
proc g_strfreev*(strings: cstringArray)
proc g_spawn_sync*(directory: cstring, argv, env: cstringArray, flags: cuint,
                   setup, data: pointer, output, errors: ptr cstring,
                   status: ptr cint, error: ptr ptr GError): cint
proc g_spawn_check_wait_status*(waitStatus: cint, error: ptr ptr GError): cint
{.pop.}

proc failGlib*(error: ptr GError) {.noreturn.} =
  let message = if error == nil: "GLib call failed" else: $error.message
  if error != nil:
    g_error_free(error)
  raise newException(IOError, message)
