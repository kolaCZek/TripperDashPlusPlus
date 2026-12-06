"""
Tests for the connect-first navigation gate, as implemented in:

  - TripperDashPP/UI/MapPickerView.swift
    (controlButton: "Start navigation" only renders in
    (.picking, .connected) where isPlanning; planning while not
    connected shows "Connect & start navigation" instead (tapping it
    arms auto-start — see test_nav_autostart.py).
    startNavigation(plan:) also hard-guards on .connected and bounces
    to connect() if the link dropped between render and tap.)

Rationale: navigation IS projection onto the dash. Starting it with no
link is meaningless — the rider would "navigate" with nothing on the
TFT. So the Start CTA is gated behind a live connection. A drop DURING
navigation is NOT gated here — that's the reconnect path's job (see
test_reconnect_state_machine.py); this gate is purely about START.

Python mirror of the gate decision, structured like the other mirror
suites. Models the (mode, link_state, is_planning) → control mapping
and the startNavigation guard.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from .swift_source import decl_body, strip_comments

REPO = Path(__file__).resolve().parents[3]
PICKER = REPO / "TripperDashPP" / "UI" / "MapPickerView.swift"
APP_STATUS = REPO / "TripperDashPP" / "App" / "AppStatus.swift"


class Mode:
    PICKING = "picking"
    NAVIGATING = "navigating"
    TRANSITIONING = "transitioning"


class LinkState:
    IDLE = "idle"
    CONNECTING = "connecting"
    HANDSHAKING = "handshaking"
    RECONNECTING = "reconnecting"
    CONNECTED = "connected"
    ERROR = "error"


# Control identifiers returned by the mirror of `controlButton`.
class Control:
    SWITCHING = "switching"
    STOP_NAV = "stop_nav"
    CONNECTING = "connecting"
    RECONNECTING = "reconnecting"
    START_PLAN = "start_plan"          # the gated "Start navigation"
    CONNECTED_IDLE = "connected_idle"
    CONNECT = "connect"                # "Connect to dash" / "Connect & start navigation"
    CONNECT_AND_STOP = "connect_and_stop"  # mid-ride, link down: Connect above Stop


def control_for(mode: str, link: str, is_planning: bool) -> str:
    """Mirror of MapPickerView.controlButton's switch — same case order."""
    if mode == Mode.TRANSITIONING:
        return Control.SWITCHING
    if mode == Mode.NAVIGATING:
        # offersConnectMidRide: Connect above Stop while the link is down.
        if link in (LinkState.IDLE, LinkState.ERROR, LinkState.RECONNECTING):
            return Control.CONNECT_AND_STOP
        return Control.STOP_NAV
    # mode == picking from here.
    if link in (LinkState.CONNECTING, LinkState.HANDSHAKING):
        return Control.CONNECTING
    if link == LinkState.RECONNECTING:
        return Control.RECONNECTING
    if link == LinkState.CONNECTED and is_planning:
        return Control.START_PLAN
    if link == LinkState.CONNECTED:
        return Control.CONNECTED_IDLE
    # idle / error.
    return Control.CONNECT


@dataclass
class FakeStarter:
    """Mirror of the startNavigation(plan:) guard."""

    link: str
    is_streaming: bool = False
    plan_computed: bool = True

    nav_started: bool = False
    connect_called: bool = False
    stream_started: bool = False

    def start_navigation(self) -> None:
        if not self.plan_computed:
            return
        # Connect-first hard guard.
        if self.link != LinkState.CONNECTED:
            self.connect_called = True
            return
        self.nav_started = True
        if not self.is_streaming:
            self.stream_started = True


# --- The bug being fixed ----------------------------------------------------


def test_start_is_NOT_offered_when_planning_but_disconnected():
    """The whole point: a laid-out plan while idle must NOT show Start."""
    for link in (LinkState.IDLE, LinkState.ERROR):
        ctrl = control_for(Mode.PICKING, link, is_planning=True)
        assert ctrl == Control.CONNECT, f"link={link} wrongly offered {ctrl}"


def test_start_is_offered_only_when_connected_and_planning():
    ctrl = control_for(Mode.PICKING, LinkState.CONNECTED, is_planning=True)
    assert ctrl == Control.START_PLAN


def test_planning_while_connecting_shows_progress_not_start():
    for link in (LinkState.CONNECTING, LinkState.HANDSHAKING):
        ctrl = control_for(Mode.PICKING, link, is_planning=True)
        assert ctrl == Control.CONNECTING


def test_planning_while_reconnecting_shows_reconnect_not_start():
    ctrl = control_for(Mode.PICKING, LinkState.RECONNECTING, is_planning=True)
    assert ctrl == Control.RECONNECTING


# --- Non-planning states unchanged ------------------------------------------


def test_connected_without_plan_shows_idle_prompt():
    ctrl = control_for(Mode.PICKING, LinkState.CONNECTED, is_planning=False)
    assert ctrl == Control.CONNECTED_IDLE


def test_idle_without_plan_shows_connect():
    ctrl = control_for(Mode.PICKING, LinkState.IDLE, is_planning=False)
    assert ctrl == Control.CONNECT


def test_navigating_always_keeps_stop_and_offers_connect_when_link_is_down():
    # During navigation the Stop control stays put whatever the link does.
    # With the link down (or still reconnecting) Connect sits above it:
    # Stop-only made the rider end the ride to get Connect back (TestFlight
    # report, 1.1.0).
    for name, link in vars(LinkState).items():
        if name.startswith("_"):
            continue
        ctrl = control_for(Mode.NAVIGATING, link, is_planning=False)
        down = link in (LinkState.IDLE, LinkState.ERROR, LinkState.RECONNECTING)
        assert ctrl == (Control.CONNECT_AND_STOP if down else Control.STOP_NAV), link


# --- startNavigation guard --------------------------------------------------


def test_start_navigation_blocked_when_not_connected():
    s = FakeStarter(link=LinkState.IDLE)
    s.start_navigation()
    assert s.nav_started is False
    assert s.connect_called is True   # bounces to connect instead


def test_start_navigation_proceeds_when_connected():
    s = FakeStarter(link=LinkState.CONNECTED)
    s.start_navigation()
    assert s.nav_started is True
    assert s.stream_started is True
    assert s.connect_called is False


def test_start_navigation_does_not_double_stream():
    s = FakeStarter(link=LinkState.CONNECTED, is_streaming=True)
    s.start_navigation()
    assert s.nav_started is True
    assert s.stream_started is False  # already streaming → no restart


def test_start_navigation_race_drop_between_render_and_tap():
    """UI showed Start (was connected) but the link dropped just before
    the tap landed → guard catches it, no nav into the void."""
    s = FakeStarter(link=LinkState.RECONNECTING)
    s.start_navigation()
    assert s.nav_started is False
    assert s.connect_called is True


# --- Swift drift guards: Connect mid-ride ------------------------------------
#
# TestFlight 1.1.0: "if the app gets disconnected while navigation is active,
# reconnecting doesn't work and the navigation needs to be stopped before we
# are able to connect back." The bar was `case (.navigating, _)` → Stop only,
# for every link state, so Connect came back only after Stop.


def _picker() -> str:
    return strip_comments(PICKER.read_text(encoding="utf-8"))


def test_swift_ride_bars_offer_connect_while_link_is_down():
    ctrl = decl_body(_picker(), "private var controlButton")
    for case in ("case (.navigating, _):", "case (.freeRiding, _):"):
        arm = ctrl[ctrl.index(case) + len(case):]
        arm = arm[:arm.index("case (")]
        assert "rideConnectControl" in arm, case
    offers = decl_body(_picker(), "static func offersConnectMidRide")
    assert "case .idle, .error, .reconnecting: true" in offers
    assert "case .connecting, .handshaking, .connected: false" in offers
    ride = decl_body(_picker(), "private var rideConnectControl")
    assert "Self.offersConnectMidRide(status.bikeLink.state)" in ride
    assert "connectControl" in ride


def test_swift_connect_mid_reconnect_joins_wifi_without_a_second_flow():
    # A Connect tapped while the loop retries joins the Wi-Fi and wakes the
    # loop (`BikeLink.connect()` from .reconnecting → wakeReconnect). It must
    # not flip the link to .connecting first: that would start a second
    # connect flow next to the running reconnect loop on the same :2002.
    src = strip_comments(APP_STATUS.read_text(encoding="utf-8"))
    body = decl_body(src, "func connect(to bike: SavedBike")
    assert "let rejoin = bikeLink.state == .reconnecting" in body
    assert "if !rejoin { bikeLink.beginWifiJoin() }" in body
    assert body.index("let rejoin") < body.index("joinTask = Task")


def test_swift_reconnect_resumes_navigation_on_the_dash():
    # Any .connected while navigating (auto-reconnect or a hand Connect)
    # restarts the full nav entry: route card → START_NAV → post-z2 card →
    # RTP. That's what puts the ride back on a rebooted dash.
    src = strip_comments(APP_STATUS.read_text(encoding="utf-8"))
    obs = decl_body(src, "private func observeBikeLink")
    branch = obs[obs.index("&& self.activeNavigator.isNavigating"):]
    branch = branch[:branch.index("} else if")]
    assert "await self.startStreaming()" in branch
    start = decl_body(src, "func startStreaming() async")
    order = ["await bikeLink.sendRouteCard(", "await bikeLink.sendNavStart()",
             "await bikeLink.sendRouteCardKeepalive(", "s.start()"]
    idx = [start.index(t) for t in order]
    assert idx == sorted(idx)


def test_swift_hand_rejoin_review_fixes():
    # PR #279 review round 1, findings 1-4.
    src = strip_comments(APP_STATUS.read_text(encoding="utf-8"))
    body = decl_body(src, "func connect(to bike: SavedBike")
    # 1: a failed mid-reconnect join is reported to the rider, not through
    #    reportJoinFailure (which only acts on a fresh .connecting attempt).
    arm = body[body.index("case .failed(let reason) where rejoin:"):]
    arm = arm[:arm.index("case .failed(let reason):")]
    assert "rejoinFailure =" in arm and "reportJoinFailure" not in arm
    # 2: progress while the tap's join runs (link stays .reconnecting).
    assert "rejoinInFlight = rejoin" in body
    assert "defer { if joinGeneration == generation { rejoinInFlight = false } }" in body
    assert body.index("let generation = joinGeneration") < body.index("joinTask = Task")
    # Round 2: a failure belongs to its outage; cleared once the link leaves
    # .reconnecting, so a later drop doesn't show the old message.
    obs = decl_body(src, "private func observeBikeLink")
    assert "if state != .reconnecting { self.rejoinFailure = nil; self.rejoinInFlight = false }" in obs
    # 3: a hand tap renews the reconnect budget before waking the loop.
    ok = body[body.index("case .alreadyJoined, .joined:"):]
    assert ok.index("if rejoin { bikeLink.renewReconnectBudget() }") < ok.index("bikeLink.connect()")
    # 4: mid-ride connecting/handshaking shows progress + Cancel.
    ride = decl_body(_picker(), "private var rideConnectControl")
    assert "status.rejoinInFlight" in ride
    assert ride.index("status.rejoinInFlight") < ride.index("Self.offersConnectMidRide")
    assert "connectingControl" in ride
    # The failure text is shown only while still reconnecting.
    pill = decl_body(_picker(), "private var linkErrorText")
    assert "case .reconnecting: status.rejoinFailure" in pill
    assert "case .error: status.lastError" in pill
