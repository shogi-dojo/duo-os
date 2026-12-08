## Which app a process belongs to (battery/duo2battery/classify.py, whose
## docstring explains the keys): app:<desktop id>, android:<package>,
## system:<part>, exe:<name>. Only GIO_LAUNCHED_DESKTOP_FILE is read from a
## process's environment, and nothing of it is kept but the file's name.
import std/[options, os, strutils, tables]
import sources

const PfKthread* = 0x00200000'i64

type ProcInfo* = object
  kthread*: bool
  uid*: Option[int64]
  comm*: string
  argv*: seq[string]
  cgroup*: string
  desktop*, flatpak*: Option[string]

let interpreters = block:
  var s = @["python3", "python", "sh", "bash", "dash", "perl", "linker64", "env"]
  for v in 8 ..< 20: s.add "python3." & $v
  s

let systemNames = {
  "duo-wc": "system:compositor", "duo-shell": "system:shell", "duo-lock": "system:shell",
  "squeekboard": "system:shell", "phosh-osk-stub": "system:shell",
  "pipewire": "system:audio", "pipewire-pulse": "system:audio", "wireplumber": "system:audio",
  "ModemManager": "system:telephony", "qmi-proxy": "system:telephony",
  "rmtfs": "system:telephony", "tqftpserv": "system:telephony", "qrtr-ns": "system:telephony",
  "duo2-wwan": "system:telephony", "duo2-sim": "system:telephony",
  "duo2-modem-lpm": "system:telephony", "duo2-callaudio": "system:telephony",
  "callaudiod": "system:telephony", "mmsdtng": "system:telephony",
  "duo2-touchd": "system:touch", "hexagonrpcd": "system:sensors", "duo2-ssc": "system:sensors",
  "duo-posed": "system:sensors", "iio-sensor-proxy": "system:sensors",
  "duo2-battery-stats": "system:batterystats",
  "sshd": "system:remote", "sshd-session": "system:remote", "sshd-auth": "system:remote",
  "waydroid": "android:system", "lxc-start": "android:system", "lxc-monitord": "android:system",
  "dbus-daemon": "system:session", "dconf-service": "system:session", "gvfsd": "system:session",
  "xdg-desktop-portal": "system:session", "xdg-desktop-portal-gtk": "system:session",
  "xdg-permission-store": "system:session", "xdg-document-portal": "system:session",
  "gnome-keyring-daemon": "system:session", "mpris-proxy": "system:session",
  "feedbackd": "system:session", "at-spi-bus-launcher": "system:session",
  "at-spi2-registryd": "system:session", "(sd-pam)": "system:session",
}.toTable

const
  SystemPrefixes = [("evolution-", "system:session"), ("gvfsd-", "system:session"),
                    ("gvfs-", "system:session")]
  SystemPaths = [("/usr/local/lib/duo-wc/", "system:shell")]
  ## Keys a child takes over from its parent.
  Inherited = ["app:", "android:", "system:remote", "exe:"]
  SystemDesktopDirs* = ["/usr/local/share/applications", "/usr/share/applications",
                        "/var/lib/flatpak/exports/share/applications"]

const Word = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}

proc isDesktopId*(s: string): bool =
  ## ^[A-Za-z0-9_.-]+$
  s.len > 0 and s.allCharsInSet(Word + {'.', '-'})

proc isPackage*(s: string): bool =
  ## ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+(:[A-Za-z0-9_.]+)?$
  var name = s
  let colon = s.find(':')
  if colon >= 0:
    let process = s[colon + 1 .. ^1]
    if process.len == 0 or not process.allCharsInSet(Word + {'.'}): return false
    name = s[0 ..< colon]
  let parts = name.split('.')
  if parts.len < 2 or parts[0].len == 0 or parts[0][0] notin {'A' .. 'Z', 'a' .. 'z'}:
    return false
  for p in parts:
    if p.len == 0 or not p.allCharsInSet(Word): return false
  true

proc baseName(path: string): string =
  let slash = path.rfind('/')
  if slash >= 0: path[slash + 1 .. ^1] else: path

proc procName*(comm: string, argv: openArray[string]): (string, string) =
  ## The program's name (a script's for an interpreter, else argv[0]'s
  ## basename: comm is cut at 15 characters) and its path.
  if argv.len > 0:
    let first = baseName(argv[0])
    if first in interpreters:
      let args = argv[1 .. ^1]
      for i, a in args:
        if a == "-c": break # a command string, not a script
        if a == "-m" and i + 1 < args.len: return (args[i + 1], argv[0])
        if a.startsWith("-"): continue
        return (baseName(a), a)
      return (first, argv[0])
    return ((if first.len > 0: first else: comm), argv[0])
  (comm, "")

proc systemKey(name, path: string): Option[string] =
  if name in systemNames: return some(systemNames[name])
  for (prefix, key) in SystemPrefixes:
    if name.startsWith(prefix): return some(key)
  for (prefix, key) in SystemPaths:
    if path.startsWith(prefix): return some(key)
  none(string)

proc desktopKey(path: string): Option[string] =
  var base = baseName(path)
  if base.endsWith(".desktop"): base = base[0 ..< ^8]
  if isDesktopId(base): some("app:" & base) else: none(string)

proc androidKey(argv: openArray[string], comm: string): string =
  let first = if argv.len > 0: argv[0] else: comm
  if isPackage(first): "android:" & first.split(':', 1)[0] else: "android:system"

proc classify*(info: ProcInfo, parentKey = ""): string =
  ## The key of a process from what was read about it, and its parent's key.
  if info.kthread: return "system:kernel"
  if "lxc.payload" in info.cgroup: return androidKey(info.argv, info.comm)
  if info.flatpak.isSome and info.flatpak.get.len > 0: return "app:" & info.flatpak.get
  let (name, path) = procName(info.comm, info.argv)
  let uid = info.uid.get(0)
  if name == "systemd": # PID 1, or a user's service manager
    return if uid < 1000: "system:services" else: "system:session"
  var key = systemKey(name, path)
  if key.isNone: key = systemKey(info.comm, path)
  if key.isSome: return key.get
  if info.desktop.isSome and info.desktop.get.len > 0:
    key = desktopKey(info.desktop.get)
    if key.isSome: return key.get
  for prefix in Inherited:
    if parentKey.startsWith(prefix): return parentKey
  if uid >= 1000 and name.len > 0: return "exe:" & name
  "system:services"

proc windowKey*(appId: string): Option[string] =
  ## The key a duo-wc window's app id counts its foreground time to.
  if appId.len == 0: return none(string)
  if appId.startsWith("waydroid."): return some(androidKey([appId["waydroid.".len .. ^1]], ""))
  if appId.toLowerAscii() == "waydroid": return some("android:system")
  if isDesktopId(appId): some("app:" & appId) else: none(string)

proc execProgram*(text: string): Option[string] =
  ## The program a desktop file's Exec runs: `env VAR=x prog %u` gives prog.
  var section = ""
  var execLine = ""
  for raw in text.splitLines():
    let line = raw.strip()
    if line.startsWith("["): section = line
    elif section == "[Desktop Entry]" and line.startsWith("Exec="):
      execLine = line[5 .. ^1]
      break
  if execLine.len == 0: return none(string)
  var words = execLine.replace("\"", " ").splitWhitespace()
  while words.len > 0 and (words[0] == "env" or '=' in words[0]): words.delete(0)
  if words.len > 0: some(baseName(words[0])) else: none(string)

proc windowAliases*(appId: string, dirs: openArray[string] = SystemDesktopDirs): seq[string] =
  ## The process keys a window's app may run under: app:<id>, and exe:<the
  ## program its system desktop file runs>.
  let key = windowKey(appId)
  if key.isNone: return
  result.add key.get
  if key.get.startsWith("app:"):
    for d in dirs:
      let text = read(d / (key.get[4 .. ^1] & ".desktop"))
      if text.isNone: continue
      let prog = execProgram(text.get)
      if prog.isSome and prog.get != "flatpak" and ("exe:" & prog.get) notin result:
        result.add "exe:" & prog.get
      break

proc parseFlatpakInfo*(text: string): Option[string] =
  var section = ""
  for raw in text.splitLines():
    let line = raw.strip()
    if line.startsWith("["): section = line
    elif section == "[Application]" and line.startsWith("name="):
      let v = line[5 .. ^1].strip()
      return if isDesktopId(v): some(v) else: none(string)
  none(string)

proc readEnvironVar*(path, prefix: string): Option[string] =
  let data = read(path, 256 * 1024)
  if data.isNone: return none(string)
  for item in data.get.split('\0'):
    if item.startsWith(prefix):
      let v = item[prefix.len .. ^1]
      return some(if v.len > 512: v[0 ..< 512] else: v)
  none(string)

proc readInfo*(pid: int, st: PidStat): Option[ProcInfo] =
  ## What classify needs, from /proc (none when the process is gone).
  let base = "/proc" / $pid
  var info = ProcInfo(comm: st.comm,
    kthread: (st.flags and PfKthread) != 0 or pid == 2 or st.ppid == 2)
  if info.kthread: return some(info)
  let cmdline = read(base / "cmdline", 4096)
  let status = read(base / "status")
  let cgroup = read(base / "cgroup", 512)
  if cmdline.isNone or status.isNone or cgroup.isNone: return none(ProcInfo)
  for a in cmdline.get.split('\0'):
    if a.len > 0 and info.argv.len < 16: info.argv.add a
  for line in status.get.splitLines():
    if line.startsWith("Uid:"):
      try:
        info.uid = some(parseBiggestInt(line.splitWhitespace()[1]).int64)
      except ValueError, IndexDefect:
        return none(ProcInfo)
      break
  info.cgroup = cgroup.get
  if "lxc.payload" in info.cgroup: return some(info)
  info.desktop = readEnvironVar(base / "environ", "GIO_LAUNCHED_DESKTOP_FILE=")
  let flatpak = read(base / "root" / ".flatpak-info", 8192)
  info.flatpak = if flatpak.isSome: parseFlatpakInfo(flatpak.get) else: none(string)
  some(info)
