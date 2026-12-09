# SPDX-License-Identifier: GPL-3.0-or-later
## Adaptive brightness curve, lux hysteresis, and perceptual ramp.
import std/[math, options]

{.localPassC: "-ffp-contract=off".}

const
  Gamma = 2.2
  MinFraction* = 0.01
  OffsetLimit* = 60.0
  CurvePoints* = [
    (0.0, 12.0), (1.0, 18.0), (5.0, 28.0), (20.0, 38.0), (60.0, 47.0),
    (150.0, 55.0), (400.0, 66.0), (1000.0, 76.0), (3000.0, 89.0),
    (10000.0, 100.0)]
  BrightenTau = 0.8
  DarkenTau = 3.0
  BrightenBand = 0.15
  DarkenBand = 0.25
  AbsoluteBand = 2.0
  BrightenHold = 0.6
  DarkenHold = 3.0
  BrightenRate = 40.0
  DarkenRate = 10.0

type
  Direction = enum steady, brighter, darker
  Light* = object
    smooth*, reference*: Option[float]
    last, outsideSince: float
    outside: Direction
  Ramp* = object
    value*: Option[float]

proc toPerceptual*(fraction: float): float =
  100.0 * pow(clamp(fraction, 0.0, 1.0), 1.0 / Gamma)

proc toFraction*(perceptual: float): float =
  max(MinFraction, pow(clamp(perceptual, 0.0, 100.0) / 100.0, Gamma))

proc curve*(lux: float): float =
  # The curve is linear in log(1 + lux), including at zero lux.
  let x = log10(1.0 + (if lux > 0.0: lux else: 0.0))
  for index in 1 ..< CurvePoints.len:
    let (upperLux, upper) = CurvePoints[index]
    let x1 = log10(1.0 + upperLux)
    if x <= x1:
      let (lowerLux, lower) = CurvePoints[index - 1]
      let x0 = log10(1.0 + lowerLux)
      return lower + (upper - lower) * (x - x0) / (x1 - x0)
  CurvePoints[^1][1]

proc target*(lux, offset: float): float =
  clamp(curve(lux) + offset, 0.0, 100.0)

proc offsetFor*(userFraction, lux: float): float =
  clamp(toPerceptual(userFraction) - curve(lux), -OffsetLimit, OffsetLimit)

proc feed*(light: var Light, lux, now: float) =
  let reading = if lux > 0.0: lux else: 0.0
  if light.smooth.isNone:
    light.smooth = some(reading)
    light.reference = some(reading)
  else:
    let old = light.smooth.get()
    let elapsed = max(0.0, now - light.last)
    let tau = if reading > old: BrightenTau else: DarkenTau
    let weight = 1.0 - exp(-elapsed / tau)
    light.smooth = some(old + weight * (reading - old))
  light.last = now

proc reset*(light: var Light) =
  light = default(Light)

proc settled*(light: var Light, now: float): Option[float] =
  if light.smooth.isNone:
    return none(float)
  let reference = light.reference.get()
  let smooth = light.smooth.get()
  let up = smooth > reference * (1.0 + BrightenBand) and smooth - reference >= AbsoluteBand
  let down = smooth < reference * (1.0 - DarkenBand) and reference - smooth >= AbsoluteBand
  let direction = if up: brighter elif down: darker else: steady
  if direction == steady:
    light.outside = steady
    return light.reference
  if light.outside != direction:
    light.outside = direction
    light.outsideSince = now
  let hold = if direction == brighter: BrightenHold else: DarkenHold
  if now - light.outsideSince >= hold:
    light.reference = some(smooth)
    light.outside = steady
  light.reference

proc jump*(ramp: var Ramp, target: float) =
  ramp.value = some(target)

proc step*(ramp: var Ramp, target, elapsed: float): bool =
  if ramp.value.isNone:
    ramp.jump(target)
    return false
  let current = ramp.value.get()
  let delta = target - current
  if abs(delta) < 0.05:
    ramp.jump(target)
    return false
  let rate = if delta > 0.0: BrightenRate else: DarkenRate
  let movement = rate * max(0.0, elapsed)
  ramp.jump(if abs(delta) <= movement: target else: current + copySign(movement, delta))
  ramp.value.get() != target

proc level*(fraction: float, maximum: int): int =
  if maximum <= 1:
    return 1
  let scaled = clamp(fraction * float(maximum), 1.0, float(maximum))
  let lower = int(floor(scaled))
  let remainder = scaled - float(lower)
  # Python's round keeps half levels on the even step.
  lower + ord(remainder > 0.5 or (remainder == 0.5 and lower mod 2 != 0))
