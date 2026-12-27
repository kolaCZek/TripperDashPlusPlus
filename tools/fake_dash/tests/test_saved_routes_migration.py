"""The saved-route library: one file per route, and the take-over of the single
UserDefaults value that builds up to 2.0.0 (2) kept. `SavedRoutesStorageTests`
runs both on a real disk; these guards cover what a test can't interrupt."""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src() -> str:
    return strip_comments((APP / "Navigation" / "SavedRoutesStore.swift").read_text("utf-8"))


def test_the_old_value_is_only_ever_read():
    src = _src()
    assert "defaults.data(forKey: v1Key)" in src
    assert "defaults.set(" not in src and "removeObject" not in src


def test_a_route_is_written_before_the_save_returns_and_the_marker_last():
    src = _src()
    write = decl_body(src, "private func write(_ route: SavedRoute)")
    assert write.index("try data.write(to: url, options: .atomic)") < write.index("return true")
    assert "Task" not in src and "DispatchQueue" not in src     # nothing left to finish after the tap
    for f in ("func add(", "func replace(", "func rename(", "func updatePoints(", "func setRoadDistance("):
        assert "persist(" in decl_body(src, f), f
    over = decl_body(src, "private func takeOverV1()")
    assert over.index("if !write(route)") < over.index("guard allWritten else { return }") \
        < over.index(".write(to: v1MarkerURL")
    # A phone not unlocked yet reads no file: that isn't an empty library.
    assert "if load() { takeOverV1() }" in decl_body(src, "init(defaults: UserDefaults")
