# SPDX-License-Identifier: GPL-3.0-or-later
import std/unittest
import ../duosim/protocol

suite "duo-simctl protocol":
  test "every alias names a known posture":
    for (alias, posture) in PoseAliases:
      check posture in Postures

  test "pose aliases become posture lines":
    check translate("pose tent") == @["posture tent_right"]
    check translate("pose book") == @["posture compose"]
    check translate("  pose closed  ") == @["posture closed"]

  test "posture passes known names through":
    check translate("posture flip_p_left") == @["posture flip_p_left"]
    expect SimError: discard translate("posture sideways")

  test "hinge":
    check translate("hinge 120") == @["hinge 120"]
    check translate("hinge 92.5") == @["hinge 92.5"]
    expect SimError: discard translate("hinge 400")
    expect SimError: discard translate("hinge wide")

  test "rotate both panels gives one accel line each":
    check translate("rotate both 0") ==
      @["accel left 0.00 9.81 0.00", "accel right 0.00 9.81 0.00"]
    check translate("rotate right 90") == @["accel right 9.81 0.00 0.00"]
    expect SimError: discard translate("rotate left 45")
    expect SimError: discard translate("rotate top 90")

  test "raw accel":
    check translate("accel left 1 2 3") == @["accel left 1.00 2.00 3.00"]
    expect SimError: discard translate("accel left 1 2")

  test "comments and blank lines give nothing":
    check translate("").len == 0
    check translate("# a comment").len == 0

  test "unknown commands are refused":
    expect SimError: discard translate("dance")
