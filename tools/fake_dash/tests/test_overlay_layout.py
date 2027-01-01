"""
Dash-frame overlays stay on the dash's round glass, off its turn card, and
off each other.

The geometry is measured on the real dash (docs/dash-visible-area.md): the
glass shows a circle of the 526x300 frame, and while navigating the dash
draws its own turn card as a disc over the bottom-left. This ports the
layout math of the fixed overlays from `MapViewSource.swift` (constants
parsed from the source, so a retune is checked too) and asserts, for every
combination of overlays that can be on screen together and every text
width up to past the width-fit cap, that:

- every overlay is inside the visible circle with `overlayClearance` to
  spare (corners included),
- nothing reaches into the turn card (plus clearance),
- the weather pill, notice card and zoom OSD overlap nothing else,
  including the heading puck (the pill stays beside it, never above it:
  that's the route ahead; a long label switches to a short hazard name).

Text widths can't be measured here (no UIFont), so the widths are swept.
"""
from __future__ import annotations

import functools
import itertools
import math
import pathlib
import re

from tests.swift_source import decl_body, strip_comments

ROOT = pathlib.Path(__file__).resolve().parents[3]
SRC = (ROOT / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text()
DOC = (ROOT / "docs" / "dash-visible-area.md").read_text()
W, H = 526, 300


def const(name: str) -> float:
    return float(re.search(rf"static let {name}(?:: CGFloat)? = ([0-9.]+)", SRC).group(1))


def point(name: str) -> tuple[float, float]:
    m = re.search(rf"static let {name} = CGPoint\(x: ([0-9.]+), y: ([0-9.]+)\)", SRC)
    return float(m.group(1)), float(m.group(2))


@functools.cache
def local(fn: str, name: str) -> float:
    body = strip_comments(decl_body(SRC, fn))
    return float(re.search(rf"(?:let|var) {name}: CGFloat = ([0-9.]+)", body).group(1))


def ivar(name: str) -> float:
    return float(re.search(rf"private let {name}: CGFloat = ([0-9.]+)", SRC).group(1))


PILL = "fileprivate func drawWeatherAlert(into ctx: CGContext)"
CARD = "fileprivate func drawNotice(into ctx: CGContext)"
BAR = "fileprivate func drawProgressBar(into ctx: CGContext)"
ZOOM = "private func drawZoomOsd(into ctx: CGContext)"
SUNSET = "fileprivate func drawSunsetPill(into ctx: CGContext)"

VIS_C, VIS_R = point("visibleCenter"), const("visibleRadius")
NAV_C, NAV_R = point("navCardCenter"), const("navCardRadius")
CLEAR = const("overlayClearance")
SIGN_D, SIGN_M = const("speedLimitSignDiameter"), const("speedLimitSignMargin")
SEC_W, SEC_H = (float(v) for v in re.search(
    r"sectionPanelSize = CGSize\(width: ([0-9.]+), height: ([0-9.]+)\)", SRC).groups())
SEC_GAP = const("sectionPanelGap")
BAR_L, BAR_R = const("progressBarLeftInset"), const("progressBarRightInset")
STRIP_TOP, BAR_ZONE = const("bottomStripTop"), const("progressBarZoneHeight")
PILL_H = const("weatherPillHeight")
PUCK_R = 14 * ivar("puckScale")
PUCK_C = (W / 2, H / 2 + H * ivar("forwardBiasFraction"))
PUCK = (PUCK_C[0] - PUCK_R, PUCK_C[1] - PUCK_R, PUCK_C[0] + PUCK_R, PUCK_C[1] + PUCK_R)


def visible_span(y0: float, y1: float) -> tuple[float, float]:
    dy = max(abs(y0 - VIS_C[1]), abs(y1 - VIS_C[1]))
    r = VIS_R - CLEAR
    half = math.sqrt(max(0.0, r * r - dy * dy))
    return VIS_C[0] - half, VIS_C[0] + half


def overlaps(a, b) -> bool:
    return a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]


def on_glass(r) -> bool:
    """All four corners inside the visible circle minus the clearance."""
    return all(math.hypot(x - VIS_C[0], y - VIS_C[1]) <= VIS_R - CLEAR + 1e-6
               for x in (r[0], r[2]) for y in (r[1], r[3]))


def off_nav_card(r, disc: bool = False) -> bool:
    if disc:    # the zoom OSD is a disc: centre distance, not its box corner
        cx, cy, rr = (r[0] + r[2]) / 2, (r[1] + r[3]) / 2, (r[2] - r[0]) / 2
        return math.hypot(cx - NAV_C[0], cy - NAV_C[1]) >= NAV_R + CLEAR + rr - 1e-6
    px = min(max(NAV_C[0], r[0]), r[2])
    py = min(max(NAV_C[1], r[1]), r[3])
    return math.hypot(px - NAV_C[0], py - NAV_C[1]) >= NAV_R + CLEAR - 1e-6


def pill_room(sign: bool, section: bool, bar: bool):
    """(rect without the text, text room) for the weather pill."""
    m = local(PILL, "margin")
    chrome = 2 * local(PILL, "padX") + local(PILL, "glyphSize") + local(PILL, "gap")
    sign_bump = SIGN_D + 8 if (sign or section) else 0
    bar_bump = BAR_ZONE + 4 - m if bar else 0
    y = H - m - PILL_H - max(sign_bump, bar_bump)
    max_x = min(W - m, visible_span(y, y + PILL_H)[1])
    return chrome, y, max_x, max_x - (PUCK[2] + CLEAR) - chrome


def pill_rect(sign: bool, section: bool, bar: bool, text_w: float):
    chrome, y, max_x, room = pill_room(sign, section, bar)
    text_w = min(text_w, room)
    return (max_x - chrome - text_w, y, max_x, y + PILL_H)


def notice_rect(text_w: float):
    pad_x, pad_y = local(CARD, "padX"), local(CARD, "padY")
    glyph, gap, font = local(CARD, "glyphSize"), local(CARD, "gap"), local(CARD, "fontSize")
    card_h = pad_y + max(glyph, font) + pad_y
    y = NAV_C[1] - NAV_R - CLEAR - card_h
    lo, hi = visible_span(y, y + card_h)
    text_w = min(text_w, hi - lo - (2 * pad_x + glyph + gap))
    w = 2 * pad_x + glyph + gap + text_w
    x = VIS_C[0] - w / 2
    return (x, y, x + w, y + card_h)


def zoom_rect():
    r = local(ZOOM, "r")
    ring = local(ZOOM, "ringHalf")
    cy = H - BAR_ZONE - CLEAR - r - ring
    reach = NAV_R + CLEAR + r + ring
    cx = NAV_C[0] + math.sqrt(reach * reach - (cy - NAV_C[1]) ** 2)
    return (cx - r, cy - r, cx + r, cy + r)


def sunset_rect(text_w: float):
    m = local(SUNSET, "margin")
    chrome = 2 * local(SUNSET, "padX") + local(SUNSET, "glyphSize") + local(SUNSET, "gap")
    y = H - m - PILL_H - (SIGN_D + 8) - 8 - PILL_H
    max_x = min(W - m, visible_span(y, y + PILL_H)[1])
    return (max_x - chrome - text_w, y, max_x, y + PILL_H)


def rects(sign, section, bar, notice, pill_w, notice_w, sunset_w=0) -> dict:
    out = {"zoom_osd": zoom_rect(), "puck": PUCK}
    sign_top = H - SIGN_M - SIGN_D
    if sign:
        out["sign"] = (W - SIGN_M - SIGN_D, sign_top, W - SIGN_M, H - SIGN_M)
    if section:
        x = W - SIGN_M - SIGN_D - SEC_GAP - SEC_W
        out["section"] = (x, sign_top - 2, x + SEC_W, sign_top - 2 + SEC_H)
    if bar:
        out["bar"] = (BAR_L, STRIP_TOP, W - BAR_R, H - 1)   # to the last pixel row
    out["pill"] = pill_rect(sign, section, bar, pill_w)
    if notice:
        out["notice"] = notice_rect(notice_w)
    elif sunset_w:    # hidden while a notice is up
        out["sunset"] = sunset_rect(sunset_w)
    return out


PILL_WIDTHS = range(20, 420, 5)      # real labels ~110-210 px at 18 pt
NOTICE_WIDTHS = range(40, 520, 20)
SUNSET_WIDTHS = (0, 30, 60, 90, 110)  # 0 = no pill; "18:40" ~50, "12:59 PM" ~85 px


def test_geometry_matches_measured_doc():
    assert "centre (262, 263), radius 264" in DOC
    assert "centre (79, 228), radius 68" in DOC
    assert VIS_C == (262, 263) and VIS_R == 264
    assert NAV_C == (79, 228) and NAV_R == 68
    assert CLEAR >= 4   # doc: keep 4 px off both


def test_layout_math_matches_source():
    pill = strip_comments(decl_body(SRC, PILL))
    assert "max(signBump, barBump)" in pill
    assert "Self.progressBarZoneHeight + 4 - margin" in pill
    assert "Self.visibleSpan(minY: originY, maxY: originY + pillH).upperBound" in pill
    assert "let originY = frameSize.height - margin - pillH - max(signBump, barBump)" in pill
    assert ("let maxTextW = maxX - (puckRect.maxX + Self.overlayClearance)"
            " - chromeW") in pill
    assert "let label = Self.weatherShortTitle(alert.title) + distText" in pill
    assert "fontSize *= maxTextW / textW" in pill
    # Short name first, font shrink only after it.
    assert pill.index("weatherShortTitle(") < pill.index("fontSize *= maxTextW / textW")
    assert "let pill = CGRect(x: maxX - pillW, y: originY, width: pillW, height: pillH)" in pill
    card = strip_comments(decl_body(SRC, CARD))
    assert ("let originY = Self.navCardCenter.y - Self.navCardRadius"
            " - Self.overlayClearance - cardH") in card
    assert "let span = Self.visibleSpan(minY: originY, maxY: originY + cardH)" in card
    assert ("let maxTextW = span.upperBound - span.lowerBound"
            " - (padX + glyphSize + gap + padX)") in card
    assert "fontSize *= maxTextW / textW" in card
    assert "let originX = Self.visibleCenter.x - cardW / 2" in card
    zoom = strip_comments(decl_body(SRC, ZOOM))
    assert ("let cy = frameSize.height - Self.progressBarZoneHeight"
            " - Self.overlayClearance - r - ringHalf") in zoom
    assert "let reach = Self.navCardRadius + Self.overlayClearance + r + ringHalf" in zoom
    assert "ctx.setLineWidth(2.6)" in zoom and local(ZOOM, "ringHalf") >= 1.3
    assert "let dy = cy - Self.navCardCenter.y" in zoom
    assert "let cx = Self.navCardCenter.x + (reach * reach - dy * dy).squareRoot()" in zoom
    assert "let r = 14 * puckScale" in SRC
    # ...which is the white ring drawHeadingArrow fills (scaled by puckScale).
    arrow = decl_body(SRC, "private func drawHeadingArrow(")
    assert "ctx.scaleBy(x: scale ?? puckScale, y: scale ?? puckScale)" in arrow
    assert "fillEllipse(in: CGRect(x: -14, y: -14, width: 28, height: 28))" in arrow
    assert "let cy = frameSize.height / 2 + frameSize.height * forwardBiasFraction" in SRC
    span = strip_comments(decl_body(SRC, "fileprivate static func visibleSpan("))
    assert "max(abs(minY - visibleCenter.y), abs(maxY - visibleCenter.y))" in span
    assert "let r = visibleRadius - overlayClearance" in span
    assert BAR_ZONE >= H - STRIP_TOP
    strip = strip_comments(decl_body(SRC, "private func bottomStrip("))
    assert "CGRect(x: x0, y: Self.bottomStripTop, width: x1 - x0," in strip
    bar = strip_comments(decl_body(SRC, BAR))
    assert "let stripEnd = frameSize.width - Self.progressBarRightInset" in bar
    assert "bottomStrip(from: Self.progressBarLeftInset, to: stripEnd)" in bar
    # The puck stays on the strip at both ends of the line.
    assert "let x0 = Self.progressBarLeftInset + puckRadius + endGap" in bar
    assert "let x1 = stripEnd - puckRadius - endGap" in bar
    r, y = local(BAR, "puckRadius"), local(BAR, "midY")
    assert "at: CGPoint(x: here, y: midY), scale: puckRadius / 14, pointingRight: true)" in bar
    assert "if pointingRight { ctx.rotate(by: -.pi / 2) }" in arrow   # Y is up here
    assert local(BAR, "endGap") >= 0 and STRIP_TOP <= y - r and y + r <= H - 1


def test_overlays_on_glass_off_card_and_not_overlapping():
    for combo in itertools.product([False, True], repeat=4):
        for pw in PILL_WIDTHS:
            for nw, sw in itertools.product(NOTICE_WIDTHS if combo[3] else [0],
                                            [0] if combo[3] else SUNSET_WIDTHS):
                r = rects(*combo, pw, nw, sw)
                for name, rect in r.items():
                    assert on_glass(rect), (combo, pw, nw, sw, name, rect)
                    assert off_nav_card(rect, name == "zoom_osd"), (combo, pw, nw, sw, name, rect)
                for a, b in itertools.combinations(r, 2):
                    assert not overlaps(r[a], r[b]), (combo, pw, nw, sw, a, b)


def test_sunset_pill_layout_matches_source():
    # The sunset pill sits one slot above the weather pill's highest
    # (sign-lifted) spot, at the glass edge, and steps aside for a notice.
    body = strip_comments(decl_body(SRC, SUNSET))
    assert "guard let text = navOverlayState?.sunsetText, activeNotice == nil else { return }" in body
    assert ("let weatherTop = frameSize.height - margin - pillH"
            " - (Self.speedLimitSignDiameter + 8)") in body
    assert "let originY = weatherTop - 8 - pillH" in body
    assert "Self.visibleSpan(minY: originY, maxY: originY + pillH).upperBound" in body
    assert "let pill = CGRect(x: maxX - pillW, y: originY, width: pillW, height: pillH)" in body
    assert "let pillH = Self.weatherPillHeight" in body
    # The sign bump is the weather pill's tallest lift, so the slot holds.
    assert SIGN_D + 8 >= BAR_ZONE + 4 - local(PILL, "margin")
    # Fed by the nav overlay state, drawn in the compose pipeline.
    assert "var sunsetText: String? = nil" in SRC
    assert "drawSunsetPill(into: ctx)" in strip_comments(SRC)
    loop = (ROOT / "TripperDashPP" / "Navigation" / "ActiveNavLoop.swift").read_text()
    # The Weather alerts toggle gates it too: no separate sunset setting.
    assert "sunsetText: settings.weatherAlertsEnabled ? cachedSunsetText(" in loop
    assert "sunsetAlertEnabled" not in (
        ROOT / "TripperDashPP" / "Navigation" / "Models" / "DashNavSettings.swift").read_text()


TITLES = re.findall(r'WeatherAlert\(title: "([^"]+)"', (
    ROOT / "TripperDashPP" / "RideAlerts" / "WeatherAlertService.swift").read_text())


def short_title(title: str) -> str:
    body = strip_comments(decl_body(SRC, "fileprivate static func weatherShortTitle("))
    for case, short in re.findall(r'case ([^:]+): return "([^"]+)"', body):
        if title in re.findall(r'"([^"]+)"', case):
            return short
    return title


def test_every_long_title_has_a_short_name():
    assert len(set(TITLES)) >= 12
    for t in set(TITLES):
        assert short_title(t) in {"Rain", "Snow", "Wind", "Fog", "Frost", "Ice", "Storm"}, t


def test_short_weather_labels_keep_full_size():
    # The pill never sits over the route ahead: it stays beside the puck.
    # The widest short label, "Storm 100 km", is ~142 px at 18 pt in DejaVu
    # Sans Bold (a stand-in that runs wider than SF Bold); every short
    # label must fit there at full size in every sign / section / bar combo.
    for sign, section, bar in itertools.product([False, True], repeat=3):
        _, y, _, room = pill_room(sign, section, bar)
        assert y + PILL_H > PUCK[1] - CLEAR, "pill expected beside the puck"
        assert room >= 142, (sign, section, bar, room)


def test_draw_text_clip_keeps_the_full_glyph_height():
    # drawText flips to Y-up with the baseline at y 0. The clip must reach
    # well above the cap height (~0.7 em) and below the descenders, or the
    # tops of capitals, digits and the "i" dot are cut off.
    body = strip_comments(decl_body(SRC, "private static func drawText("))
    m = re.search(r"ctx\.clip\(to: CGRect\(x: 0, y: (-?[0-9.]*) \* fontSize, "
                  r"width: width, height: fontSize \* ([0-9.]+)\)\)", body)
    below, height = -float(m.group(1)), float(m.group(2))
    assert below >= 0.3, below
    assert height - below >= 1.0, height - below
    assert "ctx.translateBy(x: origin.x, y: origin.y + fontSize)" in body


def test_overlay_text_weight_is_shared():
    # Measured with the weight drawText draws, or the clip eats a glyph.
    for fn in (PILL, CARD):
        assert "weight: Self.overlayTextWeight" in decl_body(SRC, fn)
    assert "weight: overlayTextWeight" in decl_body(SRC, "private static func drawText(")


def test_demo_preview_uses_the_measured_dash_geometry():
    # The demo dash preview clips to the same glass and puts the turn card
    # on the same disc the overlays are laid out against.
    src = (ROOT / "TripperDashPP" / "UI" / "DashPreviewPanel.swift").read_text()
    glass = strip_comments(decl_body(src, "static var glass: Path"))
    assert "let c = MapViewSource.visibleCenter, r = MapViewSource.visibleRadius" in glass
    assert ".clipShape(Self.glass)" in strip_comments(decl_body(src, "private var dash:"))
    card = strip_comments(decl_body(src, "private func turnCard("))
    assert "let r = MapViewSource.navCardRadius" in card
    assert ".position(MapViewSource.navCardCenter)" in card
    assert "private static let width: CGFloat = 526" in src
    assert "private static let frameHeight: CGFloat = 300" in src


TAPE = "fileprivate func drawCompassTape(into ctx: CGContext)"


def test_compass_fits_between_the_puck_and_the_bottom_edge():
    body = strip_comments(decl_body(SRC, TAPE))
    assert "guard bottomRow != .off, rideProgress == nil else { return }" in body
    assert "let cx = puckCenter.x" in body
    assert "let half = cx - Self.progressBarLeftInset" in body
    assert "bottomStrip(from: cx - half, to: cx + half)" in body
    assert "let boxTop = puckRect.maxY + Self.overlayClearance + boxLine / 2" in body
    cx, half = PUCK_C[0], PUCK_C[0] - BAR_L
    strip = (cx - half, STRIP_TOP, cx + half, H - 1)   # last pixel row
    line, box_half = local(TAPE, "boxLine") / 2, local(TAPE, "boxHalf")
    box_bottom = local(TAPE, "boxBottom")
    box = (cx - box_half - line, PUCK[3] + CLEAR, cx + box_half + line, box_bottom + line)
    # Capitals and digits are ~0.71 em tall: the degrees stay inside the box,
    # the letters between its tip and the ticks.
    caps = 0.71 * local(TAPE, "fontSize")
    degrees, letters = local(TAPE, "degreesBaseline"), local(TAPE, "baseline")
    assert box[1] + 2 * line <= degrees - caps and degrees <= box_bottom - line
    assert box_bottom + 3 <= letters - caps and letters <= 295
    assert "let tickTop: CGFloat = mark.label == nil ? 296 : 295" in body
    for r in (strip, box):
        assert on_glass(r) and off_nav_card(r), r
        assert not overlaps(r, PUCK) and not overlaps(r, zoom_rect()), r
        for sign in (False, True):
            for section in (False, True):
                others = rects(sign, section, False, False, 20, 0)
                for name in ("sign", "section"):
                    assert name not in others or not overlaps(r, others[name]), (r, name)
                for w in PILL_WIDTHS:
                    assert not overlaps(r, pill_rect(sign, section, True, w)), (r, w)
    # Drawn right after the bar; the weather pill lifts for either.
    compose = strip_comments(SRC)
    assert compose.index("drawProgressBar(into: ctx)\n") < compose.index("drawCompassTape(into: ctx)")
    assert "let barBump: CGFloat = bottomRow != .off" in strip_comments(decl_body(SRC, PILL))
    loop = (ROOT / "TripperDashPP" / "Navigation" / "ActiveNavLoop.swift").read_text()
    assert "if settings.bottomRow == .progress {" in loop
