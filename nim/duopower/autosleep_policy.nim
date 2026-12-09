## Decisions shared by the autosleep service and its host tests.

import std/[options, strutils]

const
  HoldMaxSeconds = 24 * 3600
  HoldSlackSeconds = 300
  ChargingHoldFloor = 10
  DesignMah = 3600
  MinBatteryCheckSeconds = 120.0
  BatteryMarginFraction = 0.5
  MinDrainSampleSeconds = 600.0

type
  SleepPlan* = object
    delay, resumeGrace, awakeUntil: float
    darkSince: Option[float]
  BatteryReading* = object
    level*: Option[int]
    status*: string
    chargeMah*: Option[float]
    external*: bool

proc initSleepPlan*(delay, resumeGrace: float): SleepPlan =
  SleepPlan(delay: delay, resumeGrace: resumeGrace)

proc setDark*(plan: var SleepPlan; dark: bool; now: float) =
  if not dark:
    plan.darkSince = none(float)
  elif plan.darkSince.isNone:
    plan.darkSince = some(now)

proc resumed*(plan: var SleepPlan; now: float; holdUntil = none(float);
              grace = none(float)) =
  plan.awakeUntil = max(now + grace.get(plan.resumeGrace), holdUntil.get(0.0))
  if plan.darkSince.isSome:
    # When the screen was dark throughout suspend, apply only the resume grace.
    plan.darkSince = some(min(plan.darkSince.get, now - plan.delay))

proc due*(plan: SleepPlan): Option[float] =
  if plan.darkSince.isSome:
    return some(max(plan.darkSince.get + plan.delay, plan.awakeUntil))

proc wholeSeconds(seconds: float): string =
  result = formatFloat(seconds, ffDecimal, 0)
  result.removeSuffix('.')

proc afterResume*(now: float; resumeTime, wifiBack: Option[float];
                  grace, wifiWait: float): string =
  ## An empty reason means sleep can proceed.
  if resumeTime.isNone:
    return ""
  let sinceResume = now - resumeTime.get
  if wifiBack.isNone or wifiBack.get < resumeTime.get:
    if sinceResume < wifiWait:
      return "waiting for WiFi (" & wholeSeconds(sinceResume) &
        " s since the resume)"
    if sinceResume < wifiWait + grace:
      return "grace after the resume"
  elif now - wifiBack.get < grace:
    return "grace (WiFi back " & wholeSeconds(now - wifiBack.get) &
      " s ago)"

proc holdLeft*(until: Option[float]; now: float): float =
  if until.isSome:
    let left = until.get - now
    if left > 0 and left <= HoldMaxSeconds + HoldSlackSeconds:
      return left

proc chargingHold*(setting: string; battery: BatteryReading):
    tuple[held: bool, reason: string] =
  if setting.strip.toLowerAscii notin ["1", "yes", "on", "true"] or
      not battery.external:
    return (false, "")
  if battery.level.isSome and battery.level.get <= ChargingHoldFloor and
      battery.status notin ["Charging", "Full"]:
    return (false, "on external power, but the battery is not charging at " &
      $battery.level.get & " %: it may sleep (asleep it charges)")
  (true, "on external power (stay awake while charging)")

proc batteryLow*(battery: BatteryReading; threshold: int): bool =
  threshold > 0 and battery.level.isSome and not battery.external and
    battery.level.get <= threshold

proc batteryBound*(battery: BatteryReading; threshold: int; drainMa: float;
                   capacityMah = DesignMah): Option[float] =
  if threshold <= 0 or battery.level.isNone or battery.external:
    return none(float)
  let margin = battery.level.get - threshold
  if margin <= 0:
    return some(MinBatteryCheckSeconds)
  let hours = margin.float * capacityMah.float / 100.0 / max(1.0, drainMa)
  some(max(MinBatteryCheckSeconds, hours * 3600 * BatteryMarginFraction))

proc sleepDrain*(before, after: BatteryReading; slept: float): Option[float] =
  if slept < MinDrainSampleSeconds or before.external or after.external or
      before.chargeMah.isNone or after.chargeMah.isNone:
    return none(float)
  let drainMa = (before.chargeMah.get - after.chargeMah.get) / (slept / 3600.0)
  if drainMa >= 0 and drainMa <= 5000:
    return some(drainMa)
