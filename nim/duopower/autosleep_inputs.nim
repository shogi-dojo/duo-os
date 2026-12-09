## File-backed inputs to the autosleep policy. Paths can point to a fixture tree.

import std/[algorithm, math, options, os, strutils]
import ./autosleep_policy

const
  PowerSupplyRoot = "/sys/class/power_supply"
  HoldUntilPath = "/etc/duo2/autosleep-hold-until"

proc firstLine(path: string): string =
  try:
    let file = open(path)
    defer: file.close()
    discard file.readLine(result)
  except IOError, OSError:
    # A file can disappear or report EAGAIN while the battery manager starts.
    result = ""

proc readHoldUntil*(path = HoldUntilPath): Option[float] =
  for field in firstLine(path).splitWhitespace:
    try:
      let deadline = parseFloat(field)
      if deadline.classify notin {fcNan, fcInf, fcNegInf}:
        return some(deadline)
    except ValueError:
      discard
    break

proc readBattery*(root = PowerSupplyRoot): BatteryReading =
  var supplies: seq[string]
  try:
    for _, path in walkDir(root, checkDir = true):
      supplies.add(path)
  except OSError:
    return
  supplies.sort()

  for path in supplies:
    case firstLine(path / "type").strip
    of "Battery":
      if result.level.isSome or firstLine(path / "present").strip == "0":
        continue
      try:
        result.level = some(parseInt(firstLine(path / "capacity").strip))
      except ValueError:
        continue
      result.status = firstLine(path / "status").strip
      try:
        let chargeMicroAh = parseInt(firstLine(path / "charge_counter").strip)
        result.chargeMah = some(chargeMicroAh.float / 1000.0)
      except ValueError:
        discard
    of "USB", "Mains", "Wireless":
      if firstLine(path / "online").strip == "1":
        result.external = true
    else:
      discard

  if result.status in ["Charging", "Full"]:
    result.external = true
