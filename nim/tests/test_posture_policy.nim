# SPDX-License-Identifier: GPL-3.0-or-later
import std/[json, options, os, tables, unittest]
import ../duosensors/[posture_observations, posture_policy]

const Fixture = currentSourcePath().parentDir() / "fixtures" / "posture_policy.json"
let trace = parseFile(Fixture)

proc text(node: JsonNode): Option[string] =
  if node.kind != JNull: some(node.getStr()) else: none(string)

proc number(node: JsonNode): Option[float] =
  if node.kind != JNull: some(node.getFloat()) else: none(float)

proc integer(node: JsonNode): Option[int] =
  if node.kind != JNull: some(node.getInt()) else: none(int)

proc accel(node: JsonNode): Accel = (node[0].getFloat(), node[1].getFloat(), node[2].getFloat())

suite "Posture policy":
  test "rotation quadrants, level cutoff, and hysteresis match the Python policy":
    for row in trace["rotations"]:
      check rotationCandidate(some(accel(row[0])), integer(row[1])) == integer(row[2])
    check rotationCandidate(none(Accel), some(90)).isNone
    check tilt((0.0, 0.0, Gravity)) == 0.0
    check tilt((0.0, Gravity, 0.0)) == 1.0

  test "hinge estimates and their inverse agree with the Python policy":
    for row in trace["hinge"]:
      let left = some(accel(row[0]))
      let right = some(accel(row[1]))
      let expected = number(row[2])
      let actual = hingeFromAccels(left, right)
      if expected.isNone:
        check actual.isNone
      else:
        check abs(actual.get() - expected.get()) < 1e-8
        check abs(hingeFromAccels(right, left).get() - (360.0 - expected.get())) < 1e-8

  test "hinge bands keep their current class near the cutoffs or without a reading":
    var hinge = initHinge()
    for (input, expected) in [(3.0, "closed"), (15.0, "closed"), (20.0, "peek"),
                              (180.0, "open"), (218.0, "open"), (240.0, "convex"),
                              (355.0, "flipped")]:
      check hinge.classify(some(input)) == some(expected)
    check hinge.classify(none(float)) == some("flipped")
    check poseFromHinge(some("closed"), "DSI-1") == some("blank")
    check poseFromHinge(some("open"), "DSI-1") == some("dual")
    check poseFromHinge(some("flipped"), "DSI-2") == some("single DSI-2")
    check poseFromHinge(some("peek"), "DSI-1").isNone

  test "all posture and panel choices match the existing matrix":
    for row in trace["map"]:
      var outputs = {"left": "DSI-1", "right": "DSI-2"}.toTable()
      if row[1].kind != JNull:
        outputs["active"] = row[1].getStr()
      let pose = poseFromPosture(row[0].getStr(), outputs)
      check panelOverride(pose, row[2].getStr(), outputs) == text(row[3])
    let outputs = {"left": "DSI-1", "right": "DSI-2"}.toTable()
    check poseFromPosture("open_dlm", outputs, {"open_dlm": "span"}.toTable()) == some("span")
    check poseFromPosture("read", outputs, {"read": "keep"}.toTable()).isNone
    check panelOverride(none(string), "left", outputs).isNone
    check panelOverride(some("dual"), "sideways", outputs) == some("dual")

  test "debouncing and smoothing match the recorded Python values":
    var filter = initDebounce[string](0.5)
    for row in trace["debounce"]:
      check filter.feed(text(row[1]), row[0].getFloat()) == text(row[2])
    check filter.value == some("single DSI-2")
    var smooth: Smooth
    for row in trace["smoothed"]:
      let current = smooth.feed(accel(row[0]))
      let expected = accel(row[1])
      check abs(current.x - expected.x) < 1e-9
      check abs(current.y - expected.y) < 1e-9
      check abs(current.z - expected.z) < 1e-9
    smooth.reset()
    check smooth.value.isNone

  test "the clearer panel faces the user and an upright panel sets rotation":
    var samples = {"DSI-1": some((0.0, 0.0, Gravity)),
                   "DSI-2": some((0.0, 0.0, -Gravity))}.toTable()
    check facingOutput(samples, "DSI-2") == "DSI-1"
    samples["DSI-1"] = some((0.0, Gravity, 0.5))
    samples["DSI-2"] = some((0.0, Gravity, -0.5))
    check facingOutput(samples, "DSI-2") == "DSI-2"
    check rotationSource("dual", samples) == some("DSI-1")
    samples["DSI-1"] = some((0.0, 0.0, Gravity))
    check rotationSource("dual", samples) == some("DSI-2")
    check rotationSource("single DSI-1", samples) == some("DSI-1")

  test "touch geometry keeps dark tent panels responsive and drops unknown fields":
    check touchDisplay(["DSI-1", "DSI-2"], false, "DSI-1", "DSI-2") == some("both")
    check touchDisplay(["DSI-1"], false, "DSI-1", "DSI-2") == some("left")
    check touchDisplay(["DSI-2"], false, "DSI-1", "DSI-2", "tent_right") == some("both")
    check touchDisplay(["DSI-1"], false, "DSI-1", "DSI-2", "brochure_left") == some("both")
    check touchDisplay(["DSI-2"], false, "DSI-1", "DSI-2", "flip_p_right") == some("right")
    check touchDisplay(["DSI-1"], true, "DSI-1", "DSI-2").isNone
    check touchDisplay([], false, "DSI-1", "DSI-2").isNone
    for row in trace["touch"]:
      let pose = touchPose(text(row[0]), number(row[1]), integer(row[2]), row[3].getStr())
      check touchPoseText(pose) == row[4].getStr()
    let both = touchPose(some("both"), some(180.0), some(0), "")
    check touchPoseChanged(none(TouchPose), both)
    check not touchPoseChanged(none(TouchPose), default(TouchPose))
    check not touchPoseChanged(some(both), touchPose(some("both"), some(180.6), some(0), ""))
    check touchPoseChanged(some(both), touchPose(some("both"), some(181.0), some(0), ""))
    check not touchPoseChanged(some(both), touchPose(none(string), some(180.0), some(0), ""))

  test "the compositor subscription accepts only snapshots and detects reconnects once":
    let snapshot = parseJson("""{"pose":"dual","lit":["DSI-1"]}""")
    check streamState(%*{"ok": {"subscribed": true, "state": snapshot}}) == snapshot
    check streamState(%*{"event": "state", "state": snapshot}) == snapshot
    check streamState(%*{"event": "volume_key", "state": "pressed"}).isNil
    check streamState(%*{"event": "volume_key", "state": snapshot}).isNil
    for malformed in [%*{"ok": "fine"}, %*{"event": "state", "state": "odd"}, %*{}, %*["not", "a", "state"]]:
      check streamState(malformed).isNil
    var seen = 0
    check not freshSession(seen, 0)
    check freshSession(seen, 1)
    check not freshSession(seen, 1)
    check freshSession(seen, 2)
    check not freshSession(seen, 2)

  test "ignore zeroed firmware telemetry and wait for a real hinge angle":
    var readings: Readings
    check readings.postureSample([0'f32, 0, 0, 0, 0, 0]).len == 0
    check readings.posture.len == 0
    check readings.postureSample([0'f32, 1, 2, 0, 0, 0]) ==
      "posture closed (hinge 0) before any hinge angle: held"
    discard readings.hingeSample(179.0, false)
    check readings.posture.len == 0
    discard readings.postureSample([5'f32, 1, 2, 0, 0, 179])
    check readings.posture == "open_dpm"

  test "the hinge stands in for a silent posture sensor until it reports":
    var readings: Readings
    discard readings.hingeSample(5.0, false)
    check readings.posture == "closed"
    discard readings.hingeSample(80.0, false)
    check readings.posture == "open_dpm"
    discard readings.setPosture(1)
    check readings.posture == "peek_right"
    discard readings.hingeSample(5.0, false)
    check readings.posture == "peek_right"
