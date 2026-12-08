# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, options, os, unittest]
import ../duosensors/brightness

const Fixture = currentSourcePath().parentDir() / "fixtures" / "brightness_trace.json"
let trace = parseFile(Fixture)

proc replay(light: var Light, lux, first, last: float): float =
  var at = first
  while at <= last:
    light.feed(lux, at)
    result = light.settled(at).get()
    at += 0.25

suite "Adaptive brightness":
  test "curve, fractional backlight, and persistent offset":
    var previous = -1.0
    for lux in [0.0, 0.5, 1.0, 3.0, 10.0, 50.0, 100.0, 300.0, 1000.0, 5000.0, 20000.0, 1e6]:
      let brightness = curve(lux)
      check brightness >= previous
      check brightness in 0.0 .. 100.0
      previous = brightness
    for (lux, brightness) in CurvePoints:
      check abs(curve(lux) - brightness) < 1e-10
    check curve(-5.0) == CurvePoints[0][1]
    for fraction in [0.01, 0.1, 0.5, 1.0]:
      check abs(toFraction(toPerceptual(fraction)) - fraction) < 1e-10
    check toFraction(0.0) == MinFraction
    let offset = offsetFor(0.30, 100.0)
    check abs(toFraction(target(100.0, offset)) - 0.30) < 1e-10
    check target(1000.0, offset) > target(100.0, offset)
    check abs(offsetFor(1.0, 0.0)) <= OffsetLimit

  test "never switch the backlight off and round exact halves to even":
    check level(0.0, 2047) == 1
    check level(1.0, 2047) == 2047
    check level(0.5, 100) == 50
    check level(0.5, 5) == 2
    check level(0.5, 7) == 4

  test "small lux changes and brief shadows leave the reference alone":
    var light: Light
    check light.settled(0).isNone
    light.feed(42.0, 0.0)
    check light.settled(0.0) == some(42.0)
    light.reset()
    discard light.replay(100, 0, 1)
    check light.replay(110, 1, 20) == 100
    check light.replay(80, 20, 40) == 100
    light.reset()
    discard light.replay(1, 0, 1)
    check light.replay(2.5, 1, 20) == 1

  test "brightening follows quickly and darkening waits":
    var light: Light
    discard light.replay(50, 0, 1)
    check light.replay(500, 1.25, 4) > 300
    light.reset()
    discard light.replay(500, 0, 1)
    check light.replay(5, 1.25, 2.25) == 500
    check light.replay(500, 2.5, 10) == 500
    check light.replay(5, 10.25, 30) < 100
    light.reset()
    light.feed(3, 2)
    check light.settled(2) == some(3.0)

  test "a ramp starts on target and brightens faster than it darkens":
    var ramp: Ramp
    check not ramp.step(55, 0.05)
    check ramp.value == some(55.0)
    ramp.jump(20)
    var up, down = 0.0
    while ramp.step(80, 0.05):
      up += 0.05
    while ramp.step(20, 0.05):
      down += 0.05
    check up < 2
    check down > up * 2
    check ramp.value == some(20.0)

  test "replay the Python policy through sensor changes and slider moves":
    var
      light: Light
      ramp: Ramp
      offset = 0.0
      last = 0.0
    for point in trace:
      let now = point["time"].getFloat()
      if point["reset"].getBool():
        light.reset()
        ramp = default(Ramp)
      light.feed(point["lux"].getFloat(), now)
      let reference = light.settled(now).get()
      check abs(light.smooth.get() - point["smooth"].getFloat()) < 1e-9
      check abs(reference - point["reference"].getFloat()) < 1e-9
      if point["slider"].kind != JNull:
        let fraction = point["slider"].getFloat()
        offset = offsetFor(fraction, reference)
        ramp.jump(toPerceptual(fraction))
      check abs(offset - point["offset"].getFloat()) < 1e-9
      discard ramp.step(target(reference, offset), now - last)
      check abs(ramp.value.get() - point["perceptual"].getFloat()) < 1e-9
      check level(toFraction(ramp.value.get()), 2047) == point["level"].getInt()
      last = now
