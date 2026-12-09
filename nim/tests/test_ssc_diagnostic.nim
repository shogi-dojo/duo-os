# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, options, os, strutils, unittest]
import ../duosensors/[protobuf, ssc, ssc_diagnostic]

const Fixture = currentSourcePath().parentDir() / "fixtures" / "ssc_packets.json"
let packets = parseFile(Fixture)

suite "SSC diagnostic commands":
  test "list accepts an optional sensor type list and verbose attributes":
    let defaults = parseArguments(["list"])
    check defaults.command == listSensors
    check defaults.types.len == 0
    let verbose = parseArguments(["list", "accel", "--verbose", "gyro"])
    check verbose.verbose
    check verbose.types == @["accel", "gyro"]

  test "watch accepts inline and separate rate and time values":
    let watch = parseArguments(["watch", "lightfusion:0", "-r4", "--time=0.5", "hall"])
    check watch.command == watchSensors
    check watch.rate == 4.0
    check watch.seconds == 0.5
    check watch.types == @["lightfusion:0", "hall"]
    check parseArguments(["watch", "--rate", "9.0", "--", "gyro"]).rate == 9.0

  test "wait preserves service defaults and timeout override":
    check parseArguments(["wait", "accel", "hall"]).seconds == 60.0
    let wait = parseArguments(["wait", "-t", "120", "accel"])
    check wait.command == waitSensors
    check wait.seconds == 120.0
    check wait.types == @["accel"]

  test "validate options before opening a sensor client":
    check parseArguments(["watch", "--help"]).command == showHelp
    for args in [@[], @["none"], @["watch"], @["list", "-t", "1"],
                 @["wait", "--rate", "5", "accel"], @["wait", "-t", "inf", "accel"]]:
      expect ValueError:
        discard parseArguments(args)

  test "indexed selection preserves default all and negative indexing":
    check parseSelection("accel") == ("accel", none(int))
    check parseSelection("accel:") == ("accel", none(int))
    check parseSelection("accel:0") == ("accel", some(0))
    check parseSelection("accel:-1") == ("accel", some(-1))
    check tupleIndex(-1, 2) == 1
    expect CatchableError:
      discard tupleIndex(2, 2)
    expect CatchableError:
      discard tupleIndex(-3, 2)

  test "synthetic sensor attributes keep the diagnostic display fields":
    let attrs = parseHexStr(packets["attributeEvent"].getStr())
    let sensor = Sensor(attrs: decodeAttributes(attrs))
    check describe(sensor) ==
      "Light sensor (?, ?, vendor None, hw_id -5, rigid body None, available True, rates [4.0, 10.0])"

  test "known event kinds render decoded values":
    let packet = decodePacket(parseHexStr(packets["indication"].getStr()))
    check describeEvent(packet.events[0]) == "data 42.250 -2.500 0.125 status 3"
    check describeEvent(packet.events[1]) == "hall near status 3"
    check describeEvent(SensorEvent(id: MsgPostureEvent, payload: "\x08\x03")) == "posture 3 (read)"
    check describeEvent(SensorEvent(id: MsgDeviceOrientEvent, payload: "\x08\x02")) == "device orientation 2"
    check describeEvent(SensorEvent(id: MsgPhysicalConfigEvent, payload: "\x0d\x00\x00\x80\x40")) ==
      "physical config: rate [4.0]"

  test "registry groups decode nested, signed, and string values":
    let registry = decode(parseHexStr("1a160a0467726f75520e1a0c0a056c6162656c5a037965731a100a036f666668ffffffffffffffffff01"))
    check registryLines(registry) == @["  grou:", "    label = 'yes'", "  off = -1"]
    check parseArguments(["registry", "group.config"]).command == readRegistry
