"""
Regression for the "orphan ETA bubble" field bug (roundabout, 8/2026):
the dash showed a "−2 min" ETA bubble next to the blue route, but NO grey
alternative-route line was drawn under it.

## Mechanism

An alternative route is drawn in two independent passes:

  1. the alt-line pass in `drawProjectedTile` — the thin grey line. Guards
     `alt.coords.count > 1` and SKIPS any alt with a degenerate polyline
     (empty or single-point).
  2. `drawAlternativeBubbles` — the "+5 min" / "−2 min" ETA label, drawn
     from a SEPARATE `bubbleAnchor` coordinate that is always valid.

`pushAlternativeRenders` used to `.map` every `MKRoute` into a render,
falling back to `route.polyline.coordinate` for the bubble anchor even
when the coord list was empty. MapKit occasionally hands back a
degenerate alternative near a fork / roundabout (empty or single-point
polyline). That produced a render whose LINE was skipped (count <= 1) but
whose BUBBLE still drew — an orphan "−2 min" floating with no line.

## Fix

- Source (`pushAlternativeRenders`): `.compactMap` + `guard coords.count
  > 1 else { return nil }` — a degenerate alt yields NO render at all, so
  neither line nor bubble.
- Renderer (`drawAlternativeBubbles`): symmetric `guard alt.coords.count
  > 1 else { continue }` — belt-and-braces so a bubble can never orphan
  itself from its line regardless of how the list was built.

This file mirrors the filter, pins the bug/fix, and drift-guards both
Swift guards.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import math
from pathlib import Path

from tests.swift_source import decl_body, strip_comments


# --- Mirror of the render model + the two draw passes -----------------------


@dataclass
class AltRender:
    coords: list[int]          # coordinate list (ints model lat/lon points)
    eta_delta_s: float
    bubble_anchor: object      # always non-None in the buggy path


def push_alternative_renders(routes: list[list[int]], active_time: float,
                             travel_times: list[float]) -> list[AltRender]:
    """Mirror of the FIXED `pushAlternativeRenders`: compactMap + drop any
    alt without a drawable (>= 2 point) line. `routes[i]` is alt i's
    coordinate list."""
    out: list[AltRender] = []
    for coords, tt in zip(routes, travel_times):
        if len(coords) <= 1:            # guard coords.count > 1
            continue
        anchor = coords[len(coords) // 2]
        out.append(AltRender(coords=list(coords),
                             eta_delta_s=tt - active_time,
                             bubble_anchor=anchor))
    return out


def draw_alternative_lines(alts: list[AltRender]) -> list[int]:
    """Mirror of the alt-line pass in `drawProjectedTile`: returns the indices whose line is
    actually stroked (count > 1)."""
    return [i for i, a in enumerate(alts) if len(a.coords) > 1]


def draw_alternative_bubbles(alts: list[AltRender]) -> list[int]:
    """Mirror of the FIXED `drawAlternativeBubbles`: same `count > 1` guard
    as the line pass, so bubbles and lines are always drawn for the exact
    same set."""
    return [i for i, a in enumerate(alts) if len(a.coords) > 1]


# --- The bug + the fix ------------------------------------------------------


def test_degenerate_alt_yields_no_render_at_source():
    """A single-point / empty alt must produce NO render — so it can't
    orphan a bubble downstream."""
    routes = [[1, 2, 3, 4], [], [7]]        # alt 1 empty, alt 2 single-point
    renders = push_alternative_renders(routes, active_time=600,
                                       travel_times=[540, 500, 500])
    assert len(renders) == 1
    assert renders[0].coords == [1, 2, 3, 4]


def test_bubbles_and_lines_drawn_for_identical_set():
    """The whole invariant: every bubble has a line and every line has a
    bubble. No orphans in either direction."""
    routes = [[1, 2, 3], [], [10, 11, 12, 13], [99]]
    renders = push_alternative_renders(routes, active_time=600,
                                       travel_times=[500, 500, 700, 500])
    lines = draw_alternative_lines(renders)
    bubbles = draw_alternative_bubbles(renders)
    assert lines == bubbles, "a bubble without a line (or vice versa) — orphan bug"


def test_bubble_guard_catches_degenerate_even_if_source_filter_bypassed():
    """Belt-and-braces: if a degenerate render reaches the renderer anyway
    (built some other way), the bubble pass must still skip it so it can't
    orphan."""
    # Hand-build a render list that includes a degenerate alt (as if the
    # source filter were bypassed).
    renders = [
        AltRender(coords=[1, 2, 3], eta_delta_s=-120, bubble_anchor=2),
        AltRender(coords=[9], eta_delta_s=-120, bubble_anchor=9),   # degenerate
    ]
    lines = draw_alternative_lines(renders)
    bubbles = draw_alternative_bubbles(renders)
    assert lines == [0]
    assert bubbles == [0], "degenerate alt still drew a bubble — orphan bug"


def test_normal_alternatives_all_render():
    routes = [[1, 2, 3], [4, 5, 6, 7]]
    renders = push_alternative_renders(routes, active_time=600,
                                       travel_times=[480, 660])
    assert len(renders) == 2
    assert draw_alternative_lines(renders) == [0, 1]
    assert draw_alternative_bubbles(renders) == [0, 1]


# --- Swift-source drift guards ----------------------------------------------


def _repo_root() -> Path:
    return Path(__file__).resolve().parents[3]


def test_swift_push_alternative_renders_filters_degenerate():
    # Comments stripped: the doc comment explaining the guard mentions
    # `coords.count > 1` too, so deleting the guard itself used to pass.
    src = strip_comments((_repo_root() / "TripperDashPP" / "UI" / "MapPickerView.swift").read_text("utf-8"))
    body = decl_body(src, "func pushAlternativeRenders")
    assert "compactMap" in body, (
        "pushAlternativeRenders no longer compactMaps — a degenerate alt "
        "will produce an orphan ETA bubble with no line again"
    )
    assert "coords.count > 1" in body, (
        "the drawable-line guard is gone from pushAlternativeRenders"
    )
    # The empty-coords bubble-anchor fallback must NOT come back — that was
    # exactly what let a lineless alt keep its bubble. (Match the ternary
    # fallback specifically, not the `.coordinateList()` call.)
    assert "? route.polyline.coordinate" not in body, (
        "empty-coords bubble-anchor fallback is back — a lineless alt can "
        "orphan a bubble again"
    )


def test_swift_bubble_pass_has_symmetric_guard():
    src = strip_comments((_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text("utf-8"))
    body = decl_body(src, "func drawAlternativeBubbles")
    assert "alt.coords.count > 1" in body, (
        "drawAlternativeBubbles lost its symmetric count > 1 guard — a "
        "degenerate alt could orphan a bubble from its line again"
    )


# Screen-space mirror of MapFrame.etaBubbleRect. Rectangles use edge tuples.
def _intersects(a, b):
    return a[0] < b[2] and a[2] > b[0] and a[1] < b[3] and a[3] > b[1]


def _segment_intersects(a, b, rect):
    dx, dy = (b[0] - a[0]) / 2, (b[1] - a[1]) / 2
    half_w, half_h = (rect[2] - rect[0]) / 2, (rect[3] - rect[1]) / 2
    mx = (a[0] + b[0]) / 2 - (rect[0] + rect[2]) / 2
    my = (a[1] + b[1]) / 2 - (rect[1] + rect[3]) / 2
    return (abs(mx) <= half_w + abs(dx)
            and abs(my) <= half_h + abs(dy)
            and abs(dx * my - dy * mx) <= half_w * abs(dy) + half_h * abs(dx))


def clip_convex(a, b, polygon):
    edges = list(zip(polygon, polygon[1:] + polygon[:1]))
    ox, oy = polygon[0]
    area = sum((p[0] - ox) * (q[1] - oy) - (q[0] - ox) * (p[1] - oy)
               for p, q in edges)
    if not area:
        return None
    sign = 1 if area > 0 else -1
    lo, hi = 0.0, 1.0
    for start, end in edges:
        dx, dy = end[0] - start[0], end[1] - start[1]
        da = sign * (dx * (a[1] - start[1]) - dy * (a[0] - start[0]))
        db = sign * (dx * (b[1] - start[1]) - dy * (b[0] - start[0]))
        if da < 0 and db < 0:
            return None
        if da < 0:
            lo = max(lo, da / (da - db))
        if db < 0:
            hi = min(hi, da / (da - db))
        if lo > hi:
            return None
    return tuple((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]))
                 for t in (lo, hi))


def choose_eta_bubble_slot(candidates, state):
    if "index" in state:
        rect = candidates[state["index"]]
        if rect is not None:
            state["failures"] = 0
            return rect
        state["failures"] = min(state["failures"] + 1, 3)
        if state["failures"] < 3:
            return None
    for index, rect in enumerate(candidates):
        if rect is not None:
            state.update(index=index, failures=0)
            return rect
    return None


def eta_bubble_rect(anchor, size=(80, 28), frame=(0, 0, 526, 300),
                    segments=(), occupied=(), state=None):
    dx, dy = size[0] / 2 + 24, size[1] / 2 + 24
    offsets = [(dx, 0), (-dx, 0), (dx, -dy), (-dx, -dy),
               (0, -dy), (dx, dy), (-dx, dy), (0, dy)]
    candidates = []
    for x, y in offsets:
        rect = (anchor[0] + x - size[0] / 2, anchor[1] + y - size[1] / 2,
                anchor[0] + x + size[0] / 2, anchor[1] + y + size[1] / 2)
        edge_y = max(abs(rect[1] - 263), abs(rect[3] - 263))
        half = math.sqrt(max(0, 260 ** 2 - edge_y ** 2))
        card_x, card_y = min(max(79, rect[0]), rect[2]), min(max(228, rect[1]), rect[3])
        clearance = (rect[0] - 8, rect[1] - 8, rect[2] + 8, rect[3] + 8)
        safe = (rect[0] >= frame[0] + 4 and rect[1] >= frame[1] + 4
                and rect[2] <= frame[2] - 4 and rect[3] <= frame[3] - 4
                and rect[0] >= 262 - half and rect[2] <= 262 + half
                and not any(_intersects(rect, other) for other in occupied)
                and math.hypot(card_x - 79, card_y - 228) > 72
                and not any(_segment_intersects(a, b, clearance) for a, b in segments))
        candidates.append(rect if safe else None)
    return choose_eta_bubble_slot(candidates, {} if state is None else state)


def test_eta_pill_clears_junction_and_sparse_route_segments():
    rect = eta_bubble_rect((263, 150), segments=[
        ((263, 0), (263, 300)), ((0, 150), (526, 150)),
    ])
    assert rect is not None
    assert rect[2] < 255 or rect[0] > 271
    assert rect[3] < 142 or rect[1] > 158
    # At least 24 pixels between the junction and the pill edge.
    near_x, near_y = min(max(263, rect[0]), rect[2]), min(max(150, rect[1]), rect[3])
    assert math.hypot(near_x - 263, near_y - 150) >= 24


def test_eta_pills_do_not_overlap_each_other():
    first = eta_bubble_rect((263, 150))
    second = eta_bubble_rect((263, 150), occupied=[first])
    assert first is not None and second is not None
    assert not _intersects(first, second)


def test_eta_pill_stays_on_glass_below_sky():
    rect = eta_bubble_rect((490, 140), frame=(0, 50, 526, 300))
    assert rect is not None
    assert rect[1] >= 54 and rect[3] <= 296
    assert all(math.hypot(x - 262, y - 263) <= 260
               for x in (rect[0], rect[2]) for y in (rect[1], rect[3]))


def test_eta_pill_hidden_when_every_placement_is_unsafe():
    assert eta_bubble_rect((263, 150), occupied=[(0, 0, 526, 300)]) is None
    assert eta_bubble_rect((79, 228)) is None


def test_eta_slot_stays_stable_and_only_moves_after_three_failed_frames():
    left, right = (100, 100, 180, 128), (300, 100, 380, 128)
    state = {}
    assert choose_eta_bubble_slot([left, right], state) == left
    assert choose_eta_bubble_slot([None, right], state) is None
    assert choose_eta_bubble_slot([left, right], state) == left
    assert choose_eta_bubble_slot([None, right], state) is None
    assert choose_eta_bubble_slot([None, right], state) is None
    assert choose_eta_bubble_slot([None, right], state) == right
    assert choose_eta_bubble_slot([left, right], state) == right


def test_real_placement_keeps_slot_when_first_choice_reappears():
    state = {}
    right_blocker = (287, 120, 400, 180)
    left = eta_bubble_rect((263, 150), occupied=[right_blocker], state=state)
    assert left is not None and left[2] < 263
    assert eta_bubble_rect((263, 150), state=state) == left
    for _ in range(2):
        assert eta_bubble_rect((263, 150), occupied=[left], state=state) is None
    moved = eta_bubble_rect((263, 150), occupied=[left], state=state)
    assert moved is not None and moved[0] > 263


def test_eta_rectangles_touching_edges_do_not_intersect():
    assert not _intersects((0, 0, 10, 10), (10, 0, 20, 10))
    assert _intersects((0, 0, 10, 10), (9, 0, 20, 10))


def test_perspective_area_clips_distant_crossing_segments_in_either_orientation():
    area = [(2, 0), (8, 0), (10, 10), (0, 10)]
    for polygon in (area, list(reversed(area))):
        crossing = clip_convex((-100, 5), (100, 5), polygon)
        assert crossing is not None
        assert math.isclose(crossing[0][0], 1)
        assert math.isclose(crossing[1][0], 9)
        assert clip_convex((0, -1), (10, -1), polygon) is None


def test_eta_render_path_uses_safe_placement_and_fork_leader():
    src = strip_comments((_repo_root() / "TripperDashPP/Map/MapViewSource.swift").read_text("utf-8"))
    bubbles = decl_body(src, "func drawAlternativeBubbles")
    assert "[routeDrawCoords] + alternativeRoutes.map" in bubbles
    assert "zip(coords, coords.dropFirst())" in bubbles
    assert "Self.clipSegment(" in bubbles
    assert "toConvex: geo" in bubbles
    assert "puckRect.insetBy(dx: -Self.overlayClearance" in bubbles
    assert "Self.visibleBubbleAnchor(" in bubbles
    assert "occupied.append(pill.insetBy(dx: -4, dy: -4))" in bubbles
    draw = decl_body(src, "private func drawEtaBubble")
    assert "Self.etaBubbleRect(" in draw
    assert "guard let pill else { return nil }" in draw
    assert "ctx.move(to: anchor)" in draw
    assert "ctx.setStrokeColor(currentStyle.alternativeBubbleFill)" in draw
    assert "ctx.setLineWidth(2)" in draw
    assert "framePerspective?.skyRow" in draw
    assert "scratch.bubbleSlots[alt.id] = state" in draw
    assert "needsBubbleRetry = true" in draw
    placement = decl_body(src, "static func etaBubbleRect")
    for token in ("+ 24", "visibleSpan(", "navCardRadius + overlayClearance",
                  "occupied.contains", "rect.insetBy(dx: -8, dy: -8)",
                  "segment($0.0, $0.1, intersects: clearance)"):
        assert token in placement
    tick = decl_body(src, "private func tickOnMain")
    assert "if frame.needsBubbleRetry { frameDirty = true }" in tick
