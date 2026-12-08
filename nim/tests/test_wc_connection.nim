# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, net, os, tempfiles, unittest]
import ../duosensors/wc_connection

suite "duo-wc admin state subscription":
  test "buffers partial frames, ignores unrelated events, and reports a reconnect":
    let root = createTempDir("duo-wc-", "", dir = "/tmp")
    defer: removeDir(root)
    let path = root / "admin.sock"
    let listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
    defer: listener.close()
    listener.bindUnix(path)
    listener.listen()
    var connection = initWcConnection(path, dryRun = false)
    defer: connection.close()

    connection.refresh(0.0)
    var client: owned Socket
    listener.accept(client)
    let subscription = parseJson(client.recvLine(500))
    check subscription["request"].getStr() == "subscribe"
    client.send("{\"id\":1,\"ok\":{\"state\":")
    connection.refresh(0.1)
    check connection.snapshot.isNil
    check connection.generation == 0

    client.send("{\"lit\":[\"DSI-1\"],\"pose\":\"dual\"}}}\n")
    client.send("{\"event\":\"volume_key\",\"state\":\"pressed\"}\n")
    connection.refresh(0.2)
    check connection.snapshot{"pose"}.getStr() == "dual"
    check connection.generation == 1

    client.send("{\"event\":\"state\",\"state\":{\"lit\":[],\"blanked\":true}}\n")
    connection.refresh(0.3)
    check connection.snapshot{"blanked"}.getBool()
    check connection.generation == 1
    client.close()
    connection.refresh(0.4)
    check connection.snapshot.isNil
    connection.refresh(1.4)
    check connection.snapshot.isNil

    connection.refresh(2.5)
    listener.accept(client)
    defer: client.close()
    check parseJson(client.recvLine(500))["request"].getStr() == "subscribe"
    client.send("{\"ok\":{\"state\":{\"pose\":\"single DSI-2\"}}}\n")
    connection.refresh(2.6)
    check connection.generation == 2
    check connection.snapshot{"pose"}.getStr() == "single DSI-2"

  test "dry-run actions do not require or connect to a compositor":
    var connection = initWcConnection("/nonexistent/duo-wc-admin.sock", dryRun = true)
    connection.act("set_rotation", %*{"output": "DSI-1", "rotation": 90})
    check connection.generation == 0
