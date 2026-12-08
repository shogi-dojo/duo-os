# SPDX-License-Identifier: GPL-3.0-or-later
## duo-simctl: move the duo-vm's pretend phone from the Mac.
##
##   duo-simctl pose tent
##   duo-simctl rotate both 90
##   duo-simctl hinge 120
##   duo-simctl -              read commands from stdin, one per line
##   duo-simctl --print pose book   only print what would be sent
##
## The commands (duosim/protocol) become the lines `duo-posed --fake` reads.
## They go to QEMU's chardev socket (vm/duo-vm.sh: virtio-serial port
## "duo.sim"), which duo-posed in the VM reads as its stdin
## (vm/overlay: duo-posed-sim.service).
## Socket: $DUO_SIM_SOCK, default /tmp/duo-vm/sim.sock.

import std/[os, net, strutils]
import duosim/protocol

proc usage() =
  stderr.writeLine "usage: duo-simctl [--print] <command ...> | -"
  stderr.writeLine "  posture <name> | pose <book|flat|laptop|tent|closed|peek|folded-left|folded-right|brochure>"
  stderr.writeLine "  hinge <deg> | rotate <left|right|both> <0|90|180|270> | accel <left|right> X Y Z"
  quit 2

proc main() =
  var args = commandLineParams()
  var printOnly = false
  if args.len > 0 and args[0] == "--print":
    printOnly = true
    args = args[1 .. ^1]
  if args.len == 0 or args[0] in ["-h", "--help"]:
    usage()

  var commands: seq[string]
  if args == @["-"]:
    for line in stdin.lines:
      commands.add line
  else:
    commands.add args.join(" ")

  var lines: seq[string]
  for c in commands:
    try:
      lines.add translate(c)
    except SimError as e:
      stderr.writeLine "duo-simctl: ", e.msg
      quit 2

  if printOnly:
    for l in lines: echo l
    return

  let path = getEnv("DUO_SIM_SOCK", "/tmp/duo-vm/sim.sock")
  let sock = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
  try:
    sock.connectUnix(path)
  except OSError as e:
    stderr.writeLine "duo-simctl: cannot reach ", path, " (is duo-vm running?): ", e.msg
    quit 1
  for l in lines:
    sock.send(l & "\n")
  sock.close()

when isMainModule:
  main()
