"""Place search must not be biased towards a guessed country.

Without a GPS fix the completer used a 600 km box around the centre of the
Czech Republic, so a rider in India got suggestions near Prague (#267).
"""
import pathlib
import re

SRC = (pathlib.Path(__file__).resolve().parents[3]
       / "TripperDashPP/Navigation/LocalSearchService.swift").read_text(encoding="utf-8")


def test_no_fix_means_whole_world_not_a_guessed_country():
    assert "czechRepublicCenter" not in SRC
    assert "completer.region = MKCoordinateRegion(.world)" in SRC


def test_a_first_fix_after_the_sheet_opened_still_biases_search():
    sheet = (pathlib.Path(__file__).resolve().parents[3]
             / "TripperDashPP/UI/Navigation/DestinationSearchSheet.swift").read_text(encoding="utf-8")
    assert ".onChange(of: status.locationService.lastFix == nil)" in sheet


SHEET = (pathlib.Path(__file__).resolve().parents[3]
         / "TripperDashPP/UI/Navigation/DestinationSearchSheet.swift").read_text(encoding="utf-8")


def test_osm_search_respects_photon_fair_use():
    # #267: OSM places via Photon. Debounced, 3+ characters, previous request
    # cancelled, identifiable User-Agent (public Nominatim forbids
    # search-as-you-type, Photon allows it under fair use).
    body = SRC[SRC.index("private func searchOSM("):SRC.index("static func photonDestinations(")]
    assert "https://photon.komoot.io/api/" in body
    assert body.index("osmTask?.cancel()") < body.index("guard text.count >= 3")
    assert "Task.sleep(for: .milliseconds(500))" in body
    assert body.index("Task.sleep(") < body.index("URLSession.shared.data(")
    assert 'setValue(appUserAgent, forHTTPHeaderField: "User-Agent")' in body
    # Position rounded to ~1 km, as the privacy policy says.
    assert '"%.2f"' in body and '"%.3f"' not in body
    # Clearing the field also drops the OSM rows.
    q = SRC[SRC.index("private func applyQuery()"):SRC.index("private func searchOSM(")]
    assert "osmTask?.cancel()" in q and "applyOSM([])" in q and "searchOSM(trimmed)" in q


def test_osm_rows_use_the_list_crash_guards():
    # Same "Invalid Number Of Items In Section" guards as the Apple rows:
    # unchanged snapshots skipped, no animation, ids = offset + content.
    apply = SRC[SRC.index("func applyOSM("):]
    assert "guard !unchanged else { return }" in apply
    assert "tx.disablesAnimations = true" in apply
    sec = SHEET[SHEET.index("private var osmSection"):SHEET.index("private func pick(")]
    assert "id: \\.offset" not in sec
    assert '"\\($0.offset)\\u{1F}\\($0.element.name)' in sec
    assert 'Text("© OpenStreetMap contributors")' in sec
    assert "search.osmOnly" in sec
    assert '.onDisappear { search.query = "" }' in SHEET


def test_no_request_has_a_hard_coded_app_version():
    app = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"
    hits = [p.name for p in app.rglob("*.swift") if re.search(r"TripperDashPP/\d", p.read_text(encoding="utf-8"))]
    assert not hits, hits
