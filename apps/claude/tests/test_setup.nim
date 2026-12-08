# duo2-claude-setup: its key check (on `gpg --show-keys --with-colons`
# output) and its Claude Code launcher.
#   nim r --hints:off apps/claude/tests/test_setup.nim

import std/[os, osproc, strutils, unittest]

const
  setup = currentSourcePath().parentDir.parentDir / "duo2-claude-setup"
  good = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
  other = "0123456789ABCDEF0123456789ABCDEF01234567"
  subFpr = "FEDCBA9876543210FEDCBA9876543210FEDCBA98"

proc pub(fpr: string): string =
  "pub:-:4096:1:" & fpr[^16..^1] & ":1700000000:::-:::scESC::::::23::0:\n" &
    "fpr:::::::::" & fpr & ":\n"

proc sub(fpr: string): string =
  "sub:-:4096:1:" & fpr[^16..^1] & ":1700000000::::::e::::::23:\n" &
    "fpr:::::::::" & fpr & ":\n"

# Runs `script` in sh with the setup's functions loaded (not its commands).
proc lib(script: string, input = ""): tuple[output: string, exitCode: int] =
  putEnv("DUO2_CLAUDE_SETUP_LIB", "1")
  defer: delEnv("DUO2_CLAUDE_SETUP_LIB")
  execCmdEx("sh -c " & quoteShell(". " & quoteShell(setup) & "; " & script), input = input)

proc accepted(colons: string): bool =
  lib("key_is_anthropics", colons).exitCode == 0

suite "key check":
  test "the published key passes":
    check accepted(pub(good))
  test "its subkeys do not count as other keys":
    check accepted(pub(good) & sub(subFpr))
  test "another key fails":
    check not accepted(pub(other))
  test "a second key beside it fails":
    check not accepted(pub(good) & pub(other))
  test "nothing fails":
    check not accepted("")
  test "a key without a fingerprint fails":
    check not accepted(pub(good).splitLines()[0] & "\n")

suite "launcher":
  test "Claude Code opens in a terminal":
    let dir = getTempDir() / "duo2-claude-test-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let path = dir / "apps" / "claude-code.desktop"
    check lib("LAUNCHER=" & quoteShell(path) & "; launcher").exitCode == 0
    let entry = readFile(path)
    check "Name=Claude Code\n" in entry
    check "Exec=foot --app-id=claude-code --title=\"Claude Code\" claude\n" in entry
    check "StartupWMClass=claude-code\n" in entry

suite "wrapper":
  test "Claude Desktop starts on Wayland with the session's keyring":
    let dir = getTempDir() / "duo2-claude-wrap-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let path = dir / "bin" / "claude-desktop"
    check lib("WRAPPER=" & quoteShell(path) & "; wrapper").exitCode == 0
    let script = readFile(path)
    check script.startsWith("#!/bin/sh\n")
    check "exec /usr/bin/claude-desktop --ozone-platform=wayland " in script
    check "--password-store=gnome-libsecret \"$@\"" in script
    check fpUserExec in getFilePermissions(path)

suite "usage":
  test "an unknown command is a usage error":
    let (output, code) = execCmdEx("sh " & quoteShell(setup) & " frobnicate")
    check code == 2
    check "usage:" in output
