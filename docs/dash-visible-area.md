# Dash visible area

The stream is 526×300, but the Tripper's round glass and the dash's own
navigation card hide part of it. These are the numbers to place overlays
against, so layout changes don't need ride-and-retry.

Coordinates are stream-frame pixels: origin top-left, x right, y down.

![visible area](dash-visible-area.png)

## Visible area

**A circle, centre (262, 263), radius 264.** A pixel is visible when
`hypot(x - 262, y - 263) <= 264`. The circle reaches past the frame's
bottom and sides, so the frame's straight edges clip it there.

Visible x range per row:

| y   | visible x |
|-----|-----------|
| 0   | 240 – 284 |
| 25  | 148 – 376 |
| 50  | 107 – 417 |
| 100 | 55 – 469  |
| 150 | 24 – 500  |
| 200 | 6 – 518   |
| 250 | 0 – 525   |
| 299 | 1 – 523   |

- **Top corners are the big loss.** At y = 50 roughly 107 px are hidden on
  each side.
- **Bottom edge is visible to within 2 px of each corner.** The dash's gold status band starts
  right below the frame, not over it.
- **No distortion.** The test pattern's rings come out round (rectified
  photos match the reference within 3 px), so x and y scale the same.

## Dash navigation card

While navigating, and in a free ride when the app sends its circle
(`sendFreeRideCircle`), the dash draws its own turn card over the stream:
**a disc, centre (79, 228), radius 68**, which covers x 11–147, y 160–296.
The disc includes the card's gold outline. It holds the maneuver glyph and
the distance only.

The rest of the active-nav packet (ETA, total distance, road name,
second maneuver) is not drawn over the stream. The ETA and the road name
(our "12 min to …" or "Free ride") show below the frame; the others did
not show at all. The second
maneuver was sent as 2 bytes then (`05 03 0002 <code> 00`); the real
phone sends 1 byte, so it needs a retest with the 1-byte form.

It was measured with "888 m" and a right-turn glyph. The disc itself is a
fixed shape; only its content changes.

## How it was measured

1. The `diag/dash-test-pattern` branch (never merged into `main`) streams a calibration pattern
   instead of the map: a 10/50 px grid, labelled coordinates, a red
   frame border and rings around (263, 150) every 25 px. While navigating
   it sends a fixed worst-case active-nav packet.
2. Four photos of the real dash: two in free ride, two in navigation.
3. Each photo was mapped back to frame coordinates with a homography
   fitted to the pattern (OpenCV ECC). Phase correlation of the rectified
   photos against the reference leaves ≤ 3 px residual in each
   region.
4. The visible circle was fitted to the 8 points where the r = 175–250
   rings meet the bezel (0.5 px fit residual), then checked by
   overlaying it on the rectified photos. The nav card circle was fitted
   to its light fill plus the gold outline; it matched in both nav photos
   to 1 px.

**Accuracy: about ±3 px.** Keep overlays at least 4 px inside the circle
and outside the card.

## Re-measuring

If a firmware update or another bike model moves things, re-run the same
procedure. Build `diag/dash-test-pattern`, take the photos head-on, and
update this file plus any test that encodes these numbers.
