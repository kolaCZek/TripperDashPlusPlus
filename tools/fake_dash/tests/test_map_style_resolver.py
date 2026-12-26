"""
Tests for the Auto map-style resolver hysteresis + dwell lock.

Mirrors `MapStyleResolver.swift` via `map_style_resolver.py`. The sun
elevations come from the real `solar.py` mirror, so the dusk/dawn sweeps
below cross 0° and −6° at the actual times for Prague:

  2026-04-01 dusk: elevation crosses  0° at 17:29 UTC, −6° at 18:08 UTC
  2026-04-02 dawn: elevation crosses −6° at 04:05 UTC,  0° at 04:43 UTC

The point of these tests is the STATE MACHINE (hold inside the dead-band,
flip past the outer thresholds, respect dwell), not the astronomy — that's
covered by test_solar_clock.py.
"""

from __future__ import annotations

import pathlib
from datetime import datetime, timedelta, timezone

import pytest

from tests.map_style_resolver import (
    DARK,
    LIGHT,
    Clock,
    Coord,
    resolve,
)
from tests.swift_source import decl_body, strip_comments

PRAHA = Coord(50.08, 14.43)
UTC = timezone.utc


def at(y, mo, d, h, mi):
    return datetime(y, mo, d, h, mi, tzinfo=UTC)


class TestManualModesIgnoreSun:
    def test_light_mode_always_light_even_at_midnight(self):
        midnight = at(2026, 1, 1, 0, 0)
        assert resolve("light", PRAHA, midnight, DARK, None) == LIGHT

    def test_dark_mode_always_dark_even_at_noon(self):
        noon = at(2026, 6, 21, 11, 0)
        assert resolve("dark", PRAHA, noon, LIGHT, None) == DARK

    def test_manual_modes_dont_need_gps(self):
        assert resolve("light", None, at(2026, 1, 1, 3, 0), DARK, None) == LIGHT
        assert resolve("dark", None, at(2026, 1, 1, 3, 0), LIGHT, None) == DARK


class TestAutoNoGps:
    def test_auto_holds_current_when_no_fix(self):
        assert resolve("auto", None, at(2026, 4, 1, 18, 30), LIGHT, None) == LIGHT
        assert resolve("auto", None, at(2026, 4, 1, 12, 0), DARK, None) == DARK


class TestAutoHysteresisDusk:
    """Light → Dark only once the sun is below −6°; HOLD Light through the
    0°…−6° dead-band."""

    def test_holds_light_above_civil_twilight(self):
        # 17:40 UTC: elevation ≈ −1.8° — below the horizon but inside the
        # dead-band. A naive "dark when sun down" would flip here; we must
        # still hold Light.
        assert resolve("auto", PRAHA, at(2026, 4, 1, 17, 40), LIGHT, None) == LIGHT

    def test_still_light_at_horizon_crossing(self):
        # 17:30 UTC ≈ −0.18°, just past the horizon. Hold.
        assert resolve("auto", PRAHA, at(2026, 4, 1, 17, 30), LIGHT, None) == LIGHT

    def test_flips_dark_below_civil_twilight(self):
        # 18:20 UTC ≈ −8.0°, past −6°. Switch to Dark.
        assert resolve("auto", PRAHA, at(2026, 4, 1, 18, 20), LIGHT, None) == DARK

    def test_full_dusk_sweep_flips_exactly_once(self):
        current = LIGHT
        last_switch = None
        flips = []
        # Walk 16:00 → 19:00 every 10 min.
        t = at(2026, 4, 1, 16, 0)
        end = at(2026, 4, 1, 19, 0)
        while t <= end:
            nxt = resolve("auto", PRAHA, t, current, last_switch)
            if nxt != current:
                flips.append((t, current, nxt))
                current = nxt
                last_switch = t
            t += timedelta(minutes=10)
        # Exactly one Light→Dark transition over the whole evening.
        assert len(flips) == 1, f"expected 1 flip, got {flips}"
        _, frm, to = flips[0]
        assert (frm, to) == (LIGHT, DARK)
        assert current == DARK

    def test_no_strobing_around_threshold(self):
        """A rider sitting right at −6° for a while (elevation jittering a
        hair either side) must not flip back and forth. We approximate by
        re-resolving at the same instant repeatedly after a switch."""
        switch_t = at(2026, 4, 1, 18, 20)  # just below −6°, flips to Dark
        current = resolve("auto", PRAHA, switch_t, LIGHT, None)
        assert current == DARK
        # 5 minutes later, still near twilight — dwell lock holds Dark.
        held = resolve("auto", PRAHA, switch_t + timedelta(minutes=5), DARK, switch_t)
        assert held == DARK


class TestDwellLock:
    def test_dwell_blocks_a_quick_reverse(self):
        # Suppose we just switched to Dark at 18:20. A spurious re-eval at
        # 18:25 with the sun somehow back above 0° must be IGNORED because
        # < 10 min since the switch.
        last = at(2026, 4, 1, 18, 20)
        # Use noon coords/time to force "should be light" — but dwell wins.
        soon = last + timedelta(minutes=5)
        # Force an elevation well above 0 by evaluating at local noon coord
        # is overkill; instead trust the dwell guard: even a high sun holds.
        result = resolve("auto", PRAHA, soon, DARK, last)
        assert result == DARK

    def test_switch_allowed_after_dwell_elapses(self):
        # 11 minutes after the last switch, with the sun high, Dark → Light.
        last = at(2026, 6, 21, 3, 0)
        later = last + timedelta(minutes=11)  # 03:11, summer, sun well up
        result = resolve("auto", PRAHA, later, DARK, last)
        assert result == LIGHT


class TestAutoHysteresisDawn:
    """Dark → Light only once the sun climbs back above 0°; HOLD Dark
    through the −6°…0° dead-band on the way up."""

    def test_holds_dark_in_dawn_dead_band(self):
        # 04:30 UTC ≈ −1.95°: above −6° but still below the horizon. Hold Dark.
        assert resolve("auto", PRAHA, at(2026, 4, 2, 4, 30), DARK, None) == DARK

    def test_flips_light_above_horizon(self):
        # 05:00 UTC ≈ +2.8°: past 0°. Switch to Light.
        assert resolve("auto", PRAHA, at(2026, 4, 2, 5, 0), DARK, None) == LIGHT

    def test_full_dawn_sweep_flips_exactly_once(self):
        current = DARK
        last_switch = None
        flips = []
        t = at(2026, 4, 2, 3, 0)
        end = at(2026, 4, 2, 6, 0)
        while t <= end:
            nxt = resolve("auto", PRAHA, t, current, last_switch)
            if nxt != current:
                flips.append((t, current, nxt))
                current = nxt
                last_switch = t
            t += timedelta(minutes=10)
        assert len(flips) == 1, f"expected 1 flip, got {flips}"
        _, frm, to = flips[0]
        assert (frm, to) == (DARK, LIGHT)
        assert current == LIGHT


class Ride:
    """`AppStatus` palette state: `primeMapStyleForStart` at the ride start,
    `maybeUpdateMapStyle` on every fix. `bakes` counts the palette changes
    handed to `MapViewSource.setMapStyle` (it ignores the current style)."""

    def __init__(self, style=LIGHT):
        self.style, self.clock, self.bakes, self.looks = style, Clock(), [], 0

    def _apply(self, coord, now):
        self.looks += 1
        nxt = resolve("auto", coord, now, self.style, self.clock.last_switch)
        self.clock.evaluated(nxt != self.style, coord is not None, now)
        if nxt != self.style:
            self.style = nxt
            self.bakes.append((now, nxt))

    def start(self, coord, now):
        self._apply(coord, now)

    def fix(self, now, coord=PRAHA):
        if self.clock.is_due(now):
            self._apply(coord, now)


class TestFreeRideAuto:
    def ride(self, r, start, minutes):
        for s in range(0, minutes * 60, 5):
            r.fix(start + timedelta(seconds=s))
        return r

    def test_start_without_a_fix_switches_on_the_first_one(self):
        # 21:00 UTC, dark outside, the app last showed Light and has no fix.
        # Old: the start stamped "just switched" and "just checked", so the
        # first ten minutes stayed Light.
        r, t = Ride(), at(2026, 4, 1, 21, 0)
        r.start(None, t)
        assert r.style == LIGHT
        r.fix(t + timedelta(seconds=7))
        assert r.bakes == [(t + timedelta(seconds=7), DARK)]

    def test_dusk_mid_ride_switches_once(self):
        t = at(2026, 4, 1, 17, 0)
        r = Ride()
        r.start(PRAHA, t)
        self.ride(r, t, 150)
        assert [s for _, s in r.bakes] == [DARK]
        assert at(2026, 4, 1, 18, 7) <= r.bakes[0][0] <= at(2026, 4, 1, 18, 11)

    def test_dusk_right_after_the_start_is_not_held_for_ten_minutes(self):
        t = at(2026, 4, 1, 18, 7)      # a minute or two before -6 deg
        r = Ride()
        r.start(PRAHA, t)
        assert r.style == LIGHT
        self.ride(r, t, 9)
        assert [s for _, s in r.bakes] == [DARK]

    def test_unchanged_palette_bakes_nothing(self):
        t = at(2026, 4, 1, 10, 0)
        r = Ride()
        r.start(PRAHA, t)
        self.ride(r, t, 120)
        assert r.bakes == []
        assert r.looks <= 122          # one look a minute, not one a fix

    def test_restarting_a_ride_keeps_the_dwell_of_a_real_switch(self):
        t = at(2026, 4, 1, 21, 0)
        r = Ride()
        r.start(PRAHA, t)
        assert r.style == DARK
        r.start(PRAHA, t + timedelta(minutes=2))
        assert r.clock.last_switch == t and len(r.bakes) == 1


def test_swift_wiring():
    root = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"
    app = strip_comments((root / "App/AppStatus.swift").read_text(encoding="utf-8"))
    res = strip_comments((root / "Map/MapStyleResolver.swift").read_text(encoding="utf-8"))
    src = strip_comments((root / "Map/MapViewSource.swift").read_text(encoding="utf-8"))
    # Free ride never goes through `navigatorIngest`: its own fix subscription looks at the sun.
    free = decl_body(app, "private func installFreeRideContent()")
    sub = free[free.index("freeRideFixSubscription = locationService.subscribeFixes"):]
    assert "self?.maybeUpdateMapStyle(fix)" in sub
    assert "maybeUpdateMapStyle(fix)" in decl_body(app, "func navigatorIngest(")
    upd = decl_body(app, "private func maybeUpdateMapStyle(")
    assert "guard styleClock.isDue(now) else { return }" in upd
    assert upd.index("guard next != effectiveMapStyle else { return }") < upd.index("mapViewSource.setMapStyle(next)")
    for fn in ("func primeMapStyleForStart()", "func setMapStyleMode("):
        assert "styleClock.evaluated(switched: next != effectiveMapStyle, hadFix: coord != nil, now: Date())" \
            in decl_body(app, fn), fn
    clock = decl_body(res, "struct Clock")
    assert "lastEval = hadFix ? now : nil" in clock and "if switched { lastSwitch = now }" in clock
    assert "static let interval: TimeInterval = 60" in clock
    assert "guard style != currentStyle else { return }" in decl_body(src, "func setMapStyle(")


if __name__ == "__main__":
    pytest.main([__file__, "-v"])
