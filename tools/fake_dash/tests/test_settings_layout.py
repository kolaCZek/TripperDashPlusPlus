"""Settings layout guard: Bikes and (Debug/TestFlight) Export log on the root
page, everything else one page per category (Map, Dash display, Navigation,
About), Support on its own.

Swift doesn't compile on the Linux host, so this pins which page each
setting lives on and that the root page stays short.
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

SRC = strip_comments(
    (Path(__file__).resolve().parents[3] / "TripperDashPP" / "UI" / "StreamingView.swift").read_text("utf-8")
)


def page(name: str) -> str:
    return decl_body(SRC, f"private struct {name}: View")


def test_root_has_bikes_categories_and_support_only():
    root = decl_body(SRC, "var body: some View")
    assert 'Text("Bikes")' in root
    order = ("MapSettings()", "DashDisplaySettings()", "NavigationSettings()", 'Picker("Maps"',
             "LogExportSection()", "ProSettings()", "AboutSettings()", "SupportView()")
    # The Apple / Google switch under the categories (#316); Export log
    # (Debug/TestFlight only) and TripperDash++ Pro right above About.
    assert [root.index(p) for p in order] == sorted(root.index(p) for p in order), order
    # Demo mode is the only switch left on the root page, Maps the only picker.
    assert root.count("Toggle(") == 1 and 'Toggle("Demo mode"' in root
    assert root.count("Picker(") == 1 and "Stepper(" not in root
    # Google without Pro opens the paywall instead of switching.
    choose = decl_body(SRC, "private func chooseMaps(")
    assert "guard Pro.shared.isActive else { showPaywall = true; return }" in choose
    assert SRC.count('Picker("Maps"') == 1, "the switch lives on the root page only"
    # The segmented control must not flicker: Apple, and Google when nothing
    # is to be asked first, are set synchronously in the setter; only the
    # paywall / terms path goes through a Task.
    assert "set: { pickMaps($0) }" in SRC
    pick = decl_body(SRC, "private func pickMaps(")
    assert pick.index("status.dashNavSettings.mapProvider = provider") < pick.index("Task { await chooseMaps")
    # The allowance and its renewal date at first glance, under the switch.
    assert root.index('Picker("Maps"') < root.index("if Pro.shared.isActive { AllowanceBar() }") < root.index("LogExportSection()")


def test_each_setting_on_its_page():
    where = {
        "MapSettings": ['Picker("Appearance"', 'Text("3D map")', 'Picker("Bottom row"', "MapCacheSection()",
                        "MapStylePage()", "MapCredits(look: status.mapStyleSettings.look)"],
        "DashDisplaySettings": ['Picker("Units"', 'Picker("Decimal separator"', 'Picker("Clock"',
                                'Text("Incoming call")', 'Text("Weather alerts")'],
        "NavigationSettings": ['Text("Spoken turn-by-turn")', 'Picker("Language"', 'Text("Speed cameras")',
                               'Text("Speak speed-camera alerts")', 'Text("Road hazards")',
                               'Text("Speak road-hazard alerts")', 'Picker("Speed limit"',
                               'Text("Speak speed-limit warnings")', '"Speeding tolerance',
                               'Text("Auto-reroute around traffic")'],
        "AboutSettings": ['LabeledContent("Version"', '"Report a bug"', '"Check permissions"'],
    }
    for name, items in where.items():
        body = page(name)
        for item in items:
            assert item in body, (name, item)
            assert SRC.count(item) == 1, ("on one page only", item)


def test_map_style_page():
    # Every look with its picture (`tools/map-style-previews.py`), and the
    # credit OpenTopoMap asks for.
    row = decl_body(SRC, "private func row(_ look: MapLook)")
    assert "ForEach(MapLook.allCases)" in page("MapStylePage")
    assert "Image(look.previewImage)" in row and "status.setMapLook(look)" in row
    app = Path(__file__).resolve().parents[3] / "TripperDashPP"
    looks = decl_body((app / "Map" / "MapStyle.swift").read_text("utf-8"), "nonisolated enum MapLook")
    names = re.findall(r"^\s+case (\w+)$", looks, re.M)
    assert len(names) == 5
    for look in names:
        assert (app / "Assets.xcassets" / f"MapStyle-{look}.imageset" / f"MapStyle-{look}.jpg").exists(), look
    credits = page("MapCredits")
    assert "openstreetmap.org/copyright" in credits and "opentopomap.org/about" in credits
    # Down: the standard map is drawn, the rider's choice is kept.
    status = strip_comments((app / "App" / "AppStatus.swift").read_text("utf-8"))
    assert "look.hasOwnServer && mapServerDown ? .standard : look" in decl_body(status, "private func applyMapStyle()")
    assert "mapStyleSettings.look = " not in decl_body(status, "private func checkMapServer(")


def test_spoken_alerts_sit_under_their_alert():
    nav = page("NavigationSettings")
    # A speak toggle only shows when there is a voice and the alert it speaks is on.
    cam = nav[:nav.index('Text("Speak speed-camera alerts")')]
    assert "voiceEnabled && status.dashNavSettings.speedCamerasEnabled" in cam[cam.rindex("if "):]
    lim = nav[:nav.index('Text("Speak speed-limit warnings")')]
    assert "voiceEnabled && status.dashNavSettings.speedLimitDisplay != .off" in lim[lim.rindex("if "):]
    # The old cross-reference to another section is gone.
    assert "Needs the Speed limit sign" not in SRC


def test_moved_controls_keep_their_side_effects():
    nav = page("NavigationSettings")
    # The voice switch also gates the synth and silences a sentence in flight.
    assert "status.voiceNavigator.enabled = $0" in nav
    assert "if !$0 { status.voiceNavigator.stop() }" in nav
    m = page("MapSettings")
    for setter in ("status.setMapStyleMode($0)", "status.setMapPerspective($0)", "status.setBottomRow($0)"):
        assert setter in m, setter


def test_allowance_runs_out_with_a_notice_and_google_comes_back():
    app = Path(__file__).resolve().parents[3] / "TripperDashPP"
    pro = strip_comments((app / "App" / "Pro.swift").read_text("utf-8"))
    charge = decl_body(pro, "func charge(")
    assert "exhaustedNotice = true" in charge[charge.index("if exhausted, !wasExhausted"):]
    picker = (app / "UI" / "MapPickerView.swift").read_text("utf-8")
    assert ".modifier(AllowanceAlert())" in picker
    assert '.alert("Google allowance used up"' in pro and "Pro.shared.resetDate" in pro
    # Running out never rewrites the rider's choice: only chooseMaps (the
    # rider) and a purchase set it, so Google returns with the new period.
    gm = strip_comments((app / "App" / "GoogleMaps.swift").read_text("utf-8"))
    assert "mapProvider == .google && Pro.shared.googleAllowed" in gm
    assert "mapProvider = .apple" not in pro + gm
