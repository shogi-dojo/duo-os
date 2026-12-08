# SPDX-License-Identifier: GPL-3.0-or-later
import std/os
import duosensors/ssc_diagnostic

try:
  quit(runDiagnostic(commandLineParams()))
except CatchableError as error:
  stderr.writeLine("duo2-ssc: ", error.msg)
  quit(1)
