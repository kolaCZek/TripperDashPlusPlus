"""
"What's new" sheet wiring (no Swift compiler on the host).

The show/skip decision is covered by Swift tests (`WhatsNewTests`); this pins
what a release or a refactor could silently break:
  - the sheet's text version matches the app's marketing version, so a new
    minor release can't ship last version's text (it would never show);
  - the decision runs in App.init, before the launch can save anything;
  - the sheet waits for a calm home screen (no ride, connect, request, share)
    and is deferred on any launch through a URL (widget, share, Live Activity)
    or a Siri/Shortcuts ride brought to the foreground.
"""

from __future__ import annotations

import re
from pathlib import Path

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return (APP / rel).read_text(encoding="utf-8")


def test_text_version_matches_marketing_version():
    versions = set(re.findall(r"MARKETING_VERSION = ([0-9.]+);",
                              _src("TripperDashPP.xcodeproj/project.pbxproj")))
    assert len(versions) == 1, versions
    minor = ".".join(versions.pop().split(".")[:2])
    m = re.search(r'static let version = "([0-9.]+)"', _src("UI/StreamingView.swift"))
    assert m and m.group(1) == minor, "update WhatsNewView's text and WhatsNew.version for this release"


def test_decided_at_launch_and_shown_only_on_a_calm_home_screen():
    assert "WhatsNew.pending = WhatsNew.evaluate()" in _src("App/TripperDashPPApp.swift")
    picker = _src("UI/MapPickerView.swift")
    gate = picker[picker.index("private var whatsNewGateOpen: Bool {"):]
    gate = gate[:gate.index("\n    }")]
    for cond in ("WhatsNew.pending", "shareGateOpen", "!isPlanning", "!status.isStreaming",
                 "status.bikeLink.state == .idle", "status.pendingRideRequest == nil",
                 "status.pendingShare == nil", '(status.pendingSearchHint ?? "").isEmpty'):
        assert cond in gate, cond
    assert "WhatsNew.markSeen()" in picker, "without it the sheet shows on every launch"
    # The URL/Siri deferrals only clear a plain static var; the settle task
    # sees it because it re-reads the live gate after its wait.
    assert "stillOpen() else { return }" in picker
    handler = _src("App/AppStatus.swift")
    handler = handler[handler.index("func handleIncomingURL(_ url: URL) {"):]
    assert "WhatsNew.pending = false" in handler[:handler.index("\n    }")], \
        "a widget/share launch must defer the sheet (async work stages nothing at first)"
    intents = _src("App/RideIntents.swift")
    # Every Siri/Shortcuts hand-off to the foreground opens without a URL.
    # ...and the deferral runs before the hand-off, not in the continuation.
    n = intents.count("needsToContinueInForegroundError(")
    assert n == 2 and len(re.findall(
        r"WhatsNew\.pending = false[^\n]*\n\s*throw (?:intent\.)?needsToContinueInForegroundError\(",
        intents)) == n
    assert "|| showEditRoute || showWhatsNew" in picker, "the sheet must close the share gate"
