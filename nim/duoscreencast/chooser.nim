import std/[os, posix, strutils]
import ./policy

{.passC: staticExec("pkg-config --cflags libadwaita-1").}
{.passL: staticExec("pkg-config --libs libadwaita-1").}

{.push importc, header: "<adwaita.h>".}
proc adw_init()
proc adw_application_new(id: cstring, flags: cuint): pointer
proc adw_application_window_new(app: pointer): pointer
proc adw_application_window_set_content(window, child: pointer)
proc adw_style_manager_get_default(): pointer
proc adw_style_manager_set_color_scheme(manager: pointer, scheme: cint)
proc adw_status_page_new(): pointer
proc adw_status_page_set_child(page, child: pointer)
proc adw_status_page_set_title(page: pointer, title: cstring)
proc adw_status_page_set_description(page: pointer, description: cstring)
proc adw_status_page_set_icon_name(page: pointer, icon: cstring)
proc gtk_window_set_title(window: pointer, title: cstring)
proc gtk_window_set_default_size(window: pointer, width, height: cint)
proc gtk_window_close(window: pointer)
proc gtk_window_present(window: pointer)
proc gtk_box_new(orientation, spacing: cint): pointer
proc gtk_box_append(box, child: pointer)
proc gtk_widget_set_halign(widget: pointer, align: cint)
proc gtk_widget_set_size_request(widget: pointer, width, height: cint)
proc gtk_button_new_with_label(label: cstring): pointer
proc gtk_widget_add_css_class(widget: pointer, style: cstring)
proc gtk_scrolled_window_new(): pointer
proc gtk_scrolled_window_set_policy(window: pointer, horizontal, vertical: cint)
proc gtk_scrolled_window_set_child(window, child: pointer)
proc g_signal_connect_data(target: pointer, signal: cstring, callback, data,
                           destroy: pointer, flags: cuint): culong
proc g_application_run(app: pointer, argc: cint, argv: cstringArray): cint
proc g_object_unref(target: pointer)
proc g_timeout_add_seconds(interval: cuint, callback: proc (data: pointer): cint {.cdecl.},
                           data: pointer): cuint
proc g_source_remove(id: cuint): cint
{.pop.}

const
  ApplicationNonUnique = 1.cuint shl 5
  PreferDark = 3.cint
  Vertical = 1.cint
  AlignCenter = 3.cint
  PolicyAutomatic = 1.cint
  PolicyNever = 2.cint

type Dialog = object
  options: seq[PanelChoice]
  buttons: seq[pointer]
  screenshot: bool
  answer: string
  window: pointer
  timeoutId: cuint

proc clicked(button, data: pointer) {.cdecl.} =
  let dialog = cast[ptr Dialog](data)
  for index, candidate in dialog.buttons:
    if candidate == button:
      dialog.answer = dialog.options[index].value
      break
  gtk_window_close(dialog.window)

proc expired(data: pointer): cint {.cdecl.} =
  let dialog = cast[ptr Dialog](data)
  dialog.timeoutId = 0
  gtk_window_close(dialog.window)
  return 0

proc activate(app, data: pointer) {.cdecl.} =
  let dialog = cast[ptr Dialog](data)
  dialog.window = adw_application_window_new(app)
  let title = if dialog.screenshot: "Screenshot" else: "Share the screen"
  gtk_window_set_title(dialog.window, title.cstring)
  gtk_window_set_default_size(dialog.window, 538, 757)

  let page = adw_status_page_new()
  if dialog.screenshot:
    adw_status_page_set_icon_name(page, "applets-screenshooter-symbolic")
    adw_status_page_set_title(page, "Take a screenshot?")
    adw_status_page_set_description(page,
      "An app asks for a picture of the screen. Pick what it gets.")
  else:
    adw_status_page_set_icon_name(page, "video-display-symbolic")
    adw_status_page_set_title(page, "Share the screen?")
    adw_status_page_set_description(page,
      "An app asks to see the screen. It sees only the panel you pick, " &
      "until it stops sharing. Nothing is shared while the phone is locked.")

  let box = gtk_box_new(Vertical, 14)
  gtk_widget_set_halign(box, AlignCenter)
  gtk_widget_set_size_request(box, 300, -1)

  for option in dialog.options:
    let button = gtk_button_new_with_label(option.label.cstring)
    dialog.buttons.add(button)
    gtk_widget_add_css_class(button, "pill")
    gtk_widget_add_css_class(button, "suggested-action")
    gtk_widget_set_size_request(button, -1, 64)
    discard g_signal_connect_data(button, "clicked", cast[pointer](clicked), data, nil, 0)
    gtk_box_append(box, button)
  let cancel = gtk_button_new_with_label("Cancel")
  gtk_widget_add_css_class(cancel, "pill")
  gtk_widget_set_size_request(cancel, -1, 64)
  discard g_signal_connect_data(cancel, "clicked", cast[pointer](clicked), data, nil, 0)
  gtk_box_append(box, cancel)
  adw_status_page_set_child(page, box)

  let scroller = gtk_scrolled_window_new()
  gtk_scrolled_window_set_policy(scroller, PolicyNever, PolicyAutomatic)
  gtk_scrolled_window_set_child(scroller, page)
  adw_application_window_set_content(dialog.window, scroller)
  dialog.timeoutId = g_timeout_add_seconds(60, expired, data)
  gtk_window_present(dialog.window)

proc dropTrust() =
  let descriptor = getEnv("DUO_WC_TRUST_FD")
  delEnv("DUO_WC_TRUST_FD")
  if descriptor.len > 0 and descriptor.allCharsInSet(Digits):
    try:
      let fd = parseInt(descriptor)
      if fd <= high(cint):
        discard posix.close(cint(fd))
    except ValueError:
      discard

proc runChooser*(args: openArray[string]): int =
  dropTrust()
  var dialog = Dialog(screenshot: "--screenshot" in args)
  dialog.options = choices(queryOutputs(), dialog.screenshot)
  if dialog.options.len == 0:
    stderr.writeLine("chooser: duo-wc named no panel")
    return 0

  adw_init()
  let app = adw_application_new("org.duo2os.ScreencastChooser", ApplicationNonUnique)
  defer: g_object_unref(app)
  adw_style_manager_set_color_scheme(adw_style_manager_get_default(), PreferDark)
  discard g_signal_connect_data(app, "activate", cast[pointer](activate), addr dialog, nil, 0)
  let argv = allocCStringArray(["chooser"])
  defer: deallocCStringArray(argv)
  let status = g_application_run(app, 1, argv)
  if dialog.timeoutId != 0:
    discard g_source_remove(dialog.timeoutId)
  if dialog.answer.len > 0:
    echo dialog.answer
  return if status == 0: 0 else: 1
