# Floating on-screen keyboard (Nim compositor)

Status: design, not implemented. It is for the Nim compositor on wlroots that
will replace duo-wc; duo-wc (`compositor/duo-wc/`) stays as it is until then.
The placement rules are written and tested already: [`nim/oskfloat.nim`](../../nim/oskfloat.nim),
tests in `nim/tests/test_oskfloat.nim` (`make nim-test`), which are the parity
fixtures for the compositor.

## Why

Today a window spanning both panels ends above the docked keyboard on both
panels (duo-wc, `window_zone` and `layout::span_area`), so a text field across
the hinge is never half under the keyboard, but the window loses the
keyboard's height on both panels and the other panel shows an empty strip.
With a floating keyboard the spanning window keeps its full size and the
keyboard floats over one panel, where the user can drag it out of the way.

## When it floats

- **Only for a window spanning both panels** (`shouldFloat`). A window on one
  panel keeps the docked keyboard with its exclusive zone, as in duo-wc: on
  one panel there is nowhere to float it that does not cover the app.
  `shouldFloat` takes an `optIn` flag for a later per-app setting; nothing
  sets it yet.
- When the span ends (fold, a panel off, the window un-spanned) the keyboard
  docks again on the remaining panel.

## Size and default position

- **The keyboard's own size**, clamped to the panel without its bars.
  phosh-osk-stub and squeekboard take the panel's width (538 logical on the
  Duo 2), so it is full width: a drag moves it up and down, and to the other
  panel. A narrower keyboard (a later option) works with the same rules and
  also slides sideways.
- A **handle** of 20 logical pixels (`HandleH`), drawn by the compositor, sits
  on top of the keyboard surface; the floating rect is handle plus surface
  (`surfaceRect` gives the layer surface's part).
- **Default: the bottom of the panel the text field is not on** (`place` with
  `DefaultSpot`), the same panel duo-wc's span rule picks (`osk_target_output`
  in `compositor/duo-wc/src/state.rs`): the field's panel is the one whose
  part of the spanning window was touched last, since Chromium and Electron
  send no cursor rectangle. A tap that moves the field to the other panel
  moves the keyboard too (duo-wc's `oskguard` rules for what counts as a tap
  carry over).
- **No exclusive zone** (`ExclusiveZone = 0`): the spanning window keeps its
  full size on both panels and the keyboard is drawn over it.

## Dragging

- A drag starts on the handle only (`onHandle`); a touch on the keys types.
- While dragging (`dragTo`), the keyboard follows the finger but stays whole
  inside one panel's usable area: **never across the hinge** and **never
  under the status bars** (nor any other inset the caller passes).
- **It hops panels** once the finger crosses the middle of the hinge gap
  (`hingeSide`), landing at the same height on the other panel. This works
  for side-by-side panels (book, flat) and stacked ones (the phone turned).
- On release (`release`), an edge within 24 logical pixels (`SnapDist`) of a
  usable edge snaps to it: right under the status bar, or down to the bottom.

## Remembering the position

- The released position is kept as a **spot**: which panel relative to the
  field (`awayFromField` or `onField`) and where in the panel's free space, as
  fractions. Fractions keep the spot when the keyboard changes height (an
  emoji page) or a bar hides; the relative panel keeps the default's purpose,
  not covering the field, when the next field is on the other panel. Dropped
  on the field's own panel, it follows the field instead.
- One spot **per posture and rotation** (`memoKey`, `recall`, `remember`), so
  book, flat and the turned phone each have their own. Spots are **kept across
  restarts** in a small text file in the compositor's state directory, one
  `<posture> <rotation> <side> <fx> <fy>` per line (`formatMemo`,
  `parseMemo`); a line it cannot read is skipped, so a damaged file gives the
  default spot, never a keyboard off the screen.

## Fold, rotate, hide

- **Fold** (one panel left in use): the span ends and the keyboard docks.
  Unfolding back into a span shows it floating at the posture's spot.
- **Rotate**: the layout changes (side by side to stacked), so the keyboard
  moves to the spot remembered for the new posture and rotation, or the
  default; the old one stays remembered.
- **Hide** (the field loses focus, a tap beside it, the bar's button): the
  keyboard goes and the spot stays; the next show puts it at the same spot
  relative to the new field.
- The task overview hides it, as in duo-wc.

## For the compositor

The compositor owns everything outside these rules: the handle's drawing and
its touch routing, the layer surface (namespace `osk`, mapped on the chosen
panel with no exclusive zone), the state file, and the input to the rules: the
panels in use and lit in layout order, their insets, the keyboard surface's
size, the field's panel and the finger.
