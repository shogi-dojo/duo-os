## Replay the pure decisions from power/tests/test_autosleep.py.

import std/[options, os, tempfiles, unittest]
import ../duopower/[autosleep_inputs, autosleep_policy]

proc battery(level: int; external = false; status = "Discharging"): BatteryReading =
  BatteryReading(level: some(level), status: status, external: external)

suite "autosleep timing":
  test "darkness starts one delay and lighting starts it over":
    var plan = initSleepPlan(20, 10)
    plan.setDark(false, 0)
    check plan.due.isNone
    plan.setDark(true, 100)
    plan.setDark(true, 105)
    check plan.due == some(120.0)
    plan.setDark(false, 110)
    plan.setDark(true, 130)
    check plan.due == some(150.0)

  test "resume during darkness applies the grace, alarm or explicit wake grace":
    var plan = initSleepPlan(20, 10)
    plan.setDark(true, 499)
    plan.resumed(500)
    check plan.due == some(510.0)
    plan.resumed(510, holdUntil = some(700.0))
    check plan.due == some(700.0)
    plan.setDark(false, 710)
    plan.setDark(true, 720)
    check plan.due == some(740.0)
    plan.resumed(730, grace = some(0.0))
    check plan.due == some(730.0)

  test "WiFi wait ignores earlier replies and grace ends at the boundary":
    let resume = some(100.0)
    check afterResume(100, none(float), none(float), 15, 45) == ""
    check afterResume(110, resume, none(float), 15, 45) ==
      "waiting for WiFi (10 s since the resume)"
    check afterResume(110, resume, some(50.0), 15, 45) ==
      "waiting for WiFi (10 s since the resume)"
    check afterResume(110, resume, some(104.0), 15, 45) ==
      "grace (WiFi back 6 s ago)"
    check afterResume(119, resume, some(104.0), 15, 45) == ""
    check afterResume(110.5, resume, none(float), 15, 45) ==
      "waiting for WiFi (10 s since the resume)"
    check afterResume(145, resume, none(float), 15, 45) == "grace after the resume"
    check afterResume(160, resume, none(float), 15, 45) == ""

  test "timed holds expire and reject timestamps too far ahead":
    let now = 1_000_000.0
    check holdLeft(none(float), now) == 0
    check holdLeft(some(now + 7200), now) == 7200
    check holdLeft(some(now), now) == 0
    check holdLeft(some(now - 5), now) == 0
    check holdLeft(some(now + 86700), now) == 86700
    check holdLeft(some(now + 86701), now) == 0
    check holdLeft(some(NaN), now) == 0

suite "autosleep battery policy":
  test "poweroff requires the threshold and a reading on battery power":
    check battery(3).batteryLow(3)
    check battery(0).batteryLow(3)
    check not battery(4).batteryLow(3)
    check not battery(1, external = true).batteryLow(3)
    check not battery(1).batteryLow(0)
    check not BatteryReading().batteryLow(3)

  test "external power holds unless the source is too weak at low charge":
    let held = (true, "on external power (stay awake while charging)")
    check chargingHold("on", battery(5, true, "Charging")) == held
    check chargingHold("on", battery(10, true, "Full")) == held
    check chargingHold("on", battery(11, true)) == held
    check chargingHold("on", BatteryReading(external: true)) == held
    check chargingHold(" YES ", battery(80, true, "Not charging")) == held
    check chargingHold("on", battery(8, true)) ==
      (false, "on external power, but the battery is not charging at 8 %: it may sleep (asleep it charges)")
    check not chargingHold("on", battery(10, true, "Not charging")).held
    check chargingHold("on", battery(50)) == (false, "")
    for setting in ["no", "0", "false", "OFF"]:
      check chargingHold(setting, battery(50, true)) == (false, "")

  test "battery check intervals track charge margin and drain, with a floor":
    check abs(battery(15).batteryBound(3, 300).get - 2592.0) < 1e-9
    check abs(battery(5).batteryBound(3, 300).get - 432.0) < 1e-9
    check abs(battery(4).batteryBound(3, 300).get - 216.0) < 1e-9
    check battery(3).batteryBound(3, 300) == some(120.0)
    check battery(4).batteryBound(3, 5000) == some(120.0)
    check battery(15).batteryBound(3, 600).get < battery(15).batteryBound(3, 300).get
    check battery(10, true).batteryBound(3, 300).isNone
    check BatteryReading().batteryBound(3, 300).isNone
    check battery(10).batteryBound(0, 300).isNone

  test "repeated battery wakes leave charge even at twice the estimated drain":
    var level = 33.0
    for _ in 1..1000:
      if level <= 3:
        break
      let interval = battery(level.int).batteryBound(3, 300).get
      level -= interval / 3600.0 * 600 / 36.0
      check level > 0.4
    check level <= 3

  test "drain needs plausible counters on both ends of a long sleep":
    var before = BatteryReading(chargeMah: some(1500.0))
    var after = BatteryReading(chargeMah: some(1470.0))
    check before.sleepDrain(after, 600) == some(180.0)
    check before.sleepDrain(after, 599).isNone
    before.external = true
    check before.sleepDrain(after, 600).isNone
    before.external = false
    after.external = true
    check before.sleepDrain(after, 600).isNone
    after.external = false
    check BatteryReading().sleepDrain(after, 600).isNone
    after.chargeMah = some(1520.0)
    check before.sleepDrain(after, 3600).isNone
    after.chargeMah = some(0.0)
    check before.sleepDrain(after, 600).isNone

proc writeSupply(root, name: string; fields: openArray[(string, string)]) =
  let path = root / name
  createDir(path)
  for (key, value) in fields:
    writeFile(path / key, value & "\n")

suite "autosleep file inputs":
  test "the first available battery is read in name order through sysfs links":
    let root = createTempDir("duo-autosleep-", "")
    defer: removeDir(root)
    let sysfs = root / "power_supply"
    createDir(sysfs)
    writeSupply(root, "device", [("type", "Battery"), ("capacity", "14"),
      ("status", "Discharging"), ("charge_counter", "601000")])
    createSymlink(root / "device", sysfs / "c-battery")
    writeSupply(sysfs, "a-absent", [("type", "Battery"), ("present", "0"),
      ("capacity", "91")])
    writeSupply(sysfs, "b-unreadable", [("type", "Battery"), ("capacity", "unknown")])
    writeSupply(sysfs, "d-present", [("type", "Battery"), ("capacity", "50")])
    writeSupply(sysfs, "unknown", [("type", "Unknown"), ("online", "1")])

    check readBattery(sysfs) == BatteryReading(level: some(14),
      status: "Discharging", chargeMah: some(601.0))
    check readBattery(root / "missing") == BatteryReading()

  test "chargers report external power before battery status catches up":
    let root = createTempDir("duo-autosleep-", "")
    defer: removeDir(root)
    writeSupply(root, "bat", [("type", "Battery"), ("capacity", "2"),
      ("status", "Discharging")])
    for kind in ["USB", "Mains", "Wireless"]:
      writeSupply(root, "charger", [("type", kind), ("online", "1")])
      let reading = readBattery(root)
      check reading.external
      check reading.chargeMah.isNone
      check not reading.batteryLow(3)

    writeFile(root / "charger" / "online", "0\n")
    check readBattery(root).batteryLow(3)
    for status in ["Charging", "Full"]:
      writeFile(root / "bat" / "status", status & "\n")
      check readBattery(root).external
    removeFile(root / "bat" / "capacity")
    check readBattery(root).level.isNone

  test "hold file takes the first token of the first line":
    let root = createTempDir("duo-autosleep-", "")
    defer: removeDir(root)
    let path = root / "hold-until"
    check readHoldUntil(path).isNone
    writeFile(path, "  1000.5 trailing\n# expiry comment\n")
    check readHoldUntil(path) == some(1000.5)
    for malformed in ["", "\n", "soon\n", "# comment\n1000\n", "nan", "inf", "-inf"]:
      writeFile(path, malformed)
      check readHoldUntil(path).isNone
