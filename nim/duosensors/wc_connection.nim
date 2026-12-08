# SPDX-License-Identifier: GPL-3.0-or-later
## duo-wc's admin socket and reconnectable state subscription.
import std/[json, nativesockets, net, os, posix, strutils]
import ./posture_policy

const
  ReconnectDelay = 2.0
  RequestTimeout = 3000
  MaxFrame = 1024 * 1024

type
  WcConnection* = object
    path: string
    dryRun*: bool
    sequence: int
    stream: Socket
    partial: string
    reconnectAt: float
    snapshot*: JsonNode
    generation*: int

proc initWcConnection*(path: string, dryRun: bool): WcConnection =
  WcConnection(path: path, dryRun: dryRun)

proc connect(path: string, buffered: bool): Socket =
  result = newSocket(net.AF_UNIX, net.SOCK_STREAM, net.IPPROTO_IP, buffered = buffered)
  try:
    # A full UNIX socket backlog can block connect() even though the server
    # is local. Give the compositor another chance on the next iteration.
    result.getFd().setBlocking(false)
    result.connectUnix(path)
  except CatchableError:
    result.close()
    raise

proc call*(connection: var WcConnection, methodName: string, params: JsonNode = nil): JsonNode =
  inc connection.sequence
  let request = %*{"id": connection.sequence, "request": methodName}
  if params != nil:
    for key, value in params.pairs:
      request[key] = value
  let socket = connect(connection.path, buffered = true)
  defer: socket.close()
  socket.send($request & "\n")
  # recvLine manages its own read deadline.
  let reply = parseJson(socket.recvLine(RequestTimeout, maxLength = MaxFrame))
  if reply.kind == JObject and reply.hasKey("error"):
    let error = reply["error"]
    let message = if error.kind == JString: error.getStr() else: $error
    raise newException(IOError, "duo-wc " & methodName & ": " & message)
  result = reply{"ok"}

proc describeRequest(methodName: string, params: JsonNode): string =
  result = methodName
  if params != nil:
    for key, value in params.pairs:
      result.add(" " & key & "=" & (if value.kind == JString: value.getStr() else: $value))

proc act*(connection: var WcConnection, methodName: string, params: JsonNode) =
  let description = describeRequest(methodName, params)
  echo (if connection.dryRun: "would: " else: "do: "), description
  stdout.flushFile()
  if not connection.dryRun:
    discard connection.call(methodName, params)

proc close*(connection: var WcConnection) =
  if connection.stream != nil:
    connection.stream.close()
  connection.stream = nil
  connection.partial.setLen(0)
  connection.snapshot = nil

proc refresh*(connection: var WcConnection, now: float) =
  if connection.stream == nil:
    if now < connection.reconnectAt:
      return
    connection.reconnectAt = now + ReconnectDelay
    try:
      connection.stream = connect(connection.path, buffered = false)
      connection.stream.send("{\"id\":1,\"request\":\"subscribe\"}\n")
    except CatchableError:
      connection.close()
      return

  try:
    var buffer = newString(16_384)
    # Bound one refresh even if an unrelated stream event floods the socket.
    for _ in 0 ..< 64:
      let count = recv(connection.stream.getFd(), addr buffer[0], buffer.len, 0)
      if count == 0:
        raise newException(IOError, "duo-wc event stream closed")
      if count < 0:
        let error = osLastError()
        if error in [OSErrorCode(EAGAIN), OSErrorCode(EWOULDBLOCK)]:
          return
        if error == OSErrorCode(EINTR):
          continue
        raiseOSError(error)
      connection.partial.add(buffer[0 ..< count])
      var first = 0
      while true:
        let ending = connection.partial.find('\n', first)
        if ending < 0:
          break
        if ending - first > MaxFrame:
          raise newException(IOError, "duo-wc event exceeds the frame limit")
        if ending > first:
          let state = streamState(parseJson(connection.partial[first ..< ending]))
          if state != nil:
            if connection.snapshot == nil:
              inc connection.generation
            connection.snapshot = state
        first = ending + 1
      if first > 0:
        connection.partial = connection.partial[first ..< connection.partial.len]
      if connection.partial.len > MaxFrame:
        raise newException(IOError, "duo-wc event exceeds the frame limit")
  except CatchableError:
    if connection.snapshot != nil:
      echo "duo-wc event stream lost; polling until it is back"
      stdout.flushFile()
    connection.close()
    connection.reconnectAt = now + ReconnectDelay
