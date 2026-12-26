"""
Guard for the universal dash-notice overlay + "free ride after arrival"
behaviour, wired in:

  - TripperDashPP/Map/DashNotice.swift
    (DashNotice model + DashNoticeLevel: info / warning / critical)
  - TripperDashPP/Map/MapViewSource.swift
    (`showNotice(_:)` entry point, `activeNotice` state with time-based
     expiry, `drawNotice` / `drawNoticeGlyph` render path)
  - TripperDashPP/UI/MapPickerView.swift
    (`finishArrival` drops into free ride — `transitionToFreeRideInPlace()`,
     or `startFreeRide()` if no stream is running — + raises a "You've arrived"
     info notice — now STANDARD behaviour, no opt-out setting)

Rider feedback (8/2026): after arriving, the dash sat on the blank nav-logo
screen. Fix: keep the live map up via free-ride AND show a centred "You've
arrived" notice for a few seconds. The notice primitive is generic so any
part of the app can surface info/warning/critical messages on the dash.

Static-source guard (no Xcode / MapKit in CI): parse the Swift sources and
assert the wiring is present and correctly gated.
"""

from __future__ import annotations

import re
from pathlib import Path


def _repo_root() -> Path:
    return Path(__file__).resolve().parents[3]


def _read(rel: str) -> str:
    return (_repo_root() / rel).read_text(encoding="utf-8")


def _map_source_src() -> str:
    return _read("TripperDashPP/Map/MapViewSource.swift")


def _map_picker_src() -> str:
    return _read("TripperDashPP/UI/MapPickerView.swift")


def _finish_arrival_body() -> str:
    src = _map_picker_src()
    start = src.index("private func finishArrival()")
    nxt = src.index("private func ", start + 10)
    body = src[start:nxt]
    # Strip // comment tails so prose doesn't get mistaken for code.
    return "\n".join(re.sub(r"//.*$", "", line) for line in body.splitlines())


# --- DashNotice model -------------------------------------------------------


def test_notice_model_has_three_levels():
    src = _read("TripperDashPP/Map/DashNotice.swift")
    for level in ("case info", "case warning", "case critical"):
        assert level in src, f"DashNoticeLevel missing {level!r}"
    assert "struct DashNotice" in src
    # Each level must define an accent colour.
    assert "var accent: CGColor" in src


# --- MapViewSource wiring ---------------------------------------------------


def test_show_notice_entry_point_exists():
    src = _map_source_src()
    assert "func showNotice(_ notice: DashNotice?)" in src, (
        "MapViewSource must expose showNotice(_:) as the universal entry point"
    )


def test_notice_is_drawn_in_composite_path():
    """drawNotice must be called in the frame composite, AFTER the map/pill
    overlays so it sits on top."""
    src = _map_source_src()
    assert "drawNotice(into: ctx)" in src, "composite path must call drawNotice"
    # Ordering: drawNotice must come after drawProgressBar (drawn last of the
    # map overlays) so the notice is on top.
    prog = src.index("        drawProgressBar(into: ctx)\n")
    assert src.index("        drawNotice(into: ctx)\n") > prog, (
        "drawNotice must be sequenced after drawProgressBar")


def test_notice_auto_expires():
    """The notice must self-clear on expiry (time-based, no timer)."""
    src = _map_source_src()
    # showNotice stamps an expiry; drawNotice clears once past it.
    assert "expiresAt" in src
    assert "activeNotice = nil" in src


def test_notice_duration_is_clamped():
    src = _map_source_src()
    assert re.search(r"max\(1, min\(15, notice\.duration\)\)", src), (
        "showNotice must clamp duration to a sane band"
    )


# --- Arrival wiring ---------------------------------------------------------


def test_finish_arrival_starts_free_ride_unconditionally():
    """Free-ride after arrival is now STANDARD — gated only on the dash link
    being up, NOT on any setting."""
    body = _finish_arrival_body()
    assert "startFreeRide()" in body
    assert ".connected" in body
    # The removed opt-out setting must not reappear.
    assert "resumeFreeRideAfterArrival" not in body, (
        "free-ride after arrival is standard now — no opt-out setting"
    )


def test_finish_arrival_shows_arrived_notice():
    body = _finish_arrival_body()
    assert "showNotice(" in body, "arrival must raise a dash notice"
    assert "arrived" in body.lower(), "the notice should say the rider arrived"
    assert ".info" in body, "arrival notice should be info level"


def test_setting_fully_removed():
    """The reverted opt-out setting must be gone from the settings model+UI."""
    assert "resumeFreeRideAfterArrival" not in _read(
        "TripperDashPP/Navigation/Models/DashNavSettings.swift"
    )
    assert "resumeFreeRideAfterArrival" not in _read(
        "TripperDashPP/UI/StreamingView.swift"
    )
    # Store key must be back to v11 (never shipped v12).
    assert 'storeKey = "dashNavSettings.v11"' in _read(
        "TripperDashPP/Navigation/Models/DashNavSettings.swift"
    )


def test_dash_notice_is_in_pbxproj():
    """DashNotice.swift is a NEW source file — in a manual (non-synchronized)
    Xcode project it must be wired into the build phase or it compiles nowhere
    and every showNotice call site fails on the macOS CI build."""
    pbx = _read("TripperDashPP/TripperDashPP.xcodeproj/project.pbxproj")
    assert "PBXFileSystemSynchronizedRootGroup" not in pbx, (
        "project migrated to synchronized groups — drop this manual check"
    )
    assert "DashNotice.swift in Sources" in pbx, (
        "DashNotice.swift missing from PBXSourcesBuildPhase (won't compile)"
    )
    assert "path = DashNotice.swift" in pbx, (
        "DashNotice.swift has no PBXFileReference"
    )


# --- Arrival overshoot detection --------------------------------------------
#
# Rider feedback (8/2026): on a real ride, arriving at the destination did
# nothing and continuing on spun the navigation back toward the target — the
# 25 m radius was too tight for a ~1 Hz fix at speed and a roadside
# destination was overshot without ever landing inside the radius, so the
# fix fell through to the off-route/reroute path. Fix in ActiveNavigator:
# a wider capture zone that arms arrival, plus an overshoot check (remaining
# climbs back up after the closest approach).


def _active_navigator_src() -> str:
    return _read("TripperDashPP/Navigation/ActiveNavigator.swift")


def test_arrival_radius_stays_tight():
    """Radius stays tight at 25 m — the overshoot guard, not a wider radius,
    handles a fix skipping past it at speed."""
    src = _active_navigator_src()
    assert "destinationArrivalThreshold: CLLocationDistance = 25" in src, (
        "final-destination arrival radius should stay at 25 m"
    )


def test_arrival_has_capture_zone_and_overshoot():
    """Arrival must arm on a wider capture zone and also fire on overshoot."""
    src = _active_navigator_src()
    assert "arrivalCaptureRadius" in src, "missing wider capture zone"
    assert "arrivalArmed" in src, "missing arrival arming flag"
    assert "minRemainingSinceArmed" in src, "missing closest-approach tracker"
    # The overshoot branch must exist alongside the inside-radius branch.
    assert "let overshot" in src and "insideRadius || overshot" in src, (
        "arrival must fire on EITHER inside-radius OR overshoot"
    )


def test_arrival_state_is_reset_with_underway_guard():
    """The new arrival state must be reset everywhere hasBeenUnderway is,
    or a stale closest-approach floor would leak into the next ride."""
    src = _active_navigator_src()
    # +1: `replacePlan` (mid-ride route edit) re-arms the capture zone for a
    # possibly new destination but keeps `hasBeenUnderway` — the ride goes on.
    assert src.count("arrivalArmed = false") == src.count("hasBeenUnderway = false") + 1, (
        "arrivalArmed must be reset wherever hasBeenUnderway is reset"
    )
    from tests.swift_source import decl_body
    replace = decl_body(src, "func replacePlan(")
    assert "self.arrivalArmed = false" in replace
    assert "self.minRemainingSinceArmed = .greatestFiniteMagnitude" in replace
    assert "hasBeenUnderway" not in replace
    assert src.count("minRemainingSinceArmed = .greatestFiniteMagnitude") >= 3, (
        "minRemainingSinceArmed must be reset on seed/leg-seed/stop"
    )


def test_underway_arms_on_movement_for_short_routes():
    """A route that starts already inside the arrival radius (destination at
    the end of the street) never crosses the distance-based arm gate, so
    hasBeenUnderway must also arm on physical movement from the start."""
    src = _active_navigator_src()
    assert "rideStartCoordinate" in src, "missing ride-start tracker"
    assert "underwayMovementThreshold" in src, "missing movement-based arm threshold"
    assert "PolylineMath.haversine(start, coord) > underwayMovementThreshold" in src, (
        "hasBeenUnderway must arm on movement past the jitter threshold"
    )
    # Must be reset wherever the other arrival state is.
    assert src.count("rideStartCoordinate = nil") >= 3, (
        "rideStartCoordinate must be reset on seed/leg-seed/stop"
    )


def test_proximity_fallback_for_stationary_close_destination():
    """A destination a few metres away that the rider never rides toward
    must still confirm arrival: dwelling inside the radius while stationary
    for a few seconds triggers a proximity fallback, independent of
    hasBeenUnderway."""
    src = _active_navigator_src()
    assert "stationaryInRadiusSince" in src, "missing proximity dwell timer"
    assert "proximityDwellSeconds" in src, "missing dwell duration"
    assert "stationaryJitterThreshold" in src, "missing stationary jitter band"
    # The fallback must NOT be gated on hasBeenUnderway (that's the whole
    # point — it covers the case where underway never arms). Check the
    # CODE only, stripping // comment tails (which mention the flag).
    fallback = src[src.index("Proximity fallback"):]
    fallback = fallback[:fallback.index("F6: no per-fix")]
    fallback_code = "\n".join(
        re.sub(r"//.*$", "", line) for line in fallback.splitlines()
    )
    assert "hasBeenUnderway" not in fallback_code, (
        "proximity fallback must be independent of hasBeenUnderway"
    )
    assert src.count("stationaryInRadiusSince = nil") >= 3, (
        "dwell timer must be reset on seed/leg-seed/stop"
    )






def test_draw_text_resets_the_text_matrix():
    """The notice text was drawn upside down after arrival (Martin, 10/2026).

    `drawText` is the Core Text path for the notice card (text and the "i" /
    "!" glyphs). The text matrix isn't part of the graphics state, and the
    speed-limit sign / average-speed panel draw earlier in the same frame
    through UIKit (`NSString.draw`), which leaves the matrix flipped. So
    `drawText` must reset it itself, before `CTLineDraw`.
    """
    from tests.swift_source import decl_body, strip_comments
    body = strip_comments(decl_body(_map_source_src(), "private static func drawText("))
    reset = body.find("ctx.textMatrix = .identity")
    assert reset != -1, "drawText must reset ctx.textMatrix before drawing"
    assert reset < body.find("CTLineDraw(line, ctx)")
    # The UIKit draws that dirty the matrix really do run before the notice.
    src = _map_source_src()
    order = [src.find(f"{f}(into: ctx)\n") for f in
             ("drawSpeedLimitSign", "drawSpeedSectionPanel", "drawNotice")]
    assert -1 not in order and order == sorted(order)


# --- Dash "exit navigation" (0x12) outside navigation ------------------------


class _Ride:
    """The state behind the dash's Exit: `AppStatus` (free ride, stream), the
    navigator (`isNavigating`, the hook the picker sets) and the picker's
    `stopNavigation` / `finishArrival`."""

    def __init__(self, *, dispatch_on_state=True, arrival_clears_hook=True):
        self.navigating = self.free_riding = self.streaming = self.staged_plan = False
        self.hook = None
        self.dispatch_on_state = dispatch_on_state
        self.arrival_clears_hook = arrival_clears_hook

    def start_navigation(self):
        self.navigating = self.streaming = True
        self.hook = self.stop_navigation

    def stop_navigation(self):
        self.navigating = self.streaming = self.staged_plan = False
        self.hook = None

    def start_free_ride(self):
        self.free_riding = self.streaming = True

    def stop_free_ride(self):
        if self.free_riding:
            self.free_riding = self.streaming = False

    def arrive(self):
        self.navigating = False
        self.free_riding = True          # the stream goes on in place
        if self.arrival_clears_hook:
            self.hook = None

    def exit_pressed(self):
        if not self.dispatch_on_state or self.navigating:
            if self.hook:
                self.hook()
        else:
            self.stop_free_ride()

    def reconnect_starts_a_free_ride(self):
        return self.free_riding          # `observeBikeLink`: the rider's intent


def test_dash_exit_ends_whichever_ride_is_on():
    for start in (_Ride.start_navigation, _Ride.start_free_ride,
                  lambda r: (r.start_navigation(), r.arrive())):
        r = _Ride()
        start(r)
        r.exit_pressed()
        assert not (r.streaming or r.navigating or r.reconnect_starts_a_free_ride())


def test_dash_exit_after_the_free_ride_leaves_a_plan_being_built():
    r = _Ride()
    r.start_navigation()
    r.arrive()
    r.stop_free_ride()                   # from the phone
    r.staged_plan = True
    r.exit_pressed()
    assert r.staged_plan


def test_the_old_exit_did_nothing_or_left_a_ghost_ride():
    r = _Ride(dispatch_on_state=False, arrival_clears_hook=False)
    r.start_free_ride()
    r.exit_pressed()
    assert r.streaming                   # ignored
    r = _Ride(dispatch_on_state=False, arrival_clears_hook=False)
    r.start_navigation()
    r.arrive()
    r.exit_pressed()
    assert not r.streaming and r.reconnect_starts_a_free_ride()
    # Clearing the hook alone still ignores the press.
    r = _Ride(dispatch_on_state=False)
    r.start_navigation()
    r.arrive()
    r.exit_pressed()
    assert r.streaming


def test_swift_dash_exit_matches_the_mirror():
    from tests.swift_source import decl_body, strip_comments
    wire = strip_comments(decl_body(_read("TripperDashPP/App/AppStatus.swift"), "private func wireDashButtons()"))
    case = " ".join(wire[wire.index("case .exitNav:"):].split())
    assert case.startswith(
        "case .exitNav: self.cancelWaitingStarts() if self.activeNavigator.isNavigating { self.activeNavigator.onExitNavRequested?() } "
        "else { self.stopFreeRide() }"), case
    body = _finish_arrival_body()
    clear = body.index("status.activeNavigator.onExitNavRequested = nil")
    assert body.index("status.activeNavigator.stop()") < clear < body.index("transitionToFreeRideInPlace()")
