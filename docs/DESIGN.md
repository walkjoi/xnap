# Xnap — Design

Xnap is a menu bar screenshot app for macOS 14+. It has three promises:

1. **Handy** — one shortcut, pick an area, and the image is on the clipboard.
2. **Scrolling capture** — capture a whole page, even the parts that don't fit on screen.
3. **Private** — the app can't reach the network. macOS enforces this, not just a policy.

## Architecture

```
┌──────────────────────────── Xnap.app (sandboxed, no network) ────────────────────────────┐
│                                                                                                 │
│  HotKeyCenter (Carbon) ─┐                                                                        │
│  Status bar menu ───────┼─► CaptureCoordinator ─► SelectionOverlay (frozen snapshot, per screen) │
│                         │         │                        │                                     │
│                         │         │            ┌───────────┴────────────┐                        │
│                         │         │         area / OCR             scrolling                     │
│                         │         │            │                        ▼                        │
│                         │         │            │          ScrollCaptureSession                   │
│                         │         │            │   SCStream(region) ─► StitchingPipeline         │
│                         │         │            │   HUD · highlight · auto-scroll   (serial queue)│
│                         │         │            │                        │  XnapCore       │
│                         │         │            │                        │  ScrollStitcher        │
│                         │         ▼            ▼                        ▼                        │
│                         │     OutputManager: clipboard (PNG + lazy TIFF) │ file (~/Pictures/…)    │
│                         │         ▼                                                              │
│                         │     FloatingPreview ─► Editor · Pin · Copy Text (Vision) · Drag out    │
└─────────────────────────────────────────────────────────────────────────────────────────────────┘
```

| Module     | Contents                                                                                             |
| ---------- | ---------------------------------------------------------------------------------------------------- |
| `XnapCore` | `Bitmap`, `FrameSignature`, `ScrollStitcher`. Pure Swift and CoreGraphics, no UI, fully unit-tested. |
| `Xnap`     | The app: capture, the scroll session, the editor, output, settings.                                  |

### Capture flow

1. A **global hotkey** comes from Carbon `RegisterEventHotKey`. It needs no Accessibility or Input
   Monitoring permission and works in the sandbox. Each action has a clipboard variant and a
   file variant (the default scheme is ⌃⇧N and ⌃⌥⇧N).
2. **Snapshot:** ScreenCaptureKit's `SCScreenshotManager` grabs every display with
   Xnap's own windows excluded.
3. **Selection overlay:** a borderless window per display shows its frozen snapshot, so menus and
   hover states are preserved. You can drag an area or click a window, which snaps to its frame
   using `CGWindowListCopyWindowInfo`. A loupe shows pixel coordinates and the hex color, and
   **C** copies the color. It is built from CALayers, so tracking the pointer is cheap even on 5K screens.
4. **Delivery:** the image goes to the clipboard as PNG, with TIFF supplied lazily on request, or to a file.
   Files carry their DPI (144 for Retina), so they open at the correct point size.
5. **Floating preview:** a thumbnail with quick actions (Annotate, Copy, Save or Show in Finder,
   Pin, Copy Text). You can drag it into any app. It dismisses itself unless you're hovering over it.

## Scrolling capture

### Session

- After you pick a region, a click-through window dims the rest of the screen and draws a
  marching-ants border. A non-activating HUD sits beside the region. Focus goes back to the
  captured app, so your trackpad, mouse wheel, Page Down and Space all keep working normally.
- An `SCStream` captures only that rectangle (`sourceRect`) at native resolution and 60 fps
  (30 or 20 for very large regions, or if frames take too long to process),
  in sRGB BGRA, with the cursor hidden. Only frames whose content changed are delivered.
  Xnap's own windows are excluded, so the HUD and border never end up in the image.
- ⏎ (or pressing the shortcut again) finishes and ⎋ cancels. Both are temporary hotkeys, so
  they work while the other app has focus.
- **Auto-Scroll** (optional, needs Accessibility) posts continuous pixel scroll events, the way a
  trackpad does, at the pointer. `AutoScrollController` (in `XnapCore`, no I/O) decides each step:
  start with a small probe to learn the direction and how far the app moves per event, then send
  one step at a time and wait for the page to settle. A step that ends somewhere unrecognisable is
  taken back and retried at half the size. After five steps without movement, with growing pauses
  (about 5 s, so slow pages can load), it counts as the end. If you move the pointer out of the
  region, it pauses.

### Stitching algorithm (`ScrollStitcher`)

The page being scrolled is modelled as a _document_. Frame _k_ shows document rows
`[offset_k, offset_k + H)`, except for rows fixed on screen: sticky headers at the top
(`fixedTop`) and toolbars or footers at the bottom (`fixedBottom`).

The rule behind every step: **a frame that can't be placed beyond doubt is declined.** A declined
frame costs a moment; a wrong one corrupts the image without anyone noticing.

1. **Row signatures** (`FrameSignature`). For each pixel row: an exact hash (colors quantized to
   5 bits, about 512 sampled columns), a "flat" flag for rows with almost no detail, and
   horizontal and vertical luminance gradients in 8 zones of 8 bins. Blank areas have no gradient,
   so they never count as evidence. The right edge (up to 48 px) is left out, so overlay
   scrollbars don't disturb matching.
2. **Exact match** (`ShiftEstimator`). Rows that occur once in both frames pin the offset, if at
   least 80% of them agree and at least 95% of all detailed rows in the overlap are identical.
3. **What moved?** Zones that stayed in place, such as a sidebar, are left out. If only a narrow
   part moved beside content that didn't, it isn't the page. Once the page has moved, its zones
   are remembered.
4. **Search** for content that doesn't re-render identically (fractional scroll positions, video).
   Every offset with at least 8% overlap is scored by comparing gradients in blocks of 64 rows
   per zone. Each block's difference is capped, so a video can't outvote the rest.
5. **Reasons to decline** a good-looking offset: another offset scores almost as well (repeating
   rows); a small overlap shows only one line of text, which may well occur twice; or one narrow
   column disagrees everywhere while the others agree (rows that differ only in a number).
6. **Keyframes.** Frames are compared with a keyframe that is replaced when a match is exact or the
   page has moved a quarter of a frame, so rounding fractions of a pixel doesn't add up. If the
   keyframe no longer overlaps, the latest placed frame is tried.
7. **Bars** at the top and bottom are measured at each movement: rows that stayed although the page
   moved, up to 40% of the height each. They may appear, grow, shrink or change slightly. If a
   bottom bar grows, the rows it covers are withdrawn and taken from a later frame. If content
   passed behind a top bar without being seen, the frame is declined rather than leaving a gap.
8. **Appending.** Only rows beyond what's already committed are added, so scrolling back up and
   down again is harmless. The footer is added once, at the end.
9. **Lost track.** A frame that can't be placed is also looked up among all captured rows
   (`CapturedRows`), so scrolling back to any part of the capture rejoins it. The HUD asks for that
   if it lasts longer than 0.3 s.

Cost at 1600×1800 px in release builds: about 2 ms per frame, 8 ms if it can't be placed. At
5120×2880 px, about 30 ms if it can't be placed. Memory holds the appended slices, their row
hashes and two reference signatures. The height limit defaults to 30,000 px.

**Known limits**
- Identical rows, or rows that differ only in the rightmost 48 px, can't be told apart. Xnap declines.
- Very small regions, and movements of more than about three quarters of the region, are declined
  more often, because too little is shared to be sure.
- A sidebar scrolling alone beside an almost empty page can, rarely, be taken for the page. Select
  only the part that scrolls.
- A blank viewport can't be matched. Horizontal scrolling isn't supported. Capture starts at the
  position shown when you begin; scroll to the top first if you want the whole page.

### Testing it

`make verify` runs generated pages through a matrix of layouts, movements and region sizes, and whole
captures whose result must equal the source page. `XNAP_SEEDS=1,2,3 make verify` uses other pages. To
look into a problem with a real app, run a debug build with `XNAP_RECORD_FRAMES=1`; it saves the frames
to `Pictures/Xnap/`. Then run `XNAP_REPLAY_DIR=<folder> swift test --filter Replay`. Recordings show
whatever was on screen, so don't commit them.

## Editor

- **Model:** `EditorDocument` holds `State { image, annotations }` as values plus a `CGImage`.
  Each edit swaps the whole state, so undo and redo are cheap snapshots through `NSUndoManager`,
  and a drag counts as one undo step. Cropping is destructive to the image but undoable, and it
  moves the annotations with it.
- **Annotations:** arrow (tapered, with a swept-back head), line, rectangle and ellipse (outline or
  filled), pen and highlighter (smoothed; the highlighter uses multiply blending), text (edited
  in place), numbered steps that count up automatically, pixelate, and crop. Geometry is stored
  in image pixels, so exports are exact at any zoom.
- **Pixelate** averages blocks of the _original_ pixels (at least 10 pt blocks, aligned to a grid).
  Unlike a blur, this destroys the text underneath.
- **Rendering:** a single `AnnotationRenderer` draws both the on-screen canvas and the flattened
  export, so what you see is what you copy.
- **Interaction:** select, move, resize handles, ⇧ to constrain (45° lines, squares), arrow keys
  to nudge, single-letter tool keys (V A L R O P H T N B C), 1–8 for colors, ⌫ to delete.
  Clicking an existing shape with any tool picks it up.
- **More tools:** Copy Text (Vision OCR, on-device), Pin to Screen (a floating always-on-top
  reference with adjustable opacity), and Save / Save As in PNG or JPEG.

## Privacy and security

| Mechanism                                                   | Effect                                                                                                                                                                                                                             |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| App Sandbox **without** `network.client` / `network.server` | macOS denies every socket, outgoing and incoming.                                                                                                                                                                                  |
| No networking code                                          | No URLSession, analytics, update checks, crash reporters or accounts.                                                                                                                                                              |
| Files                                                       | Only `~/Pictures` (the default save folder) and locations you pick yourself (Save As, custom folder via a security-scoped bookmark).                                                                                               |
| OCR                                                         | Apple Vision, on-device.                                                                                                                                                                                                           |
| Runtime check                                               | Settings › Privacy reads the app's own entitlements with `SecTaskCopyValueForEntitlement` and shows whether the network is actually blocked. A development build without the sandbox is labelled honestly, not shown as protected. |
| Permissions                                                 | Screen Recording (required). Accessibility (optional, only for Auto-Scroll).                                                                                                                                                       |

## Decisions

- **AppKit with SwiftUI islands.** Overlays, the canvas and panels need precise window levels,
  event handling and layers, so they're AppKit. The toolbar, HUD, preview and Settings are SwiftUI.
- **Carbon hotkeys** rather than a CGEvent tap: no extra permission is needed.
- **Frozen-frame selection** rather than a live overlay: you get exactly what you saw, menus are
  capturable, and there's one capture path for area, window and OCR.
- **SCStream for scrolling** rather than repeated screenshots: lower latency, it delivers only
  changed frames, and it can exclude the app's own UI.
- **SwiftPM with a bundling script** rather than an Xcode project, so it builds with the Command Line
  Tools alone. It avoids SwiftUI's `@State` macro, whose plugin ships only with Xcode in the
  macOS 27 SDK, and uses small `ObservableObject`s instead.
