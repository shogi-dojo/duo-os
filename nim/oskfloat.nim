# SPDX-License-Identifier: GPL-3.0-or-later
## Where the floating on-screen keyboard goes (docs/design/floating-osk.md).
##
## A window spanning both panels keeps its full size and the keyboard floats
## over it on one panel, draggable by a handle on its top edge. This module is
## the placement rule only: panel rects, bar insets and the keyboard's size
## in, the floating rect out. Everything is in logical pixels of the layout
## (both panels side by side or stacked, the hinge gap between them).
##
## Pure: no I/O, so the Nim compositor calls it directly and the tests double
## as parity fixtures.

import std/[algorithm, math, strutils, tables]

type
  Point* = object
    x*, y*: int
  Size* = object
    w*, h*: int
  Rect* = object
    x*, y*, w*, h*: int
  Insets* = object
    ## What the panel's bars (status bar, gesture strip) take off its edges.
    top*, bottom*, left*, right*: int
  Layout* = object
    ## The panels in use and lit, in layout order (left or top first), with
    ## their insets. One panel: the phone is folded or one panel is off.
    panels*: seq[Rect]
    insets*: seq[Insets]
  Side* = enum
    ## Which panel, seen from the text field's panel.
    awayFromField, onField
  Spot* = object
    ## A remembered position: the panel relative to the field, and where in
    ## the free space of that panel (0 = left / top, 1 = right / bottom).
    ## Fractions, so a taller keyboard page or a hidden bar keeps the spot.
    side*: Side
    fx*, fy*: float
  Placed* = object
    panel*: int ## index into Layout.panels
    rect*: Rect ## handle and keyboard surface together

const
  HandleH* = 20     ## the compositor-drawn grip above the keyboard surface
  SnapDist* = 24    ## a released edge this close to a panel edge snaps to it
  ExclusiveZone* = 0 ## floating: the spanning window keeps its full size
  ## Bottom of the panel the field is not on: duo-wc's span rule.
  DefaultSpot* = Spot(side: awayFromField, fx: 0.5, fy: 1.0)

func right*(r: Rect): int = r.x + r.w
func bottom*(r: Rect): int = r.y + r.h
func contains*(r: Rect, p: Point): bool =
  p.x >= r.x and p.x < r.right and p.y >= r.y and p.y < r.bottom

func sideBySide*(panel: Size, gap: int, insets: Insets): Layout =
  ## Two panels left and right of a vertical hinge (book, flat).
  Layout(panels: @[Rect(x: 0, y: 0, w: panel.w, h: panel.h),
                   Rect(x: panel.w + gap, y: 0, w: panel.w, h: panel.h)],
         insets: @[insets, insets])

func stacked*(panel: Size, gap: int, insets: Insets): Layout =
  ## Two panels above and below a horizontal hinge (the phone turned).
  Layout(panels: @[Rect(x: 0, y: 0, w: panel.w, h: panel.h),
                   Rect(x: 0, y: panel.h + gap, w: panel.w, h: panel.h)],
         insets: @[insets, insets])

func shouldFloat*(spanning: bool, optIn = false): bool =
  ## Only a spanning window gets the floating keyboard; `optIn` is kept for a
  ## later per-app setting (single-panel windows dock, as in duo-wc).
  spanning or optIn

func usable*(l: Layout, i: int): Rect =
  ## Panel `i` without its bars: the keyboard never goes under them.
  let (p, n) = (l.panels[i], l.insets[i])
  Rect(x: p.x + n.left, y: p.y + n.top,
       w: max(0, p.w - n.left - n.right), h: max(0, p.h - n.top - n.bottom))

func floatSize*(l: Layout, i: int, kb: Size): Size =
  ## The keyboard surface's own size plus the handle, never bigger than the
  ## usable panel (squeekboard and phosh-osk-stub take the panel's width).
  let u = l.usable(i)
  Size(w: min(kb.w, u.w), h: min(kb.h + HandleH, u.h))

func otherPanel*(l: Layout, field: int): int =
  if l.panels.len < 2: 0 else: 1 - clamp(field, 0, 1)

func panelFor(l: Layout, field: int, side: Side): int =
  if side == onField: clamp(field, 0, l.panels.high) else: l.otherPanel(field)

func at(u: Rect, s: Size, fx, fy: float): Rect =
  let (fw, fh) = (u.w - s.w, u.h - s.h)
  Rect(x: u.x + int(round(clamp(fx, 0.0, 1.0) * fw.float)),
       y: u.y + int(round(clamp(fy, 0.0, 1.0) * fh.float)), w: s.w, h: s.h)

func place*(l: Layout, kb: Size, field: int, spot = DefaultSpot): Placed =
  ## Where the keyboard shows for a text field on panel `field` (the panel
  ## touched last when the client sends no cursor rectangle).
  let i = l.panelFor(field, spot.side)
  Placed(panel: i, rect: l.usable(i).at(l.floatSize(i, kb), spot.fx, spot.fy))

func hingeSide*(l: Layout, p: Point): int =
  ## The panel on the finger's side of the hinge's middle line.
  if l.panels.len < 2: return 0
  let (a, b) = (l.panels[0], l.panels[1])
  if b.x >= a.right:
    (if p.x * 2 < a.right + b.x: 0 else: 1)
  else:
    (if p.y * 2 < a.bottom + b.y: 0 else: 1)

func onHandle*(r: Rect, p: Point): bool =
  Rect(x: r.x, y: r.y, w: r.w, h: HandleH).contains(p)

func surfaceRect*(r: Rect): Rect =
  ## The keyboard's layer surface: the floating rect below the handle.
  Rect(x: r.x, y: r.y + HandleH, w: r.w, h: max(0, r.h - HandleH))

func clampInto(r: Rect, u: Rect): Rect =
  Rect(x: clamp(r.x, u.x, max(u.x, u.right - r.w)),
       y: clamp(r.y, u.y, max(u.y, u.bottom - r.h)), w: r.w, h: r.h)

func dragTo*(l: Layout, kb: Size, grab, finger: Point): Placed =
  ## One step of a drag. `grab` is where the finger holds the handle,
  ## relative to the floating rect's corner. The keyboard stays whole on the
  ## finger's side of the hinge: it hops panels once the finger crosses the
  ## hinge's middle, and never goes under a bar.
  let i = l.hingeSide(finger)
  let s = l.floatSize(i, kb)
  let r = Rect(x: finger.x - grab.x, y: finger.y - grab.y, w: s.w, h: s.h)
  Placed(panel: i, rect: r.clampInto(l.usable(i)))

func snap(v, lo, hi: int): int =
  if v - lo <= SnapDist: lo elif hi - v <= SnapDist: hi else: v

func release*(l: Layout, field: int, p: Placed): (Placed, Spot) =
  ## The finger lifts: edges near a panel edge snap to it, and the spot to
  ## remember comes out (relative to the field's panel).
  let u = l.usable(p.panel)
  var r = p.rect.clampInto(u)
  r.x = snap(r.x, u.x, u.right - r.w)
  r.y = snap(r.y, u.y, u.bottom - r.h)
  let (fw, fh) = (u.w - r.w, u.h - r.h)
  let side =
    if l.panels.len < 2 or p.panel != clamp(field, 0, 1): awayFromField
    else: onField
  let spot = Spot(side: side,
    fx: (if fw > 0: (r.x - u.x) / fw else: 0.5),
    fy: (if fh > 0: (r.y - u.y) / fh else: 1.0))
  (Placed(panel: p.panel, rect: r), spot)

# Remembered spots, per posture and rotation, kept across restarts in a
# small text file: one `<posture> <rotation> <side> <fx> <fy>` per line.

type Memo* = Table[string, Spot]

func memoKey*(posture: string, rotation: int): string =
  posture & " " & $rotation

func recall*(m: Memo, posture: string, rotation: int): Spot =
  m.getOrDefault(memoKey(posture, rotation), DefaultSpot)

proc remember*(m: var Memo, posture: string, rotation: int, s: Spot) =
  m[memoKey(posture, rotation)] = s

func formatMemo*(m: Memo): string =
  var keys: seq[string]
  for k in m.keys: keys.add k
  keys.sort()
  for k in keys:
    let s = m[k]
    result.add k & " " & $s.side & " " & formatFloat(s.fx, ffDecimal, 4) &
      " " & formatFloat(s.fy, ffDecimal, 4) & "\n"

func parseMemo*(text: string): Memo =
  ## Lines it cannot read are skipped: a bad file means default spots, never
  ## a keyboard off the screen.
  for line in text.splitLines:
    let w = line.strip.splitWhitespace
    if w.len != 5 or w[0].startsWith("#"): continue
    try:
      let rot = parseInt(w[1])
      let side = parseEnum[Side](w[2])
      let (fx, fy) = (parseFloat(w[3]), parseFloat(w[4]))
      if rot notin [0, 90, 180, 270] or fx notin 0.0 .. 1.0 or
          fy notin 0.0 .. 1.0:
        continue
      result[memoKey(w[0], rot)] = Spot(side: side, fx: fx, fy: fy)
    except ValueError:
      continue
