## Read and check both release tarballs before the image builder publishes them.
import std/[os, osproc, sequtils, strutils, tables]
import tar_stream

const
  Usage = "usage: release-audit ROOTFS.tar ESP.tar USER [ALLOWED...]"
  ScanPrefixes = ["etc/", "home/", "root/", "var/lib/", "usr/local/", "opt/"]
  WifiConfig = "etc/wpa_supplicant/wpa_supplicant-wlan0.conf"
  EmptyWifiConfig = "ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev\nupdate_config=1\n"
  WifiDropin = "etc/systemd/system/wpa_supplicant@.service.d/duo2.conf"
  Wanted = "etc/systemd/system/multi-user.target.wants/"
  Sudoers = "etc/sudoers.d/"
  DpkgStatus = "var/lib/dpkg/status"
  Sources = "etc/apt/sources.list.d/openduo.sources"
  RequiredText = ["etc/machine-id", "var/lib/dbus/machine-id", "etc/duo2/gui-user",
    "etc/duo-devmode.conf", WifiConfig, WifiDropin, "etc/shadow", "etc/group", DpkgStatus, Sources]
  Packages = ["openduo-surface-duo2", "openduo-stock-surface-duo2", "openduo-archive-keyring"]
  MaxScan = 1 shl 20
  MaxConfig = 64 shl 20

type
  PatternData = object
    code, matchData: pointer
  Pattern = ref PatternData
  Member = object
    kind: char
    regular: bool
    size: int64
    link, text: string
    mode, uid, gid: int64

# The private pattern list is matched as bytes. Do not print pattern text on error.
{.push cdecl, importc.}
proc pcre2_compile_8(pattern: cstring, size: csize_t, flags: uint32,
    error: ptr cint, offset: ptr csize_t, context: pointer): pointer
proc pcre2_match_data_create_from_pattern_8(code, context: pointer): pointer
proc pcre2_match_8(code: pointer, data: cstring, size, start: csize_t, flags: uint32,
    matchData, context: pointer): cint
proc pcre2_match_data_free_8(matchData: pointer)
proc pcre2_code_free_8(code: pointer)
{.pop.}

proc `=destroy`(pattern: PatternData) =
  if pattern.matchData != nil:
    pcre2_match_data_free_8(pattern.matchData)
  if pattern.code != nil:
    pcre2_code_free_8(pattern.code)

proc compilePattern(text, source: string): Pattern =
  new result
  var error: cint
  var offset: csize_t
  result.code = pcre2_compile_8(text.cstring, text.len.csize_t, 0, addr error, addr offset, nil)
  if result.code == nil:
    fail "invalid " & source & " regex (error " & $error & ", byte " & $offset & ")"
  result.matchData = pcre2_match_data_create_from_pattern_8(result.code, nil)
  if result.matchData == nil:
    fail "cannot allocate regex match data"

proc matches(pattern: Pattern, text: string): bool =
  let status = pcre2_match_8(pattern.code, text.cstring, text.len.csize_t, 0, 0, pattern.matchData, nil)
  if status < -1:
    fail "regex match failed (error " & $status & ")"
  status >= 0

proc textMatches(text, expression: string): bool =
  compilePattern(expression, "built-in").matches(text)

proc localPatterns(): seq[Pattern] =
  # The executable is built under out-host/<platform>/ in the checkout.
  let repo = getAppDir().parentDir.parentDir
  var candidates = @[getEnv("DUO2_PERSONAL_DATA"), repo / "local.personal-data"]
  try:
    let (path, status) = execCmdEx(
      "git -C " & quoteShell(repo) & " rev-parse --path-format=absolute --git-common-dir")
    if status == 0 and path.strip.len != 0:
      candidates.add path.strip.parentDir / "local.personal-data"
  except OSError:
    discard

  for candidate in candidates:
    if candidate.len > 0 and fileExists(candidate):
      var lineNumber = 0
      for line in lines(candidate):
        inc lineNumber
        if line.len > 0 and line[0] notin {'#', '!'}:
          result.add compilePattern(line, "local.personal-data line " & $lineNumber)
      return

proc indexRoot(path: string, patterns: seq[Pattern], allowed: seq[string],
    bad: var seq[string]): OrderedTable[string, Member] =
  let stock = compilePattern(
    r"^(?:usr/lib/firmware/(?:qcom|qca|ath11k)/|(?:usr/)?lib/firmware/.*\.(?:mbn|mdt|b\d\d)$|opt/duo2-touch(?:/|$)|opt/duo2-power-profile(?:/|$)|usr/share/qcom/)|libsurfacetouch|com\.qti\.sensormodule|sns_reg|imx48\d-|imx563-",
    "stock file")
  let sshKey = compilePattern(
    r"\b(?:ssh-(?:ed25519|rsa|dss)|ecdsa-sha2-nistp\d+|sk-ssh-ed25519@openssh\.com) AAAA[0-9A-Za-z+/]{20,}",
    "SSH key")
  let input = open(path)
  defer: input.close()
  var reader = initTarReader(input)
  while true:
    let record = reader.readRecord()
    if record.isEnd:
      break
    if record.kind == 'g':
      continue
    var name = record.name
    name.removePrefix("./")
    if record.kind == '5':
      name = name.strip(leading = false, chars = {'/'})
    var member = Member(kind: record.kind, regular: record.isRegular, size: record.size, link: record.link)
    if record.kind != '5' and stock.matches(name):
      bad.add "stock file in the image: " & name

    let scan = record.isRegular and record.size < MaxScan and ScanPrefixes.anyIt(name.startsWith(it))
    let keep = record.isRegular and (name in RequiredText or name.startsWith(Sudoers))
    if scan or keep:
      if record.size > MaxConfig:
        fail "oversized configuration in the image: " & name
      for key in record.attributes.keys:
        if key.startsWith("GNU.sparse."):
          fail "unsupported sparse configuration in the image: " & name
      let contents = reader.readPayload(record)
      if keep:
        member.text = contents
      if scan and '\0' notin contents[0 ..< min(contents.len, 4096)]:
        if sshKey.matches(contents):
          bad.add "an ssh key in " & name
        var filtered = contents
        for publicText in allowed:
          if publicText.len > 0:
            filtered = filtered.replace(publicText, "")
        for pattern in patterns:
          if pattern.matches(filtered):
            bad.add "a personal pattern in " & name
            break
    else:
      reader.skipPayload(record)

    if name == WifiConfig and record.isRegular:
      member.mode = record.mode and 0o7777
      member.uid = reader.uid(record)
      member.gid = reader.gid(record)
    result[name] = member

proc configChecks(members: OrderedTable[string, Member], user: string, bad: var seq[string]) =
  for name in members.keys:
    if name.startsWith("etc/ssh/ssh_host_"):
      bad.add "an ssh host key: " & name

  if members.getOrDefault("etc/machine-id").text.strip.len > 0:
    bad.add "etc/machine-id is not empty"
  if members.hasKey("var/lib/dbus/machine-id"):
    let member = members["var/lib/dbus/machine-id"]
    if not ((member.kind == '2' and member.link in ["/etc/machine-id", "../../../etc/machine-id"]) or
        (member.regular and member.text.strip.len == 0)):
      bad.add "var/lib/dbus/machine-id holds an id (every phone would share it)"
  if members.getOrDefault("etc/duo2/gui-user").text.strip != user:
    bad.add "etc/duo2/gui-user is not " & user
  if not members.getOrDefault("etc/duo-devmode.conf").text.textMatches(r"(?m)^developer_mode\s*=\s*off\s*$"):
    bad.add "developer mode is not off (etc/duo-devmode.conf)"
  for unit in ["multi-user.target.wants/ssh.service", "sockets.target.wants/ssh.socket"]:
    if members.hasKey("etc/systemd/system/" & unit):
      bad.add "sshd is enabled (" & unit & ")"
  for unit in ["duo2-stock-import.service", "wpa_supplicant@wlan0.service"]:
    if not members.hasKey(Wanted & unit):
      bad.add unit & " is not enabled"

  let wifi = members.getOrDefault(WifiConfig)
  if not wifi.regular:
    bad.add "no " & WifiConfig
  else:
    if wifi.mode != 0o600 or wifi.uid != 0 or wifi.gid != 0:
      bad.add WifiConfig & " is not root's with mode 0600"
    if wifi.text != EmptyWifiConfig:
      bad.add WifiConfig & " is not the release's empty configuration"
  if not members.getOrDefault(WifiDropin).text.textMatches(r"(?m)^UMask=0077$"):
    bad.add "no UMask=0077 for wpa_supplicant@ (" & WifiDropin &
      "): a saved network's key would be readable"

proc accessChecks(members: OrderedTable[string, Member], user: string, bad: var seq[string]) =
  for name in ["home/duo2admin/.ssh/authorized_keys", "etc/ssh/authorized_keys.d/" & user]:
    if members.getOrDefault(name).size != 0:
      bad.add name & " is not empty"
  for line in members.getOrDefault("etc/shadow").text.splitLines:
    let fields = line.split(':')
    if fields.len > 1 and fields[1].len > 0 and fields[1][0] notin {'!', '*'}:
      bad.add "a password is set in etc/shadow for " & fields[0]
  for line in members.getOrDefault("etc/group").text.splitLines:
    let fields = line.split(':')
    if fields.len > 3 and fields[0] in ["sudo", "wheel", "admin", "root"] and user in fields[3].split(','):
      bad.add user & " is in the group " & fields[0]
  let unrestricted = compilePattern(r"NOPASSWD:\s*ALL\b", "sudoers")
  for name, member in members:
    if name.startsWith(Sudoers) and member.regular:
      for line in member.text.splitLines:
        let rule = line.strip()
        if rule.startsWith(user & " ") and unrestricted.matches(rule):
          bad.add user & " may run anything as root (" & name & ")"

proc packageChecks(members: OrderedTable[string, Member], bad: var seq[string]) =
  let status = members.getOrDefault(DpkgStatus).text
  for package in Packages:
    if not status.textMatches("(?m)^Package: " & package & r"\nStatus: install ok installed$"):
      bad.add package & " is not installed"
  if not members.getOrDefault(Sources).text.textMatches(r"(?m)^URIs: https://"):
    bad.add "no https openduo.sources"
  for name in members.keys:
    if name.startsWith("boot/efi/") and name != "boot/efi/":
      bad.add "files under boot/efi/ in the root (they belong on the ESP)"
      break

proc espChecks(path: string, bad: var seq[string]): seq[string] =
  let input = open(path)
  defer: input.close()
  let entryName = compilePattern(r"^loader/entries/openduo-.*\.conf$", "ESP entry")
  let imageName = compilePattern(r"^openduo/[^/]+/Image$", "ESP image")
  var imageFound = false
  var reader = initTarReader(input)
  while true:
    let record = reader.readRecord()
    if record.isEnd:
      break
    if record.kind == 'g':
      continue
    var name = record.name
    name.removePrefix("./")
    if entryName.matches(name):
      result.add name
    if imageName.matches(name):
      imageFound = true
    reader.skipPayload(record)
  if result.len == 0:
    bad.add "no packaged kernel entry on the ESP"
  for name in result:
    if '+' in name.extractFilename:
      bad.add "the kernel entry is not blessed: " & name
  if not imageFound:
    bad.add "no packaged kernel Image on the ESP"

proc audit(root, esp, user: string, allowed: seq[string]): int =
  let patterns = localPatterns()
  var bad: seq[string]
  if patterns.len == 0:
    bad.add "no local.personal-data: the personal patterns were not checked"
  let members = indexRoot(root, patterns, allowed, bad)
  members.configChecks(user, bad)
  members.accessChecks(user, bad)
  members.packageChecks(bad)
  let entries = espChecks(esp, bad)
  for finding in bad:
    echo "release-audit: FAIL: ", finding
  if bad.len > 0:
    return 1
  echo "release-audit: ok (", members.len, " files, user ", user, ", ", entries.join(", "), ")"

if paramCount() < 3:
  quit Usage
try:
  let args = commandLineParams()
  quit audit(args[0], args[1], args[2], args[3 .. ^1])
except IOError, OSError, ValueError:
  quit "release-audit: FAIL: " & getCurrentExceptionMsg()
