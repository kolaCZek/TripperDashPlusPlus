"""Closing Search calls off a pick that is still being looked up.

A tapped place takes a network call to resolve. The sheet's Cancel only closed
the sheet: the place was still applied seconds later (a new destination, a stop,
a favourite). Every picker mode goes through the one `finishPick`. The rule
itself runs in `OSMPlaceSearchTests`.
"""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def test_the_sheet_applies_only_what_still_counts():
    sheet = strip_comments((APP / "UI/Navigation/DestinationSearchSheet.swift").read_text("utf-8"))
    pick = decl_body(sheet, "func finishPick(")
    guard = "guard let dest = try await search.resolveUnlessEdited(resolve) else { return }"
    assert pick.index(guard) < pick.index("onPick(")
    # The other three have the place at the tap (recent, OSM hit, pasted link);
    # a new one that waits for a lookup belongs in finishPick.
    assert sheet.count("onPick(") == 4
    cancel = decl_body(sheet, 'Button("Cancel")')
    assert cancel.index('search.query = ""') < cancel.index("dismiss()")
