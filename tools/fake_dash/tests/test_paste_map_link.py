"""
Drift guards: a map link pasted into Search goes to its place (#325).

When "Share to TripperDash++" hangs on a phone, the rider can paste the
Google Maps link into Search instead. The link is resolved by the same
resolver the share uses (short link expanded, Google place pinned), without
the share screen in between.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

ROOT = Path(__file__).resolve().parents[3] / "TripperDashPP"
SHEET = strip_comments((ROOT / "UI/Navigation/DestinationSearchSheet.swift").read_text(encoding="utf-8"))


def test_only_a_supported_map_link_offers_the_row():
    link = decl_body(SHEET, "private var pastedLink")
    assert "SharedDestinationResolver.firstURL(in: search.query)" in link
    assert "SharedDestinationResolver.isSupportedMapsURL(url)" in link
    assert "!SharedDestinationResolver.isCalimoto(url)" in link   # a track import, not a place
    assert "linkSection" in decl_body(SHEET, "var body: some View")
    row = decl_body(SHEET, "private var linkSection")
    assert "if let link = pastedLink {" in row and "Task { await openLink(link) }" in row


def test_the_link_is_resolved_like_a_share_and_picked():
    open_ = decl_body(SHEET, "private func openLink(")
    assert "SharedDestinationResolver.resolve(" in open_
    assert "placeLocator: { await status.googlePlacePin($0) }" in open_   # same Google pin as a share
    picked = open_[open_.index("case .waypoints(let stops):"):open_.index("case .searchHint")]
    assert "stops.last?.coordinate" in picked                          # the destination, not the start
    assert picked.index("onPick(dest)") < picked.index("dismiss()") < picked.index("return")
    # no pin: the place name is searched, never a dead end without a word
    tail = open_[open_.index("if let hint, !hint.isEmpty {"):]
    assert "search.query = hint" in tail and "resolveError =" in tail
    assert "defer { resolving = false }" in open_


def test_the_app_lends_its_place_pin_to_the_sheet():
    app = (ROOT / "App/AppStatus.swift").read_text(encoding="utf-8")
    assert "\n    func googlePlacePin(_ url: URL) async -> URL? {" in app
    assert "if rideActive { return nil }" in decl_body(app, "func googlePlacePin(")   # no web map mid-ride
