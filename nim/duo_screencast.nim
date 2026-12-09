## The portal's chooser, screenshot gate, and notification hook.
import std/os
import duoscreencast/[chooser, diagnostic, gate, notify]

let args = commandLineParams()
try:
  case extractFilename(paramStr(0))
  of "chooser": quit(runChooser(args))
  of "grim": quit(runGate(args))
  of "notify": quit(runNotify(args))
  of "duo-screencast-test": quit(runDiagnostic(args))
  else:
    stderr.writeLine("duo-screencast: invoke as chooser, grim, notify, or duo-screencast-test")
    quit(2)
except CatchableError as error:
  stderr.writeLine("duo-screencast: ", error.msg)
  quit(1)
