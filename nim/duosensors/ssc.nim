# SPDX-License-Identifier: GPL-3.0-or-later
## Linux QRTR transport for the Qualcomm Sensor Core on the SLPI.
import std/[monotimes, options, os, posix, tables, times]
import ./[protobuf, ssc_messages]

export ssc_messages

const AfQipcrtr = 42.cint
var SockNonblock {.importc: "SOCK_NONBLOCK", header: "<sys/socket.h>".}: cint

type
  QrtrAddress {.importc: "struct sockaddr_qrtr", header: "<linux/qrtr.h>", bycopy.} = object
    family {.importc: "sq_family".}: cushort
    node {.importc: "sq_node".}: uint32
    port {.importc: "sq_port".}: uint32
  SscError* = object of CatchableError
  Client* = ref object
    fd: SocketHandle
    server: Endpoint
    transaction: uint16
    timeoutMs: int
    pending: seq[SensorEvent]
  Sensor* = object
    suid*: Suid
    attrs*: Attributes
  Datagram = tuple[source: Endpoint, data: string]

proc deadline(milliseconds: int): MonoTime =
  getMonoTime() + initDuration(milliseconds = milliseconds)

proc send(client: Client, endpoint: Endpoint, data: string) =
  var address = QrtrAddress(family: cushort(AfQipcrtr), node: endpoint.node, port: endpoint.port)
  let count = sendto(client.fd, unsafeAddr data[0], data.len, 0,
    cast[ptr SockAddr](addr address), SockLen(sizeof(address)))
  if count < 0:
    raiseOSError(osLastError())
  if count != data.len:
    raise newException(SscError, "short SSC datagram write")

proc datagram(client: Client, until: MonoTime): Option[Datagram] =
  while true:
    let now = getMonoTime()
    if now >= until:
      return none(Datagram)
    let remaining = max(1'i64, (until - now).inMilliseconds)
    var access = TPollfd(fd: cint(client.fd), events: POLLIN)
    if poll(addr access, Tnfds(1), cint(min(remaining, int64(high(cint))))) < 0:
      let error = osLastError()
      if error == OSErrorCode(EINTR):
        continue
      raiseOSError(error)
    if access.revents == 0:
      continue
    var
      source: QrtrAddress
      sourceLen = SockLen(sizeof(source))
      buffer = newString(65_536)
    let count = recvfrom(client.fd, addr buffer[0], buffer.len, 0,
      cast[ptr SockAddr](addr source), addr sourceLen)
    if count < 0:
      let error = osLastError()
      if error in [OSErrorCode(EINTR), OSErrorCode(EAGAIN)]:
        continue
      raiseOSError(error)
    buffer.setLen(count)
    return some(((source.node, source.port), buffer))

proc discover(client: Client, localNode: uint32): Endpoint =
  client.send((localNode, QrtrControlPort), lookupPacket())
  let until = deadline(client.timeoutMs)
  var found = false
  while true:
    let packet = client.datagram(until)
    if packet.isNone:
      break
    let (source, data) = packet.get()
    if source.port != QrtrControlPort or data.len < 20:
      continue
    let announcement = serverAnnouncement(data)
    if announcement.command != QrtrNewServer:
      continue
    if announcement.service == 0 and announcement.endpoint == (0'u32, 0'u32):
      break # end of the name server's lookup list
    if not found and announcement.service == SscService:
      result = announcement.endpoint
      found = true
  if not found:
    raise newException(SscError, "no SSC service (QMI 400) on QRTR: is the SLPI up?")

proc close*(client: Client) =
  if client != nil and cint(client.fd) >= 0:
    discard posix.close(cint(client.fd))
    client.fd = SocketHandle(-1)

proc openClient*(timeoutMs = 10_000): Client =
  let fd = socket(AfQipcrtr, SOCK_DGRAM or SOCK_CLOEXEC or SockNonblock, 0)
  if cint(fd) < 0:
    raiseOSError(osLastError())
  result = Client(fd: fd, timeoutMs: timeoutMs)
  try:
    var address: QrtrAddress
    var length = SockLen(sizeof(address))
    if getsockname(fd, cast[ptr SockAddr](addr address), addr length) != 0:
      raiseOSError(osLastError())
    result.server = result.discover(address.node)
  except CatchableError:
    result.close()
    raise

proc receive(client: Client, until: MonoTime): Option[Packet] =
  let packet = client.datagram(until)
  if packet.isNone:
    return none(Packet)
  let (source, data) = packet.get()
  if source.port == QrtrControlPort and data.len >= 20:
    let announcement = serverAnnouncement(data)
    if announcement.command == QrtrDelServer and announcement.endpoint == client.server:
      raise newException(SscError, "SSC service went away (SLPI restart?)")
  elif source == client.server:
    try:
      return some(decodePacket(data))
    except ValueError:
      discard # discard malformed traffic without losing the client
  some(default(Packet))

proc request*(client: Client, suid: Suid, id: uint32, payload = "",
              batchPeriod = none(uint64), passive = false, wakeup = false): uint32 =
  client.transaction = if client.transaction == high(uint16): 1'u16 else: client.transaction + 1
  let encoded = clientRequest(suid, id, payload, batchPeriod, passive, wakeup)
  client.send(client.server, frameControl(client.transaction, encoded))
  let until = deadline(client.timeoutMs)
  while true:
    let received = client.receive(until)
    if received.isNone:
      raise newException(SscError, "no QMI response to msg " & $id)
    let packet = received.get()
    case packet.kind
    of sensorReport:
      client.pending.add(packet.events)
    of controlReply:
      if packet.transaction == client.transaction:
        if packet.code != 0:
          raise newException(SscError, "QMI error " & $packet.error & " for msg " & $id)
        return packet.clientId
    of otherPacket:
      discard

proc takeEvents(client: Client, until: MonoTime): seq[SensorEvent] =
  if client.pending.len > 0:
    return move(client.pending)
  let received = client.receive(until)
  if received.isSome and received.get().kind == sensorReport:
    return received.get().events

proc events*(client: Client, timeoutMs: int): seq[SensorEvent] =
  client.takeEvents(deadline(timeoutMs))

proc waitEvent(client: Client, suid: Suid, id: uint32, until: MonoTime): Option[SensorEvent] =
  var saved: seq[SensorEvent]
  defer:
    saved.add(client.pending)
    client.pending = move(saved)
  while getMonoTime() < until:
    let batch = client.takeEvents(until)
    for index, event in batch:
      if event.suid == suid and event.id == id:
        saved.add(batch[index + 1 ..< batch.len])
        return some(event)
      saved.add(event)

proc lookup*(client: Client, dataType: string, eventTimeoutMs = -1): seq[Suid] =
  discard client.request(LookupSuid, MsgSuidReq, lookupPayload(dataType))
  let until = deadline(if eventTimeoutMs < 0: client.timeoutMs else: eventTimeoutMs)
  while getMonoTime() < until:
    let event = client.waitEvent(LookupSuid, MsgSuidEvent, until)
    if event.isNone:
      break
    let reply = decodeLookup(event.get().payload)
    if reply.dataType == dataType:
      return reply.suids

proc attributes*(client: Client, suid: Suid): Attributes =
  discard client.request(suid, MsgAttrReq)
  let event = client.waitEvent(suid, MsgAttrEvent, deadline(client.timeoutMs))
  if event.isNone:
    raise newException(SscError, "SSC sensor did not return its attributes")
  decodeAttributes(event.get().payload)

proc sensors*(client: Client, dataType: string): seq[Sensor] =
  for suid in client.lookup(dataType):
    result.add(Sensor(suid: suid, attrs: client.attributes(suid)))

proc attribute*(sensor: Sensor, number: int): Option[AttributeValue] =
  let values = sensor.attrs.getOrDefault(number)
  if values.len > 0:
    return some(values[0])

proc textAttribute*(sensor: Sensor, number: int, fallback = "?"): string =
  let value = sensor.attribute(number)
  if value.isSome and value.get().kind == attrText:
    value.get().text
  else:
    fallback

proc name*(sensor: Sensor): string =
  sensor.textAttribute(AttrName)

proc isStreaming*(sensor: Sensor): bool =
  let value = sensor.attribute(AttrStreamType)
  value.isSome and value.get().kind == attrInteger and value.get().integer == 0

proc enable*(client: Client, sensor: Sensor, rateHz = 10.0'f32,
             batchPeriod = none(uint64), wakeup = false) =
  if sensor.isStreaming():
    var payload: string
    payload.addFloat(1, rateHz)
    discard client.request(sensor.suid, MsgStdSensorConfig, payload, batchPeriod, wakeup = wakeup)
  else:
    discard client.request(sensor.suid, MsgStdOnChangeConfig, batchPeriod = batchPeriod, wakeup = wakeup)

proc disable*(client: Client, sensor: Sensor) =
  discard client.request(sensor.suid, MsgClientDisable)
