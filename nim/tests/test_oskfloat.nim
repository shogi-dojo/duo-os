# SPDX-License-Identifier: GPL-3.0-or-later
## The floating keyboard's placement on a Surface Duo 2: two 1344x1892
## panels at scale 2.5 (538x757 logical), a 26 logical hinge gap, 48 high
## status bars. These cases are the parity fixtures for the Nim compositor.
import std/[unittest, tables]
import ../oskfloat

const
  Panel = Size(w: 538, h: 757)
  Gap = 26
  Bars = Insets(top: 48)
  Kb = Size(w: 538, h: 260) # phosh-osk-stub on one panel, portrait

let book = sideBySide(Panel, Gap, Bars)
# The phone turned a quarter: each panel 757x538, one above the other.
let turned = stacked(Size(w: 757, h: 538), Gap, Bars)

func r(x, y, w, h: int): Rect = Rect(x: x, y: y, w: w, h: h)
func pt(x, y: int): Point = Point(x: x, y: y)

suite "when it floats":
  test "a spanning window floats the keyboard, a single-panel one docks":
    check shouldFloat(spanning = true)
    check not shouldFloat(spanning = false)
    check shouldFloat(spanning = false, optIn = true) # a later setting

  test "it takes no exclusive zone":
    check ExclusiveZone == 0

suite "default position":
  test "the bottom of the panel the field is not on":
    check book.place(Kb, field = 0) ==
      Placed(panel: 1, rect: r(564, 477, 538, 280))
    check book.place(Kb, field = 1) ==
      Placed(panel: 0, rect: r(0, 477, 538, 280))

  test "the handle sits above the keyboard surface":
    let p = book.place(Kb, field = 0)
    check p.rect.surfaceRect == r(564, 497, 538, 260)
    check p.rect.onHandle(pt(600, 480))
    check not p.rect.onHandle(pt(600, 500))

  test "never under the status bar, never bigger than the panel":
    check book.place(Size(w: 600, h: 800), field = 0) ==
      Placed(panel: 1, rect: r(564, 48, 538, 709))

  test "with the bars hidden it goes down to the panel's edge":
    let bare = sideBySide(Panel, Gap, Insets())
    check bare.place(Kb, field = 0).rect == r(564, 477, 538, 280)
    check bare.place(Kb, field = 0, Spot(side: awayFromField, fx: 0.5,
      fy: 0.0)).rect == r(564, 0, 538, 280)

  test "turned: the lower panel when the field is on the upper one":
    check turned.place(Size(w: 757, h: 220), field = 0) ==
      Placed(panel: 1, rect: r(0, 862, 757, 240))

  test "one panel: it stays on it":
    let folded = Layout(panels: @[r(0, 0, 538, 757)], insets: @[Bars])
    check folded.place(Kb, field = 0).panel == 0
    check folded.place(Kb, field = 1).panel == 0

suite "dragging by the handle":
  const grab = pt(100, 10)

  test "it follows the finger up and down on its panel":
    check book.dragTo(Kb, grab, pt(700, 300)) ==
      Placed(panel: 1, rect: r(564, 290, 538, 280))

  test "full width: it cannot slide sideways":
    check book.dragTo(Kb, grab, pt(1000, 300)).rect.x == 564

  test "never under the status bar, never below the panel":
    check book.dragTo(Kb, grab, pt(700, 20)).rect.y == 48
    check book.dragTo(Kb, grab, pt(700, 900)).rect.y == 477

  test "it hops panels once the finger crosses the hinge's middle":
    # The gap runs from 538 to 564; its middle is 551.
    check book.dragTo(Kb, grab, pt(552, 300)) ==
      Placed(panel: 1, rect: r(564, 290, 538, 280))
    check book.dragTo(Kb, grab, pt(550, 300)) ==
      Placed(panel: 0, rect: r(0, 290, 538, 280))

  test "never across the hinge, whatever the finger does":
    for x in countup(0, 1102, 7):
      let p = book.dragTo(Kb, grab, pt(x, 300))
      let panel = book.panels[p.panel]
      check p.rect.x >= panel.x and p.rect.right <= panel.right

  test "turned: the hinge is horizontal":
    let kb = Size(w: 757, h: 220)
    check turned.dragTo(kb, grab, pt(300, 550)).panel == 0
    check turned.dragTo(kb, grab, pt(300, 552)) ==
      Placed(panel: 1, rect: r(0, 612, 757, 240))

suite "release and snapping":
  test "near the bar it snaps under it, near the bottom to the bottom":
    let (top, s1) = book.release(0, Placed(panel: 1, rect: r(564, 60, 538, 280)))
    check top.rect.y == 48
    check s1 == Spot(side: awayFromField, fx: 0.5, fy: 0.0)
    let (low, s2) = book.release(0, Placed(panel: 1, rect: r(564, 460, 538, 280)))
    check low.rect.y == 477
    check s2.fy == 1.0

  test "in between it stays, and the spot gives the same rect back":
    let (p, s) = book.release(0, Placed(panel: 1, rect: r(564, 290, 538, 280)))
    check p.rect.y == 290
    check book.place(Kb, field = 0, s) == p

  test "dropped on the field's panel, it stays on the field's side":
    let (_, s) = book.release(0, Placed(panel: 0, rect: r(0, 290, 538, 280)))
    check s.side == onField
    # The next field on the right panel: the keyboard goes with it.
    check book.place(Kb, field = 1, s).panel == 1

  test "a narrower keyboard snaps to the side edges too":
    let narrow = Size(w: 400, h: 260)
    let (p, s) = book.release(0, Placed(panel: 1, rect: r(574, 290, 400, 280)))
    check p.rect.x == 564
    check s.fx == 0.0
    check book.place(narrow, field = 0, s).rect.x == 564

  test "a taller keyboard page keeps the spot, still inside the panel":
    let (_, s) = book.release(0, Placed(panel: 1, rect: r(564, 477, 538, 280)))
    check book.place(Size(w: 538, h: 400), field = 0, s).rect ==
      r(564, 337, 538, 420)

suite "remembered per posture and rotation":
  test "nothing remembered: the default spot":
    var m: Memo
    check m.recall("book", 0) == DefaultSpot

  test "each posture and rotation has its own spot":
    var m: Memo
    let high = Spot(side: awayFromField, fx: 0.5, fy: 0.0)
    m.remember("book", 0, high)
    check m.recall("book", 0) == high
    check m.recall("book", 90) == DefaultSpot
    check m.recall("tent", 0) == DefaultSpot

  test "the state file round-trips":
    var m: Memo
    m.remember("book", 0, Spot(side: onField, fx: 0.5, fy: 0.25))
    m.remember("laptop", 90, Spot(side: awayFromField, fx: 0.0, fy: 1.0))
    let text = m.formatMemo
    check text == "book 0 onField 0.5000 0.2500\n" &
                  "laptop 90 awayFromField 0.0000 1.0000\n"
    check text.parseMemo == m

  test "lines it cannot read are skipped":
    let m = parseMemo("# comment\nbook 0 onField 0.5 0.25\n" &
      "book 45 onField 0.5 0.5\nflat 0 sideways 0.5 0.5\n" &
      "tent 0 onField 2 0.5\nlaptop 90 awayFromField nan 1\ngarbage\n")
    check m.len == 1
    check m.recall("book", 0) == Spot(side: onField, fx: 0.5, fy: 0.25)
