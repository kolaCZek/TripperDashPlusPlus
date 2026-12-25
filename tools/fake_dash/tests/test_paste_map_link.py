"""
Drift guards: a map link pasted into Search goes to its place (#325).

When "Share to TripperDash++" hangs on a phone, the rider can paste the
Google Maps link into Search instead. The link is resolved by the same
resolver the share uses (short link expanded, Google place pinned), without
the share screen in between. On the home screen a route link plans the whole
route as a share does; where one place fits (add stop, quick slot) the
route's last stop is picked, and a round trip says so instead.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

ROOT = Path(__file__).resolve().parents[3] / "TripperDashPP"
SHEET = strip_comments((ROOT / "UI/Navigation/DestinationSearchSheet.swift").read_text(encoding="utf-8"))
APP = (ROOT / "App/AppStatus.swift").read_text(encoding="utf-8")


def test_only_a_supported_map_link_offers_the_row():
    link = decl_body(SHEET, "private var pastedLink")
    assert "SharedDestinationResolver.firstURL(in: search.query)" in link
    assert "SharedDestinationResolver.isSupportedMapsURL(url)" in link
    assert "!SharedDestinationResolver.isCalimoto(url)" in link   # a track import, not a place
    assert "linkSection" in decl_body(SHEET, "var body: some View")
    row = decl_body(SHEET, "private var linkSection")
    assert "if let link = pastedLink {" in row and "Task { await openLink(link) }" in row


def test_a_late_result_never_acts_on_a_cancelled_or_edited_search():
    open_ = decl_body(SHEET, "private func openLink(")
    after = open_[open_.index("SharedDestinationResolver.resolve("):]
    assert open_.index("let typed = search.query") < open_.index("SharedDestinationResolver.resolve(")
    assert after.index("guard search.query == typed else { return }") < after.index("switch r {")
    # the Plus Code geocode is a second await: checked again before the pick
    plus = open_[open_.index("status.geocodeSharedStop("):]
    assert plus.index("if search.query == typed { pickLinked(dest) }") < plus.index("search.query = hint")
    failed = plus[plus.index("pickLinked(dest)"):]
    assert failed.index("guard search.query == typed else { return }") < failed.index("search.query = hint")
    assert '.onDisappear { search.query = "" }' in SHEET   # what makes Cancel a changed query


def test_the_link_is_resolved_like_a_share_and_picked():
    open_ = decl_body(SHEET, "private func openLink(")
    assert "placeLocator: { await status.googlePlacePin($0) }" in open_   # same Google pin as a share
    wp = open_[open_.index("case .waypoints(let stops):"):open_.index("case .searchHint")]
    # home screen: the whole route goes to the share planner
    assert wp.index("if stops.count > 1, let onRoute {") < wp.index("onRoute(r)") < wp.index("stops.last?.coordinate")
    # one place: the destination (last stop), named from it, never the start of a round trip
    assert "let name = stops.last?.name" in wp and "if let c = stops.last?.coordinate {" in wp
    assert wp.index("isSameSpot(c, start)") < wp.index("pickLinked(")
    pick = decl_body(SHEET, "private func pickLinked(")
    assert pick.index("status.recentDestinationsStore.record(dest)") < pick.index("onPick(dest)") < pick.index("dismiss()")
    # no pin: a Plus Code placed as a share does, else the name searched; never silent
    tail = open_[open_.index("guard let hint, !hint.isEmpty else {"):]
    assert "resolveError = " in tail
    assert tail.index("SharedDestinationResolver.splitPlusCode(hint) != nil") < tail.index("search.query = hint")
    assert "defer { resolving = false }" in open_
    assert "if let err = resolveError ?? search.lastError {" in SHEET   # the link's error isn't hidden
    assert ".onChange(of: search.query) { resolveError = nil }" in SHEET   # ...nor kept over new typing


def test_only_the_home_screen_plans_a_pasted_route():
    picker = (ROOT / "UI/MapPickerView.swift").read_text(encoding="utf-8")
    handler = decl_body(picker, "private var pastedRouteHandler")
    assert "guard slotToFill == nil, !addingStopToPlan else { return nil }" in handler
    assert handler.index('status.shareProgress = "Finding the shared place…"') < handler.index("status.beginPlanningFromShared(r)")
    assert "defer { status.shareProgress = nil }" in handler
    assert "onRoute: pastedRouteHandler)" in picker
    # the other searches pass no handler: one place only
    for f in ("UI/Navigation/SavedRouteDetailView.swift", "UI/Navigation/EditRouteSheet.swift"):
        assert "onRoute:" not in (ROOT / f).read_text(encoding="utf-8")


def test_the_app_lends_its_place_pin_and_plus_code_geocode():
    assert "\n    func googlePlacePin(_ url: URL) async -> URL? {" in APP
    assert "if rideActive { return nil }" in decl_body(APP, "func googlePlacePin(")   # no web map mid-ride
    assert "\n    func geocodeSharedStop(" in APP


def test_a_short_link_follow_fails_fast_and_says_why():
    src = (ROOT / "Navigation/SharedDestinationResolver.swift").read_text(encoding="utf-8")
    follow = decl_body(src, "static func followRedirect(")
    # waiting for connectivity also waits on a blocked host, and hides the error
    assert "config.waitsForConnectivity = false" in follow
    assert "config.timeoutIntervalForResource = 15" in follow
    # ~15 s in all: a host that never answers can't use 10 s per try
    assert "r.timeoutInterval = min(10, max(1, deadline.timeIntervalSinceNow))" in follow
    pause = follow.index("if failed { try? await Task.sleep(for: .seconds(1)) }")
    assert follow.index("let deadline = Date.now + 15") < pause
    assert pause < follow.index("guard Date.now < deadline else { break }") < follow.index("session.data(")
    assert "failed = true" in follow
    assert 'for method in ["HEAD", "GET", "HEAD", "GET"] {' in follow   # a short dropout is retried
    # the log names the host and the error, never the shared link
    line = next(l for l in follow.splitlines() if "log.warning(" in l)
    assert 'url.host ?? "-", privacy: .public' in line and "outcome, privacy: .public" in line
    assert "absoluteString" not in follow and "localizedDescription" not in follow


def test_a_short_link_that_does_not_open_is_named_as_the_problem():
    open_ = decl_body(SHEET, "private func openLink(")
    incoming = decl_body(APP, "func handleIncomingURL(")
    for body in (open_, incoming):
        assert "if target == nil { unopened = $0 }" in body
        assert "unopened.map { SharedDestinationResolver.unopenedMessage($0) }" in body
    assert incoming.count("urlFollower: follow)") == 2   # passthrough and raw link
