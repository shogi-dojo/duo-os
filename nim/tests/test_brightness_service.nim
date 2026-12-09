# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, options, os, tempfiles, unittest]
import ../duosensors/brightness_service

suite "Brightness daemon inputs and state":
  test "the compositor distinguishes lit, dark, and not yet reported":
    check powerFrom(parseJson("""{"ok":{"state":{"lit":["DSI-1"]}}}""")) == some(lit)
    check powerFrom(parseJson("""{"state":{"lit":[]}}""")) == some(dark)
    check powerFrom(parseJson("""{"state":{"lit":null}}""")) == some(dark)
    check powerFrom(parseJson("""{"state":{"other":true}}""")).isNone

  test "the existing config and state files retain their formats":
    let root = createTempDir("duo-brightness-", "")
    defer: removeDir(root)
    let config = root / "brightness.conf"
    check not readSwitch(config)
    writeFile(config, "auto = off\nother = true\n  auto = YES # local override\n")
    check readSwitch(config)
    let state = root / "state"
    check readOffset(state) == 0.0
    writeFile(state, "offset = -12.25\n")
    check readOffset(state) == -12.25
    storeOffset(state, 6.125)
    check readOffset(state) == 6.12
    check not fileExists(state & ".new")

  test "writes the same fraction to both panels with different maxima":
    let root = createTempDir("duo-backlight-", "")
    defer: removeDir(root)
    let left = root / "panel-left"
    let right = root / "panel-right"
    createDir(right)
    createDir(left)
    writeFile(left / "max_brightness", "7\n")
    writeFile(right / "max_brightness", "9\n")
    writeFile(left / "brightness", "6\n")
    writeFile(right / "brightness", "6\n")
    var lights = openBacklights(root)
    check lights.readLevel() == some((6, 7))
    lights.writeLevel(0.5)
    check readFile(left / "brightness") == "4"
    check readFile(right / "brightness") == "4"
    lights.writeLevel(0)
    check lights.readLevel() == some((1, 7))
    check openBacklights(root / "missing").readLevel().isNone
