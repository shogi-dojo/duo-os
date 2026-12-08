# SPDX-License-Identifier: GPL-3.0-or-later
import std/os
import duosensors/posture_service

try:
  quit(runPosed(commandLineParams()))
except CatchableError as error:
  stderr.writeLine("duo-posed: ", error.msg)
  quit(1)
