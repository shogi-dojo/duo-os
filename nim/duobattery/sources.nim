## What the collector reads: /proc, sysfs, debugfs, duo-wc
## (battery/duo2battery/sources.py). The parsers are pure (tests); the readers
## return none or empty when a source is missing.
import std/[algorithm, json, net, options, os, posix, strutils, tables]

const
  QcomStats* = "/sys/kernel/debug/qcom_stats"
  QcomTickHz* = 19.2e6
  Dsps* = ["adsp", "cdsp", "slpi"]
  Subsystems* = ["adsp", "cdsp", "slpi", "modem"]
  Bat* = "/sys/class/power_supply/qcom-battmgr-bat"
  Usb* = "/sys/class/power_supply/qcom-battmgr-usb"
  Panels* = [("DSI-1", "/sys/class/drm/card0-DSI-1", "/sys/class/backlight/ae94000.dsi.0"),
             ("DSI-2", "/sys/class/drm/card0-DSI-2", "/sys/class/backlight/ae96000.dsi.0")]
  WifiIf* = "wlan0"
  ModemIf* = "rmnet_ipa0"
  DrmClients* = ["/sys/kernel/debug/dri/0/clients", "/sys/kernel/debug/dri/128/clients"]
  WcAdmin* = "/run/duo-wc/admin.sock"

type
  PidStat* = object
    comm*, state*: string
    ppid*, flags*, utime*, stime*, cutime*, cstime*, threads*, start*, processor*: int64
  CpuTicks* = tuple[task, irq: int64]
  QcomStat* = object
    count*, entered*, exited*, sleep*: int64
  NetStat* = object
    up*: bool
    rxBytes*, txBytes*, rxPkts*, txPkts*: int64
  BtStat* = object
    up*: bool
    bytes*, pkts*: int64
  Battery* = object
    ## sysfs as read; a missing value is none.
    level*, chargeUah*, currentUa*, voltageUv*, usbUa*, usbUv*: Option[int64]
    status*: string
    usbOnline*: bool
  TickClock* = object
    offset*: Option[float]

var SC_CLK_TCK_VALUE {.importc: "_SC_CLK_TCK", header: "<unistd.h>".}: cint

let clkTck* = (let t = sysconf(SC_CLK_TCK_VALUE); if t > 0: t.int else: 100)

proc read*(path: string, limit = 65536): Option[string] =
  ## At most `limit` bytes of a file; none when it cannot be read.
  var f: File
  if not open(f, path):
    return none(string)
  defer: f.close()
  try:
    var buffer = newString(limit)
    let n = f.readBuffer(addr buffer[0], limit)
    buffer.setLen(n)
    some(buffer)
  except IOError:
    none(string)

proc toInt(text: string): Option[int64] =
  try:
    some(parseBiggestInt(text.strip()).int64)
  except ValueError:
    none(int64)

proc readInt*(path: string): Option[int64] =
  let t = read(path, 64)
  if t.isNone: none(int64) else: toInt(t.get)

# -- processes -----------------------------------------------------------------

proc parseStat*(text: string): PidStat =
  ## /proc/PID/stat (or task/TID/stat): the fields we use; times in ticks.
  ## Raises ValueError on a malformed line.
  let lp = text.find('(')
  let rp = text.rfind(')')
  if lp < 0 or rp < lp or rp + 2 > text.len:
    raise newException(ValueError, "not a stat line")
  let rest = text[rp + 2 .. ^1].splitWhitespace()
  if rest.len < 20:
    raise newException(ValueError, "short stat line")
  proc field(i: int): int64 = parseBiggestInt(rest[i]).int64
  PidStat(comm: text[lp + 1 ..< rp], state: rest[0], ppid: field(1), flags: field(6),
    utime: field(11), stime: field(12), cutime: field(13), cstime: field(14),
    threads: field(17), start: field(19), processor: if rest.len > 36: field(36) else: -1)

proc readPidStat*(path: string): Option[PidStat] =
  let t = read(path, 2048)
  if t.isNone or t.get.len == 0:
    return none(PidStat)
  try:
    some(parseStat(t.get))
  except ValueError:
    none(PidStat)

proc parseProcStat*(text: string): OrderedTable[int, CpuTicks] =
  ## /proc/stat: per cpu, user+nice+system and irq+softirq.
  for line in text.splitLines():
    if not line.startsWith("cpu") or line.startsWith("cpu "):
      continue
    let f = line.splitWhitespace()
    try:
      let cpu = parseInt(f[0][3 .. ^1])
      var v: seq[int64]
      for x in f[1 .. min(7, f.high)]: v.add parseBiggestInt(x).int64
      if v.len < 7: continue
      result[cpu] = (v[0] + v[1] + v[2], v[5] + v[6])
    except ValueError:
      continue

proc parseTimeInState*(text: string, tick = clkTck): OrderedTable[int, float] =
  ## cpufreq stats time_in_state: {khz: seconds} (the file counts USER_HZ ticks).
  for line in text.splitLines():
    let f = line.splitWhitespace()
    if f.len == 2:
      try:
        result[parseInt(f[0])] = parseBiggestInt(f[1]).float / tick.float
      except ValueError:
        discard

proc cpufreqPolicies*(base = "/sys/devices/system/cpu/cpufreq"): seq[tuple[dir: string, cpus: seq[int]]] =
  ## [(policy dir, [cpus])] little to big.
  var names: seq[string]
  for kind, name in walkDir(base, relative = true):
    names.add name
  names.sort()
  for n in names:
    if not n.startsWith("policy"): continue
    var cpus = read(base / n / "related_cpus")
    if cpus.isNone or cpus.get.len == 0: cpus = read(base / n / "affected_cpus")
    if cpus.isSome and cpus.get.len > 0:
      try:
        var list: seq[int]
        for c in cpus.get.splitWhitespace(): list.add parseInt(c)
        result.add (base / n, list.sorted())
      except ValueError:
        discard
  result.sort(proc (a, b: tuple[dir: string, cpus: seq[int]]): int =
    cmp(if a.cpus.len > 0: min(a.cpus) else: 99, if b.cpus.len > 0: min(b.cpus) else: 99))

# -- the subsystems' sleep (debugfs, root) ----------------------------------------

proc parseQcomStats*(text: string): Option[QcomStat] =
  ## {count, entered, exited, sleep} in ticks of the 19.2 MHz counter.
  var st: QcomStat
  var haveSleep = false
  for line in text.splitLines():
    let colon = line.find(':')
    let k = (if colon >= 0: line[0 ..< colon] else: line).strip().toLowerAscii()
    let v = toInt(if colon >= 0: line[colon + 1 .. ^1] else: "")
    if v.isNone: continue
    case k
    of "count": st.count = v.get
    of "last entered at": st.entered = v.get
    of "last exited at": st.exited = v.get
    of "accumulated duration":
      st.sleep = v.get
      haveSleep = true
    else: discard
  if haveSleep: some(st) else: none(QcomStat)

proc readQcomStats*(): OrderedTable[string, Option[QcomStat]] =
  for name in Subsystems:
    result[name] = parseQcomStats(read(QcomStats / name, 512).get(""))

proc remoteprocStates*(base = "/sys/class/remoteproc"): Table[string, bool] =
  for kind, r in walkDir(base, relative = true):
    let name = read(base / r / "name", 64).get("").strip()
    let state = read(base / r / "state", 64).get("").strip()
    if name.len > 0:
      result[name] = state == "running"

proc observe*(clock: var TickClock, bootS: float, stats: OrderedTable[string, Option[QcomStat]]) =
  ## Every seen event bounds the counter's offset from below.
  for st in stats.values:
    if st.isNone: continue
    let ev = max(st.get.entered, st.get.exited)
    if ev != 0:
      let bound = ev.float - bootS * QcomTickHz
      if clock.offset.isNone or bound > clock.offset.get:
        clock.offset = some(bound)

proc now*(clock: TickClock, bootS: float): float =
  bootS * QcomTickHz + clock.offset.get(0.0)

proc sleepTicks*(st: QcomStat, nowTicks: float): float =
  ## Total sleep so far, the sleep in progress included.
  result = st.sleep.float
  if st.entered > st.exited:
    result += max(0.0, nowTicks - st.entered.float)

# -- battery, screen, radios --------------------------------------------------------

proc readBattery*(bat = Bat, usb = Usb): Battery =
  result.level = readInt(bat / "capacity")
  result.status = read(bat / "status", 64).get("").strip()
  if result.status.len == 0: result.status = "Unknown"
  result.chargeUah = readInt(bat / "charge_counter")
  result.currentUa = readInt(bat / "current_now")
  result.voltageUv = readInt(bat / "voltage_now")
  result.usbOnline = readInt(usb / "online") == some(1'i64)
  # each read is a round trip to the ADSP: the charger's input only with a charger
  result.usbUa = if result.usbOnline: readInt(usb / "current_now") else: some(0'i64)
  result.usbUv = if result.usbOnline: readInt(usb / "voltage_now") else: some(0'i64)

proc readScreen*(): seq[tuple[lit: bool, brightness: float]] =
  ## Per panel: lit, and the brightness 0..1 (DRM connector and backlight).
  for (_, conn, bl) in Panels:
    let lit = read(conn / "dpms", 16).get("").strip() == "On"
    let b = readInt(bl / "actual_brightness")
    let m = readInt(bl / "max_brightness")
    result.add (lit, if lit and b.isSome and m.isSome and m.get != 0: b.get.float / m.get.float
                     else: 0.0)

proc readNet*(iface: string): Option[NetStat] =
  let base = "/sys/class/net" / iface
  let st = read(base / "operstate", 32).get("").strip()
  if st.len == 0:
    return none(NetStat)
  proc counter(name: string): int64 = readInt(base / "statistics" / name).get(0)
  some(NetStat(up: st in ["up", "unknown"], rxBytes: counter("rx_bytes"),
    txBytes: counter("tx_bytes"), rxPkts: counter("rx_packets"), txPkts: counter("tx_packets")))

const
  HciInfoSize* = 92
  HciGetDevInfo = 0x800448D3'u
  AfBluetooth = 31.cint
  BtProtoHci = 1.cint

proc parseHciDevInfo*(buf: openArray[byte]): BtStat =
  ## struct hci_dev_info (<H8s6sIB8sxxxIIIHHHH10I): flags at 16, stats at 52.
  template u32(at: int): int64 =
    (buf[at].int64) or (buf[at + 1].int64 shl 8) or (buf[at + 2].int64 shl 16) or
      (buf[at + 3].int64 shl 24)
  template stat(i: int): int64 = u32(52 + 4 * i)
  BtStat(up: (u32(16) and 1) != 0, bytes: stat(8) + stat(9),
    pkts: stat(4) + stat(5) + stat(6) + stat(7))

proc readBluetooth*(dev = 0): Option[BtStat] =
  when defined(linux):
    let fd = posix.socket(AfBluetooth, SOCK_RAW, BtProtoHci)
    if fd.cint < 0:
      return none(BtStat)
    defer: discard posix.close(fd)
    var buf: array[HciInfoSize, byte]
    buf[0] = byte(dev and 0xff)
    buf[1] = byte((dev shr 8) and 0xff)
    if ioctl(fd.cint, HciGetDevInfo.uint, addr buf[0]) < 0:
      return none(BtStat)
    some(parseHciDevInfo(buf))
  else:
    none(BtStat)

# -- the GPU (msm DRM fdinfo) -------------------------------------------------------

proc parseDrmClients*(text: string): OrderedTable[int, int] =
  ## debugfs dri/N/clients: {client id: opener tgid}.
  let lines = text.splitLines()
  for line in lines[min(1, lines.len) .. ^1]:
    let f = line.splitWhitespace()
    if f.len >= 3:
      try:
        result[parseInt(f[^1])] = parseInt(f[1])
      except ValueError:
        discard

proc readDrmClients*(): OrderedTable[int, int] =
  for p in DrmClients:
    for cid, pid in parseDrmClients(read(p).get("")):
      result[cid] = pid

proc parseDrmFdinfo*(text: string): Option[tuple[cid, ns, cycles: int64]] =
  ## (client id, engine ns, cycles), or none (not a DRM file).
  var cid = none(int64)
  var ns, cycles = 0'i64
  for line in text.splitLines():
    let colon = line.find(':')
    if colon < 0: continue
    let k = line[0 ..< colon]
    let v = line[colon + 1 .. ^1].strip()
    let first = v.splitWhitespace()
    case k
    of "drm-client-id":
      let n = toInt(v)
      if n.isSome: cid = n
    of "drm-engine-gpu":
      if first.len > 0: ns = toInt(first[0]).get(ns)
    of "drm-cycles-gpu":
      if first.len > 0: cycles = toInt(first[0]).get(cycles)
    else: discard
  if cid.isSome: some((cid.get, ns, cycles)) else: none(tuple[cid, ns, cycles: int64])

proc drmFds*(pid: int): seq[tuple[fd: int, cid: int64]] =
  ## The DRM files of a process, from /proc/PID/fdinfo (readable with
  ## CAP_SYS_PTRACE; /proc/PID/fd is not).
  let base = "/proc" / $pid / "fdinfo"
  for kind, fd in walkDir(base, relative = true):
    let info = parseDrmFdinfo(read(base / fd, 4096).get(""))
    if info.isSome:
      try:
        result.add (parseInt(fd), info.get.cid)
      except ValueError:
        discard

# -- duo-wc (root answers on its admin socket: we only ask get_state) --------------

proc wcState*(timeoutMs = 1000): JsonNode =
  ## duo-wc's state, or nil.
  when defined(posix):
    var s: Socket
    try:
      s = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, Protocol.IPPROTO_IP)
      s.connectUnix(WcAdmin)
      s.send("{\"id\":1,\"request\":\"get_state\"}\n")
      var buf = ""
      while not buf.endsWith("\n") and buf.len < 1 shl 20:
        let chunk = s.recv(65536, timeoutMs)
        if chunk.len == 0: break
        buf.add chunk
      let reply = parseJson(if buf.len > 0: buf else: "{}")
      result = if reply.kind == JObject: reply{"ok"} else: nil
    except CatchableError:
      result = nil
    finally:
      if s != nil: s.close()

proc at(node: JsonNode, key: string): JsonNode =
  ## A member, or null (never nil): missing keys and non-objects alike.
  if node != nil and node.kind == JObject and node.hasKey(key): node[key] else: newJNull()

proc visibleApps*(state: JsonNode): OrderedTable[string, bool] =
  ## The app ids shown on a lit panel: per output the frontmost window that
  ## is not minimized (two in a split), a spanning one on every lit panel.
  ## (An ordered set: the values are unused.)
  if state.isNil or state.kind != JObject:
    return
  var lit: seq[string]
  if state.at("lit").kind == JArray:
    for o in state["lit"]:
      if o.kind == JString and o.getStr notin lit: lit.add o.getStr
  if lit.len == 0:
    return
  var windows: seq[JsonNode]
  if state.at("windows").kind == JArray:
    for w in state["windows"]:
      if w.kind == JObject: windows.add w
  var byId: Table[string, JsonNode]
  for w in windows: byId[$w.at("id")] = w
  var splitShown: seq[string]
  if state.at("splits").kind == JArray:
    for sp in state["splits"]:
      if sp.kind == JObject and sp.at("front").getBool and sp.at("output").getStr in lit and
          sp.at("output").kind == JString:
        splitShown.add sp["output"].getStr
        if sp.at("windows").kind == JArray:
          for wid in sp["windows"]:
            let w = byId.getOrDefault($wid)
            if w != nil and not w.at("minimized").getBool and w.at("app_id").getStr.len > 0:
              result[w["app_id"].getStr] = true
  var front: OrderedTable[string, string]
  for w in windows: # back to front
    if w.at("minimized").getBool: continue
    let pl = w.at("placement")
    var outs: seq[string]
    if pl.kind == JString and pl.getStr == "span": outs = lit.sorted()
    elif pl.kind == JObject and pl.at("output").kind == JString: outs = @[pl["output"].getStr]
    for o in outs:
      if o in lit and o notin splitShown:
        front[o] = w.at("app_id").getStr
  for app in front.values:
    if app.len > 0: result[app] = true
