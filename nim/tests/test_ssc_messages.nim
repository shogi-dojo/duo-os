# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, options, os, strutils, tables, unittest]
import ../duosensors/[protobuf, ssc_messages]

const Fixture = currentSourcePath().parentDir() / "fixtures" / "ssc_packets.json"
let oracle = parseFile(Fixture)
const SensorId: Suid = (0x1234_5678_abcd_ef00'u64, 0xfedc_ba09_876f_4321'u64)

proc fixture(key: string): string = parseHexStr(oracle[key].getStr())

suite "SSC packet parity":
  test "QRTR lookup and server announcements use fixed little-endian words":
    check lookupPacket().toHex().toLowerAscii() == "0a00000090010000000000000000000000000000"
    check serverAnnouncement(parseHexStr("0400000090010000030000000c0000002a000000")) ==
      (QrtrNewServer, SscService, (12'u32, 42'u32))

  test "control messages match the Python encoder byte for byte":
    check frameControl(1, clientRequest(SensorId, MsgAttrReq)) == fixture("attributes")
    check frameControl(2, clientRequest(SensorId, MsgSuidReq, lookupPayload("lightfusion"))) ==
      fixture("lookup")
    var rate: string
    rate.addFloat(1, 4)
    check frameControl(high(uint16),
      clientRequest(SensorId, MsgStdSensorConfig, rate, some(250_000'u64), true, true)) ==
      fixture("batched")
    check frameControl(4, clientRequest(SensorId, MsgStdOnChangeConfig)) ==
      fixture("enableOnChange")
    check frameControl(5, clientRequest(SensorId, MsgClientDisable)) == fixture("disable")

  test "QMI responses retain the transaction, status, and client ID":
    let response = decodePacket(parseHexStr("022a0020000e00020400010025001104004e000000"))
    check response.kind == controlReply
    check (response.transaction, response.code, response.error, response.clientId) ==
      (42'u16, 1'u16, 37'u16, 78'u32)

  test "events keep their SUID and both packed and unpacked sensor readings":
    let packet = decodePacket(fixture("indication"))
    check packet.kind == sensorReport
    check packet.events.len == 2
    check packet.events[0].suid == SensorId
    check packet.events[0].id == MsgStdSensorEvent
    check packet.events[0].timestamp == 14_377
    check stdEvent(packet.events[0].payload) == (@[42.25'f32, -2.5'f32, 0.125'f32], 3)
    check packet.events[1].id == MsgHallEvent
    check hallEvent(packet.events[1].payload) == (1, 3)
    check stateEvent(parseHexStr("08ffffffffffffffffff01")) == -1

  test "lookup and typed attributes match the existing SSC client":
    check decodeLookup(fixture("lookupEvent")) == ("lightfusion", @[SensorId])
    let attrs = decodeAttributes(fixture("attributeEvent"))
    check attrs[AttrName][0].text == "Light sensor"
    check attrs[AttrRates][0].real == 4
    check attrs[AttrRates][1].real == 10
    check attrs[AttrHardwareId][0].integer == -5
    check attrs[AttrAvailable][0].boolean
    check attrs[AttrPlacement][0].items[0].real == 1.25

  test "malformed fields cannot overrun the datagram":
    for wire in ["08", "080080", "0a05ffff", "05", "0d01", "1202ff",
                 "08ffffffffffffffffff02", "0b"]:
      expect ValueError:
        discard decode(parseHexStr(wire))
    let valid = fixture("indication")
    expect ValueError:
      discard decodePacket(valid[0 ..< valid.high])
    expect ValueError:
      discard decodePacket(parseHexStr("02010020000400020400ff"))
