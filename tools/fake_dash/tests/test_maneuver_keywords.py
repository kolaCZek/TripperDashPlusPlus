"""
Maneuver-keyword classifier tests (multi-language).

Layer 1 — behavioural: realistic Apple Maps instruction strings in many
locales are run through the Python mirror's family predicates + textual
turn fallback. This is the layer that proves the app actually recognises
a Spanish "rotonda" or a French "demi-tour" as the right family — the gap
this whole change set closes for a worldwide release.

Layer 2 — Swift ↔ Python sync: parse every token array out of
`ManeuverKeywords.swift` and assert it matches the Python table exactly,
so the two can't drift.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from tests.maneuver_keywords import (
    ARRIVE, BOUNDED, EXIT_RAMP, FERRY, FERRY_LEAD, LEFT_TOKENS, MERGE, RAILROAD, RIGHT_TOKENS,
    ROUNDABOUT, SHARP_TOKENS, SLIGHT_TOKENS, STREET_AFTER_ONTO, U_TURN, U_TURN_LEAD,
    classify, first_index, is_arrive, is_exit_ramp, is_ferry, is_merge, is_railroad,
    is_roundabout, is_u_turn, textual_turn,
)
from tests.swift_source import decl_body, strip_comments


# ----------------------------------------------------------------------
# Layer 1a — family detection across locales.
# Each case: (instruction, predicate, expected_bool).
# ----------------------------------------------------------------------

# Roundabout in many languages (the #2 bug: only CZ/EN/SK/DE/PL before).
ROUNDABOUT_STRINGS = [
    "At the roundabout, take the 2nd exit",            # EN
    "Na kruhovém objezdu vyjeďte 2. výjezdem",         # CZ
    "Im Kreisverkehr nehmen Sie die 2. Ausfahrt",      # DE
    "Na rondzie wybierz 2. zjazd",                     # PL
    "En la rotonda, toma la 2ª salida",                # ES
    "Au rond-point, prenez la 2e sortie",              # FR
    "Alla rotatoria, prendi la 2ª uscita",             # IT
    "Na rotunda, saia na 2ª saída",                    # PT
    "Neem op de rotonde de 2e afslag",                 # NL
    "I rundkjøringen, ta den 2. avkjørselen",          # NO
    "Ta den andra avfarten i rondellen",               # SV
]

U_TURN_STRINGS = [
    "Make a U-turn",                                   # EN
    "Otočte se",                                       # CZ
    "Bitte wenden",                                    # DE
    "Haz un cambio de sentido",                        # ES
    "Faites demi-tour",                                # FR
    "Fai inversione a U",                              # IT
]

FERRY_STRINGS = [
    "Board the ferry",                                 # EN
    "Najeďte na trajekt",                              # CZ
    "Nehmen Sie die Fähre",                            # DE
    "Tome el transbordador",                           # ES
    "Prendi il traghetto",                             # IT
    "Ta ferja",                                        # NO
]

EXIT_STRINGS = [
    "Take exit 12",                                    # EN
    "Sjeďte na sjezdu 12",                             # CZ
    "Nehmen Sie die Ausfahrt 12",                      # DE
    "Toma la salida 12",                               # ES
    "Prenez la sortie 12",                             # FR
    "Prendi l'uscita 12",                              # IT
]

ARRIVE_STRINGS = [
    "You have arrived at your destination",            # EN
    "Dorazili jste do cíle",                           # CZ
    "Sie haben Ihr Ziel erreicht",                     # DE
    "Has llegado a tu destino",                        # ES
    "Vous êtes arrivé",                                # FR
    "Sei arrivato a destinazione",                     # IT
]


@pytest.mark.parametrize("s", ROUNDABOUT_STRINGS)
def test_roundabout_detected_in_locale(s):
    assert is_roundabout(s.lower()), f"roundabout not detected: {s!r}"


@pytest.mark.parametrize("s", U_TURN_STRINGS)
def test_uturn_detected_in_locale(s):
    assert is_u_turn(s.lower()), f"U-turn not detected: {s!r}"


@pytest.mark.parametrize("s", FERRY_STRINGS)
def test_ferry_detected_in_locale(s):
    assert is_ferry(s.lower()), f"ferry not detected: {s!r}"


@pytest.mark.parametrize("s", EXIT_STRINGS)
def test_exit_detected_in_locale(s):
    assert is_exit_ramp(s.lower()), f"exit not detected: {s!r}"


@pytest.mark.parametrize("s", ARRIVE_STRINGS)
def test_arrive_detected_in_locale(s):
    assert is_arrive(s.lower()), f"arrival not detected: {s!r}"


# ----------------------------------------------------------------------
# Layer 1b — direction fallback across locales (geometry-unavailable path).
# (instruction, expected_turn_string)
# ----------------------------------------------------------------------

DIRECTION_FIXTURES = [
    ("Turn left onto Main St", "left"),                # EN
    ("Turn right onto Main St", "right"),              # EN
    ("Gire a la izquierda", "left"),                   # ES
    ("Gire a la derecha", "right"),                    # ES
    ("Tournez à gauche", "left"),                      # FR
    ("Tournez à droite", "right"),                     # FR
    ("Svolta a sinistra", "left"),                     # IT
    ("Svolta a destra", "right"),                      # IT
    ("Vire à esquerda", "left"),                       # PT
    ("Vire à direita", "right"),                       # PT
    ("Sla linksaf", "left"),                           # NL (fused)
    ("Sla rechtsaf", "right"),                         # NL (fused)
    ("Ta til venstre", "left"),                        # NO
    ("Sväng höger", "right"),                          # SV
    ("Käänny vasemmalle", "left"),                     # FI
    ("Käänny oikealle", "right"),                      # FI
    # Sharpness
    ("Turn sharp left", "sharpLeft"),                  # EN
    ("Gire ligeramente a la derecha", "slightRight"),  # ES
    # No direction word at all → straight.
    ("Continue onto Main St", "straight"),
]


@pytest.mark.parametrize("s,expected", DIRECTION_FIXTURES)
def test_textual_turn(s, expected):
    got = textual_turn(s.lower())
    assert got == expected, f"{s!r}: expected {expected}, got {got}"


# ----------------------------------------------------------------------
# Layer 1c — road-name false-positive guard (word boundary).
# A road NAME that contains a direction substring must NOT flip the turn.
# ----------------------------------------------------------------------

def test_road_name_does_not_flip_direction():
    # "Leftbank Road" contains "left" but the verb is RIGHT.
    assert textual_turn("turn right onto leftbank road") == "right"
    # "Linksstrasse" contains "links" but the verb is RIGHT (rechts).
    assert textual_turn("rechts auf linksstrasse") == "right"


# ----------------------------------------------------------------------
# Layer 1d — a street NAME must not change the maneuver family.
# Each case: (instruction, turn read from the geometry); the result must be
# that turn. Every one of these was another family with the substring match.
# ----------------------------------------------------------------------

STREET_NAME_STRINGS = [
    # arrive
    ("Skręć w lewo w Zielona", "left"),
    ("Skręć w prawo w ul. Zielna", "right"),
    ("Kontynuuj na Zielonogórska", "straight"),
    ("Odbočte vpravo na Cílkova", "right"),
    ("Pokračujte na Cílkova", "straight"),
    ("Gire a la derecha en Calle Destino", "right"),
    ("Turn left onto Destination Drive", "left"),
    # ferry
    ("Turn right onto Ferry Road", "right"),
    ("Turn right on Ferry Road", "right"),
    ("Continue onto Ferry Road", "straight"),
    ("Biegen Sie links ab auf Promenadeplatz", "left"),
    ("Weiter auf Promenadenstraße", "straight"),
    ("Svolta a sinistra in Via Balsamo", "left"),
    ("Continua su Viale Balsamo Crivelli", "straight"),
    ("Odbočte vlevo na Přívozní", "left"),
    ("Ta til høyre inn på Ferjeveien", "right"),
    ("Fortsett på Fergeveien", "straight"),
    ("Drej til højre ad Færgevej", "right"),
    ("Käänny oikealle Lauttasaarentielle", "right"),
    ("Jatka tietä Lauttasaarentie", "straight"),
    # railroad
    ("Turn left onto Railway Street", "left"),
    ("Continue onto Railway Street", "straight"),
    ("Turn left on Old Railroad Avenue", "left"),
    # U-turn
    ("Biegen Sie links ab auf Wendenstraße", "left"),
    ("Weiter auf Wendenstraße", "straight"),
    ("Gira a la derecha en Retorno 5", "right"),
    # roundabout
    ("Skręć w prawo w Rondowa", "right"),
    ("Skręć w lewo w Rondelowa", "left"),
    ("Vire à direita na Avenida Marechal Rondon", "right"),
    ("Turn right onto Rotary Drive", "right"),
    # merge
    ("Rechts abbiegen auf Mergentheimer Straße", "right"),
    ("Weiter auf Mergentheimer Straße", "straight"),
    # exit / ramp
    ("Turn left onto Rampart Street", "left"),
    ("Turn left on Rampart Street", "left"),
    ("Continue on Grampian Way", "straight"),
    ("Svolta a destra in Via Brescia", "right"),
    ("Continua su Via Brescia", "straight"),
    ("Skręć w lewo w Zjazdowa", "left"),
    # What the wider ferry / ramp / "onto" rules must not bring back.
    ("Turn right onto the Ferry Road", "right"),
    ("Turn right on the Ferry Lane", "right"),
    ("Continue on Ferry Street", "straight"),
    ("Odbočte vlevo na Na Přívozu", "left"),
    ("Odbočte vpravo na Přívozní", "right"),
    ("Biegen Sie rechts ab auf die Promenade", "right"),
    ("Skręć w prawo na Promenadę", "right"),
    ("Skręć w lewo na Przeprawowa", "left"),
    ("Turn left onto Exit Street", "left"),
    ("Turn right onto A Street", "right"),
    ("Continue on Brampton Road", "straight"),
    ("Turn left on Crampton Street", "left"),
    ("Turn right on Frampton Road", "right"),
    ("Svolta a destra in Via Ramponi", "right"),
    ("Turn left on Rampur Road", "left"),
    ("Weiter auf Trampolinweg", "straight"),
    ("Turn right on U Turn Lane", "right"),
]


@pytest.mark.parametrize("s,turn", STREET_NAME_STRINGS)
def test_street_name_does_not_change_the_family(s, turn):
    assert classify(s, turn) == turn


# Genuine maneuvers keep their family, direction words and names included.
GENUINE_STRINGS = [
    ("Board the ferry", "straight", "ferry"),
    ("Take the ferry to Calais", "right", "ferry"),
    ("Continue onto the ferry", "straight", "ferry"),
    ("Nehmen Sie die Fähre", "straight", "ferry"),
    ("Wjedź na prom", "straight", "ferry"),
    ("Płyń promem do Świnoujścia", "straight", "ferry"),
    ("Najeďte na trajekt", "left", "ferry"),
    ("Použijte přívoz", "straight", "ferry"),
    ("Kjør om bord på fergen", "straight", "ferry"),
    ("Ta bilfergen til Horten", "straight", "ferry"),
    ("Kjør til ferjekaien", "straight", "ferry"),
    ("Tag færgen", "straight", "ferry"),
    ("Aja lauttaan", "straight", "ferry"),
    ("Embarque na balsa", "straight", "ferry"),
    ("Cross the level crossing, then turn left", "left", "railroad"),
    ("At the roundabout, take the 2nd exit onto Ferry Road", "right", "roundabout"),
    ("Turn right at the roundabout", "right", "roundabout"),
    ("Exit the roundabout onto Rampart Street", "right", "roundabout"),
    ("Na rondzie skręć w prawo", "right", "roundabout"),
    ("Wjedź na rondo", "slightRight", "roundabout"),
    ("Ta den andra avfarten i rondellen", "right", "roundabout"),
    ("Tournez à gauche au rond-point", "left", "roundabout"),
    ("Merge onto I-280 South", "slightLeft", "merge"),
    ("Keep left to merge onto A4", "slightLeft", "merge"),
    ("Flett inn på E6", "slightLeft", "merge"),
    ("Take the ramp onto I-280", "slightRight", "exit"),
    ("Turn right onto the ramp", "right", "exit"),
    ("Keep right to take exit 12", "slightRight", "exit"),
    ("Nehmen Sie die Autobahnrampe", "slightRight", "exit"),
    ("Prendi la rampa", "slightRight", "exit"),
    ("Kjør på rampen", "slightRight", "exit"),
    ("Mantieni la destra ed esci", "slightRight", "exit"),
    ("Zjedź zjazdem 12", "slightRight", "exit"),
    ("Bitte wenden", "uTurnLeft", "uTurn"),
    ("Make a left U-turn", "uTurnLeft", "uTurn"),
    ("Vire à esquerda no retorno", "sharpLeft", "uTurn"),
    # The keyword behind the left/right word.
    ("Turn right to board the ferry", "right", "ferry"),
    ("Turn right onto the ferry", "right", "ferry"),
    ("Turn left onto ferry", "left", "ferry"),
    ("Continue onto ferry", "straight", "ferry"),
    ("Biegen Sie rechts ab auf die Fähre", "right", "ferry"),
    ("Tournez à droite et prenez le ferry", "right", "ferry"),
    ("Gire a la derecha y tome el transbordador", "right", "ferry"),
    ("Svolta a destra e prendi il traghetto", "right", "ferry"),
    ("Sla rechtsaf naar de veerboot", "right", "ferry"),
    ("Skręć w prawo na prom", "right", "ferry"),
    ("Odbočte vpravo na trajekt", "right", "ferry"),
    ("Ta til høyre til ferjekaien", "right", "ferry"),
    ("Sväng höger till färjan", "right", "ferry"),
    ("Make a left U-turn", "left", "uTurn"),
    ("Make a right U-turn", "right", "uTurn"),
    # Inflections.
    ("Przeprawa promowa do Świnoujścia", "straight", "ferry"),
    ("Płyń promami", "straight", "ferry"),
    ("Wjedź na rampę", "slightRight", "exit"),
    ("Najeďte na rampu", "slightRight", "exit"),
    ("Aja rampille", "slightRight", "exit"),
    ("Ota ramppi", "slightRight", "exit"),
    ("Take the ramps on the right", "slightRight", "exit"),
    ("Zíďte zjazdom 12", "slightRight", "exit"),
    ("Turn right onto ramp", "right", "exit"),
    ("Turn right onto exit 12", "right", "exit"),
    ("Turn right onto an exit ramp", "right", "exit"),
    ("Flette inn på E6", "slightLeft", "merge"),
    # Arrivals: the last step has no outgoing leg, so no angle.
    ("Arrive at your destination on the left", None, "arrive"),
    ("On the right, your destination", None, "arrive"),
    ("Ihr Ziel liegt rechts", None, "arrive"),
    ("Rechts liegt Ihr Ziel", None, "arrive"),
    ("Sie haben Ihr Reiseziel erreicht", None, "arrive"),
    ("Vlevo je cíl vaší cesty", None, "arrive"),
    ("Dorazili jste do cíle", None, "arrive"),
    ("À droite se trouve votre destination", None, "arrive"),
]


@pytest.mark.parametrize("s,turn,family", GENUINE_STRINGS)
def test_genuine_maneuver_keeps_its_family(s, turn, family):
    assert classify(s, turn) == family


def test_swift_classify_has_the_mirrored_order_and_arguments():
    src = (_models_dir() / "ManeuverIcon.swift").read_text(encoding="utf-8")
    body = strip_comments(decl_body(src, "static func classify(arrivingStep:"))
    steps = [
        "if Keywords.isRoundabout(s) {",
        "let turnKnown = geoTurn != nil",
        "case .sharpLeft, .sharpRight, .uTurnLeft, .uTurnRight: turnsBack = true",
        "if Keywords.isUTurn(s, beforeDirection: turnKnown && !turnsBack) {",
        "if Keywords.isMerge(s) {",
        "if Keywords.isExitRamp(s) {",
        "if Keywords.isFerry(s, beforeDirection: turnKnown)",
        "if Keywords.isRailroad(s, beforeDirection: turnKnown)",
        "if Keywords.isArrive(s, beforeDirection: turnKnown)",
        "return Keywords.textualTurn(s)",
    ]
    positions = [body.index(c) for c in steps]
    assert positions == sorted(positions)


# ----------------------------------------------------------------------
# Layer 2 — Swift ↔ Python sync.
# ----------------------------------------------------------------------

_TABLES = {
    "roundabout": ROUNDABOUT,
    "uTurn": U_TURN,
    "merge": MERGE,
    "exitRamp": EXIT_RAMP,
    "ferry": FERRY,
    "railroad": RAILROAD,
    "arrive": ARRIVE,
    "leftTokens": LEFT_TOKENS,
    "rightTokens": RIGHT_TOKENS,
    "sharpTokens": SHARP_TOKENS,
    "slightTokens": SLIGHT_TOKENS,
}

_STRING_RE = re.compile(r'"([^"]+)"')


def _models_dir() -> Path:
    return Path(__file__).resolve().parents[3] / "TripperDashPP" / "Navigation" / "Models"


def _swift_source() -> str:
    return (_models_dir() / "ManeuverKeywords.swift").read_text(encoding="utf-8")


def test_swift_bounded_patterns_match_python():
    src = _swift_source()
    m = re.search(r"static let bounded: \[String: String\] = \[\n(.*?)\n    \]",
                  src, flags=re.DOTALL)
    assert m, "Could not find `Keywords.bounded`"
    assert dict(re.findall(r'"(\w+)": #"(.*?)"#,', m.group(1))) == BOUNDED
    # A key that is in no table would never be looked up.
    families = ROUNDABOUT + U_TURN + MERGE + EXIT_RAMP + FERRY + RAILROAD + ARRIVE
    assert set(BOUNDED) <= set(families)
    for name, pattern in (("uTurnLead", U_TURN_LEAD), ("ferryLead", FERRY_LEAD),
                          ("streetAfterOnto", STREET_AFTER_ONTO)):
        assert f'static let {name} = #"{pattern}"#' in src, name
    matcher = decl_body(src, "private static func matches(")
    assert "s.range(of: streetAfterOnto, options: .regularExpression)" in matcher
    assert "bounded[token] ?? NSRegularExpression.escapedPattern(for: token)" in matcher
    assert 'tail.range(of: behind + "(?:" + word + ")", options: .regularExpression)' in matcher
    assert "behind: uTurnLead)" in decl_body(src, "static func isUTurn(")
    assert "behind: ferryLead)" in decl_body(src, "static func isFerry(")


def _swift_array(name: str, src: str) -> set[str]:
    """Extract the string literals from `static let <name> = [ ... ]`.

    The array terminator is matched as a `]` sitting alone on its own
    (indented) line — Swift formats every one of these tables that way —
    so a stray `]` inside an inline `// comment` can't truncate the slice.
    Comment text is then stripped before pulling quoted tokens out.
    """
    m = re.search(rf"static let {name}\s*=\s*\[(.*?)\n\s*\]",
                  src, flags=re.DOTALL)
    assert m, f"Could not find Swift array `{name}`"
    body = m.group(1)
    # Drop // line comments so a quoted word inside a comment can't leak in
    # (our comments don't contain quoted tokens, but be defensive).
    body = re.sub(r"//[^\n]*", "", body)
    return set(_STRING_RE.findall(body))


@pytest.mark.parametrize("name", sorted(_TABLES.keys()))
def test_swift_keyword_table_matches_python(name):
    src = _swift_source()
    swift = _swift_array(name, src)
    python = set(_TABLES[name])
    only_swift = swift - python
    only_python = python - swift
    assert not only_swift and not only_python, (
        f"Keyword table `{name}` out of sync:\n"
        f"  only in Swift:  {sorted(only_swift)}\n"
        f"  only in Python: {sorted(only_python)}"
    )
