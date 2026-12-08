# SPDX-License-Identifier: GPL-3.0-or-later
import std/os
import duosensors/brightness_service

try:
  quit(runBrightness(commandLineParams()))
except CatchableError as error:
  stderr.writeLine("duo-brightness: ", error.msg)
  quit(1)
