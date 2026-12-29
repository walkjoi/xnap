# Plan: reliable scroll stitching

Status: implemented on the branch `reliable-scroll-stitching`, except for the recordings of real apps.
The plan below is kept as written; this section says how it turned out. `DESIGN.md` describes the code.

## Outcome

- **Wrong stitches.** The old matcher placed about 28% of the test pairs wrongly (1,215 of 4,400). The
  new one placed 1 of about 100,000 wrongly, on pages it had not been tuned on: a sidebar scrolling
  alone beside an almost empty page. So the exit criterion of zero was missed, narrowly.
- **Fewer matches in small regions.** Short lists in a 400x300 region: about 85% of reachable
  frames are placed, against all of them before. This misses the criterion "no fewer than today"; it
  is the price of not trusting a single line of text. Movements up to half of a normal region
  are placed at least 98% of the time.
- **Checked with real rendering**: WebKit pages (article, sticky header with sidebar and footer, table,
  cards, code) were reproduced at the right height with no frame misplaced.
- **Not checked**: live ScreenCaptureKit capture, Auto-Scroll in real apps, dropped-frame rate on a 5K
  region, and recordings of Safari, Chrome, VS Code, Slack and Terminal. The recorder and replay test
  exist for this.
- **Dropped: the `hint` and the wheel-event experiment.** At the end of a page a step moves less than
  expected, so a hint would pick a wrong one of several equal offsets, which is what this work prevents.
- **Changed**: tests that failed were fixed in the same commit instead of using `withKnownIssue`, and
  everything is on one branch instead of one pull request per phase.

## Goal

A scrolling capture never silently contains wrong, missing or repeated rows. When Xnap cannot
prove where a frame belongs, it appends nothing and says so.

Priority when goals conflict: **no wrong stitch > recover > speed > never bother the user**.

## Problems to fix

| # | Problem | Where | Evidence |
|---|---|---|---|
| P1 | Overshooting a sparse page appends wrong rows silently | `ScrollStitcher.searchedShift` accepts mostly blank overlaps | 60/60 list, 59/60 card overshoots |
| P2 | Repeating content is matched at an arbitrary period | No rival check | 60/60 wrong |
| P3 | A static sidebar breaks matching | Row hashes span the full width | Dense page 60/60 lost; sparse page 41/75 wrong |
| P4 | Auto-Scroll can fail to recover and never end | `runAutoScroll` backs up half a step and skips the stall counter | 3 of 8 simulated scenarios |
| P5 | Auto-Scroll stops early on slow pages or an inverted wheel | Three stalls means "end" | 2 of 8 simulated scenarios |
| P6 | Sticky bars are fixed at the first movement | `fixedTop` / `fixedBottom` never change | Code reading |
| P7 | After losing track, only the last matched frame can be rejoined | `previous` is the only reference | Code reading |
| P8 | Slow sub-pixel movement is lost | Every frame replaces the reference, so rounding adds up | 0.5 px x 40 frames loses 20 px on a sparse page |
| P9 | Real scrolls on sparse pages count as "unchanged" and are dropped | `samePositionSimilarity` counts blank rows | One text line per 560 px: 73/200 dropped |
| P10 | The lost-track warning sticks after returning exactly to the last position | `handle` clears `lostTrack` only on `.scrolled`, not `.unchanged` | Outcome sequence reproduced |

## Constraints

- App Sandbox and no network stay. No Accessibility (AX) reads of other apps.
- `XnapCore` stays free of AppKit and deterministic. No third-party dependencies.
- Other projects were read for ideas only. No code is copied from them.

## Phase 0: evidence first

1. Debug-only frame recorder (environment variable, off in release) and a replay test. Record public
   pages in Safari, Chrome, VS Code, Slack and Terminal. Commit only recordings with no private content.
   Answer first: do real apps produce sub-pixel offsets? That decides how much P8 matters.
2. Page generator in `XnapCoreTests`: article, list, cards, code, photo, identical rows, tables that
   differ only by a number, very sparse pages, static / independent sidebar, video tile, image loading
   mid-scroll, sticky header, sub-pixel shift, dark mode, and regions from 120x120 up.
3. Table-driven pair test, tallying correct / wrong / declined / falsely still. A moved frame reported
   as still is a failure. Tuning seeds and acceptance seeds are kept apart.
4. Whole-session tests that compare the final image with the source page, including slow drift.

Known failures use `withKnownIssue`, so `make test` stays green until they are fixed.

## Phase 1: new matcher (P1, P2, P3, P8, P9, P10)

P10 goes first as its own small commit: any frame matched to the reference clears the lost state.

**New `ShiftEstimator.swift`**, a pure function:

    estimate(reference, current, band, hint) -> .still | .moved(dy) | .ambiguous | .lost

**`FrameSignature`** gains horizontal and vertical luminance gradients, 8 zones x 8 bins x 2 per row
(128 bytes), plus gradient energy per zone.

1. Equal hashes: `.still`.
2. Fast path: rows whose hash is unique in both frames, and not at the same position, vote. Accept with
   >= 20 anchors, >= 80% agreement and **>= 95% of detailed overlapping rows matching exactly**.
   Anything less goes to the full scan. (Without the 95% gate: 56/150 wrong on price tables; with it, 0.)
3. Mask static content by **column bin**, not whole zone, so a sidebar edge does not bias the result.
4. Scan every shift with at least **8% overlap**, coarse rows first, then refine the best peaks.
   Cost = mean over 64-row x zone blocks of `min(residual / 0.5, 1)`, where residual is
   `sum|a-b| / sum(|a|+|b|)` on gradients. Blank blocks have no vote.
5. Accept at cost <= 0.45. With fewer than 100 evidence rows require <= 0.30, **or <= 0.45 with a lead of
   at least 0.3** over the next rival.
6. Any rival more than 3 px away within 0.15 makes it `.ambiguous`. `hint` may choose between rivals only
   when its expected error is well under half their spacing.

**Keyframe reference (P8).** Replace the reference only after a quarter frame of movement; position is
keyframe offset + shift. If a frame does not match the keyframe, try the last accepted frame too, so fast
scrolling keeps its full range. The keyframe part is tested (no drift in 16 runs); the second try is not.

**`Outcome.ambiguous`** appends nothing and keeps the reference. The HUD speaks only after several
declined frames in a row.

**Open problem: which pane is the page?** If only a sidebar scrolls beside a sparse page, it can be taken
for the page (10/40 wrong on the fresh seed, 57/75 in the review). Proposal, untested: remember which
columns moved first and decline movement limited to other columns; decline a first movement confined to a
narrow strip. If that fails, document it and ask the user to select only the scrolling pane.

**Exit**
- Zero wrong stitches and zero falsely-still on acceptance seeds and recordings.
- No fewer correct matches than today for regions of 400x300 and up. Smaller regions may decline more;
  list those cases in the test. (120x120 list: 67/75 today, 29/75 with the fixes.)
- Worst case under 25 ms at 1600x1800 and under 50 ms at 5120x2880 in release. Prototype: about 17 and 38.

## Phase 2: Auto-Scroll controller (P4, P5)

**New `AutoScrollController.swift`** in `XnapCore`: a pure state machine. Inputs are frame outcomes with
sequence numbers and timer ticks; outputs are "scroll by N", "wait", "stop(reason)". The timer is needed
because ScreenCaptureKit sends nothing while the screen is static.

- Probe with 5% of the region; learn direction and pixels moved per unit sent.
- Never send a step until the previous one has settled: no movement for a set time, not just "a frame
  arrived". Frames older than the step are not credited to it.
- Aim for 50% of the band. Growth is capped at 2x per step.
- On lost track, undo the full step. `.still` or `.moved` both count as rejoined. Retry up to 5 times,
  then stop with a message.
- On ambiguous, use a smaller step before relying on the hint.
- End of page: several small probes with growing waits, about 3 to 6 s in total.

**Exit:** the 8 scenarios end correctly in a simulator that has a clock, momentum, late frames, dropped
frames, matcher refusals and an exact return to the reference.

## Phase 3: capture rate and recovery (P7)

- Start at 60 fps for ordinary regions and 20 to 30 for very large ones; adapt to measured processing time.
- Build signatures from the locked pixel buffer; copy pixels only for rows that are appended.
- After losing track, look for unique anchors in signatures of everything captured, then verify with
  the Phase 1 cost.

**Exit:** measured dropped-frame rate no worse than today on a 5K region, and rejoining works from any
captured position that has unique content.

## Phase 4: sticky bars (P6)

Stay-or-move votes per row over several frames, blank rows abstain, bars may shrink or grow.
Lowest urgency and highest regression risk, so it ships alone.

## Experiment: wheel events as a hint

Check whether a sandboxed build receives global scroll events without a new permission. If it needs
one, drop the idea.

## Known limits that remain

- Identical rows cannot be placed from pixels alone; Xnap declines.
- Tables shifted by a fraction of a pixel were declined in every test (0/40 matched).
- A large image loading mid-scroll on a sparse page was declined (0/40 matched).
- Content inserted mid-page while scrolling is untested.

## Decision: full matcher or smaller patch?

The review suggested shipping a smaller patch to the current matcher first. On a fresh seed (2,640
pairs), wrong stitches were:

| | Sidebar-only case | Everything else | Total |
|---|---|---|---|
| Full matcher with the review's fixes | 10 | 1 | 11 |
| Smaller patch | 24 | 14 | 38 |
| Smaller patch + block scoring | 24 | 9 | 33 |

The review's own totals show the same split outside the sidebar case (2 against 20). The smaller patch is
not clearly faster and touches the same functions, so Phase 1 goes straight to the full matcher.
Revisit if recordings contradict this.

## Delivery

One pull request per phase. Phase 1 alone fixes the silent corruption. `docs/DESIGN.md` is corrected in
the same pull request as the behaviour it describes. Any phase can be reverted without the later ones.
