"""Place search must not be biased towards a guessed country.

Without a GPS fix the completer used a 600 km box around the centre of the
Czech Republic, so a rider in India got suggestions near Prague (#267).
"""
import pathlib

SRC = (pathlib.Path(__file__).resolve().parents[3]
       / "TripperDashPP/Navigation/LocalSearchService.swift").read_text(encoding="utf-8")


def test_no_fix_means_whole_world_not_a_guessed_country():
    assert "czechRepublicCenter" not in SRC
    assert "completer.region = MKCoordinateRegion(.world)" in SRC
