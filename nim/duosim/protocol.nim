# SPDX-License-Identifier: GPL-3.0-or-later
## The duo-vm device simulator's language: friendly commands in, the lines
## `duo-posed --fake` reads out (sensors/duo-posed/duo-posed, "--fake").
##
##   posture <name>            a posture of Microsoft's classifier (POSTURES)
##   pose <alias>              book, flat, laptop, tent, closed, peek,
##                             folded-left, folded-right, brochure
##   hinge <degrees>           0..360
##   rotate <panel> <degrees>  panel: left, right or both; 0, 90, 180, 270
##   accel <panel> X Y Z       raw accelerometer reading in m/s^2
##
## Pure: no I/O, so the whole mapping is tested on the host.

import std/[strutils, strformat]

const
  ## posepolicy.py POSTURE_POSE keys: what the SLPI's posture sensor reports.
  Postures* = [
    "closed", "peek_right", "peek_left", "read", "compose", "open_dpm",
    "open_dlm", "brochure_right", "brochure_left", "tent_right", "tent_left",
    "flip_p_right", "flip_l_right", "flip_p_left", "flip_l_left",
    "ramp_right", "ramp_left", "unknown", "undetermined"]

  ## Everyday names for the postures.
  PoseAliases* = [
    ("book", "compose"), ("flat", "open_dpm"), ("laptop", "open_dlm"),
    ("tent", "tent_right"), ("closed", "closed"), ("peek", "peek_right"),
    ("folded-left", "flip_p_left"), ("folded-right", "flip_p_right"),
    ("brochure", "brochure_right")]

  Gravity = 9.81

type SimError* = object of ValueError

proc fail(msg: string) {.noreturn.} =
  raise newException(SimError, msg)

proc panels(word: string): seq[string] =
  case word
  of "left", "right": @[word]
  of "both": @["left", "right"]
  else: fail(&"panel is left, right or both, not {word}")

proc accelFor*(degrees: int): (float, float, float) =
  ## Gravity in a panel's frame (Android sensor axes) when that panel is turned
  ## by `degrees` counter-clockwise from portrait, lying upright.
  case degrees
  of 0: (0.0, Gravity, 0.0)
  of 90: (Gravity, 0.0, 0.0)
  of 180: (0.0, -Gravity, 0.0)
  of 270: (-Gravity, 0.0, 0.0)
  else: fail(&"rotation is 0, 90, 180 or 270, not {degrees}")

proc fmtAccel(panel: string, v: (float, float, float)): string =
  &"accel {panel} {v[0]:.2f} {v[1]:.2f} {v[2]:.2f}"

proc parseNum(word, what: string): float =
  try: parseFloat(word)
  except ValueError: fail(&"{what}: not a number: {word}")

proc translate*(command: string): seq[string] =
  ## One command -> the fake-sensor lines for duo-posed (possibly several).
  ## Blank lines and `#` comments give nothing.
  let words = command.strip.splitWhitespace
  if words.len == 0 or words[0].startsWith("#"):
    return @[]
  let args = words[1 .. ^1]
  case words[0]
  of "posture":
    if args.len != 1: fail("usage: posture <name>")
    if args[0] notin Postures: fail(&"unknown posture {args[0]}")
    result = @["posture " & args[0]]
  of "pose":
    if args.len != 1: fail("usage: pose <alias>")
    for (alias, posture) in PoseAliases:
      if alias == args[0]:
        return @["posture " & posture]
    fail(&"unknown pose {args[0]}")
  of "hinge":
    if args.len != 1: fail("usage: hinge <degrees>")
    let deg = parseNum(args[0], "hinge")
    if deg < 0 or deg > 360: fail("hinge is 0..360 degrees")
    result = @[&"hinge {deg:g}"]
  of "rotate":
    if args.len != 2: fail("usage: rotate left|right|both <0|90|180|270>")
    let deg = int(parseNum(args[1], "rotate"))
    let v = accelFor(deg)
    for p in panels(args[0]):
      result.add fmtAccel(p, v)
  of "accel":
    if args.len != 4: fail("usage: accel left|right X Y Z")
    if args[0] notin ["left", "right"]: fail("accel panel is left or right")
    result = @[fmtAccel(args[0], (parseNum(args[1], "X"),
        parseNum(args[2], "Y"), parseNum(args[3], "Z")))]
  else:
    fail(&"unknown command {words[0]} (posture, pose, hinge, rotate, accel)")
