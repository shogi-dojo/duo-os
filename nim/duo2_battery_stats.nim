## duo2-battery-stats: battery usage estimates (duobattery/collector.nim).
##
##   duo2-battery-stats run           the collector (duo2-battery-stats.service)
##   duo2-battery-stats report [DB]   the report from a store, to stdout
##
## Signals: SIGUSR1 = sample, store and write the report now (Duo Settings,
## through duo-settings-helper battery refresh); SIGUSR2 = clear the usage
## history; SIGHUP = sample now (the sleep hook, after a suspend);
## SIGRTMIN+1 = sample and store now (the sleep hook, before a suspend);
## SIGTERM = sample, store, exit.
##
## DUO2_BATTERY_DB and DUO2_BATTERY_RUN move the store and the run directory
## (tests only; the service uses the defaults).
import std/[json, os, posix, strutils, times]
import std/[options, tables]
import duobattery/[collect, collector, model, profile, store]

var SIGRTMIN_VALUE {.importc: "SIGRTMIN", header: "<signal.h>".}: cint

let storeSig = SIGRTMIN_VALUE + 1
var wakeWrite: cint = -1
var pendingSignals: uint64 # bit per signal number; set by the handler only

proc onSignal(sig: cint) {.noconv.} =
  # async-signal-safe: an atomic or and a write(2)
  discard atomicFetchOr(addr pendingSignals, 1'u64 shl sig.uint64, ATOMIC_SEQ_CST)
  var b = 1'u8
  discard posix.write(wakeWrite, addr b, 1)

proc take(sig: cint): bool =
  let bit = 1'u64 shl sig.uint64
  (atomicFetchAnd(addr pendingSignals, not bit, ATOMIC_SEQ_CST) and bit) != 0

proc isSet(sig: cint): bool =
  (atomicLoadN(addr pendingSignals, ATOMIC_SEQ_CST) and (1'u64 shl sig.uint64)) != 0

var lastError = -1e9

proc guarded(what: string, step: proc ()) =
  ## Run one step; an unexpected error is logged (at most once a minute) and
  ## the collector goes on with the next one.
  try:
    step()
  except CatchableError as e:
    let now = monoBoot()[0]
    if now - lastError >= 60:
      lastError = now
      log("error (going on):", what & ": " & e.msg.splitLines()[0])

proc run(): int =
  discard umask(0o027)
  let runDir = getEnv("DUO2_BATTERY_RUN", RunDir)
  let c = newCollector(getEnv("DUO2_BATTERY_DB", DbPath), runDir / "report.json")
  let sampled = runDir / "sampled"
  var fds: array[2, cint]
  if pipe(fds) != 0:
    raiseOSError(osLastError())
  for fd in fds:
    discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
    discard fcntl(fd, F_SETFD, FD_CLOEXEC)
  wakeWrite = fds[1]
  var action: Sigaction
  action.sa_handler = onSignal
  discard sigemptyset(action.sa_mask)
  action.sa_flags = SA_RESTART
  for sig in [SIGUSR1, SIGUSR2, SIGHUP, storeSig, SIGTERM, SIGINT]:
    if sigaction(sig, action, nil) != 0:
      raiseOSError(osLastError())
  c.sample() # the baselines
  var (mono, boot) = monoBoot()
  var t = initTimers(mono, boot)
  log("running:", $c.profile.clusters.len, "clusters, power figures",
    if c.profile.table.len > 0: "from power_profile.xml" else: "assumed (no power_profile.xml)")
  while true:
    (mono, boot) = monoBoot()
    var readSet: TFdSet
    FD_ZERO(readSet)
    FD_SET(fds[0], readSet)
    let wait = t.timeout(mono, boot)
    var tv = Timeval(tv_sec: posix.Time(wait.int), tv_usec: Suseconds(((wait - wait.int.float) * 1e6).int))
    discard select(fds[0] + 1, addr readSet, nil, nil, addr tv) # EINTR: look at the flags
    var drain: array[64, byte]
    while posix.read(fds[0], addr drain[0], drain.len) > 0: discard
    if isSet(SIGTERM) or isSet(SIGINT):
      guarded("sample", proc () = c.sample(forceClose = true))
      guarded("store", proc () = c.flush())
      log("stopped")
      c.close()
      return 0
    if take(SIGUSR2):
      guarded("clear", proc () = c.clear())
      guarded("report", proc () = c.writeReport())
      log("usage history cleared")
    if take(SIGUSR1):
      guarded("sample", proc () = c.sample(forceClose = true))
      guarded("store", proc () = c.flush())
      guarded("report", proc () = c.writeReport())
      (mono, boot) = monoBoot()
      t.sampled(mono)
      t.stored(boot)
      continue
    if take(storeSig):
      # a suspend comes: what is in memory goes to disk first
      discard take(SIGHUP)
      guarded("sample", proc () = c.sample())
      guarded("store", proc () = c.flush())
      touch(sampled)
      (mono, boot) = monoBoot()
      t.sampled(mono)
      t.stored(boot)
      continue
    if take(SIGHUP):
      guarded("sample", proc () = c.sample())
      touch(sampled)
      t.sampled(monoBoot()[0])
      continue # a store due after a long sleep comes next round
    (mono, boot) = monoBoot()
    let (step, storeDue) = t.due(mono, boot)
    case step
    of stepSample:
      guarded("sample", proc () = c.sample())
      t.sampled(mono)
    of stepPoll:
      guarded("poll", proc () = c.poll())
      t.polled(mono)
    of stepNone: discard
    if storeDue:
      if c.grouper.group.isSome and c.grouper.group.get.kind != kindBattery:
        guarded("close group", proc () = c.grouper.closeGroup())
      guarded("store", proc () = c.flush())
      t.stored(boot)

proc report(path: string): int =
  try:
    let p = loadProfile()
    # as the Python CLI did: no live state, no calibration scales
    let context = %*{"now": epochTime(), "open_periods": [], "collector": nil,
      "capacity_mah": p.capacityMah(), "profile": p.summary(), "scales": nil, "status": nil}
    echo pretty(buildReportFile(path, context), 1)
    0
  except IOError, ValueError, KeyError:
    log(getCurrentExceptionMsg())
    1

let args = commandLineParams()
if args == @["run"]:
  quit run()
elif args.len in 1 .. 2 and args[0] == "report":
  quit report(if args.len == 2: args[1] else: DbPath)
else:
  stderr.writeLine "usage: duo2-battery-stats run | report [DB]"
  quit 2
