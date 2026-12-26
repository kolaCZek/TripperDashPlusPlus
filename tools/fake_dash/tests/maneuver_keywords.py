"""
Python mirror of `TripperDashPP/Navigation/Models/ManeuverKeywords.swift`.

The Swift `Keywords` enum is the TEXT half of the maneuver classifier: it
decides the maneuver FAMILY (roundabout / U-turn / merge / exit / ferry /
railroad / arrive) from localized Apple Maps instruction strings, and
provides a word-boundary textual direction fallback.

fake_dash can't run Swift, so we mirror the keyword tables + the two
matching primitives here and:
  * behaviourally table-test them against realistic multi-language Apple
    Maps strings (`tests/test_maneuver_keywords.py` layer 1), and
  * assert via a Swift-source sync test that every token list matches the
    Swift side exactly (layer 2),
so the iOS app and the tooling can't drift apart silently — the same
discipline used for the roundabout parser, maneuver geometry, and the
driving-side table.

If you change either side, mirror the change here (and vice versa).

Matching semantics — KEEP IDENTICAL to Swift:
  * Family tables use SUBSTRING match, which catches inflected and
    compound forms; short ambiguous tokens (FR "bac", NL "veer", SV "vänd",
    NO "snu") are deliberately NOT in the lists. Apple puts the street name
    in the same string, so three rules keep it from naming the maneuver:
    `BOUNDED` tokens match as words, everything after English "onto" is
    ignored (except "onto the …", "onto ferry", see `STREET_AFTER_ONTO`), and
    U-turn / ferry / railroad / arrive only count ahead of the left/right
    word once geometry knows the turn. Behind it a U-turn still counts as the
    very next word, a ferry right after an article or preposition.
  * Direction tables use WORD-BOUNDARY match (`first_index`): a road NAME
    containing "left"/"links"/… must not flip the turn.
"""

from __future__ import annotations

import re

# ----------------------------------------------------------------------
# Family keyword sets (SUBSTRING match). Mirror order is irrelevant for
# behaviour but kept identical to Swift so the sync test can diff sets.
# ----------------------------------------------------------------------

ROUNDABOUT = [
    "roundabout", "rotary", "traffic circle",
    "kruhový", "kruhovém", "kruhovým", "kruháč", "kruhák", "kruhovom",
    "rondel", "rondo", "rondzie",
    "kreisverkehr", "kreisel",
    "rotonda", "glorieta",
    "rond-point", "rond point", "giratoire",
    "rotatoria",
    "rotunda",
    "rotonde",
    "rundkjøring", "rondell", "rundkørsel", "liikenneympyrä",
]

U_TURN = [
    "u-turn", "u turn", "make a u-turn",
    "otočte se", "otočte", "otočit", "otočení",
    "wenden", "zawróć",
    "cambio de sentido", "media vuelta",
    "demi-tour", "demi tour",
    "inversione",
    "retorno", "inverta",
    "keer om", "u-bocht",
    "u-sving", "käänny ympäri",
]

MERGE = [
    "merge",
    "zařaďte se", "zařaďte", "připojte se", "připojit",
    "einfädeln", "auffahren", "włącz się",
    "incorpór",
    "insérez", "rejoignez",
    "immett", "confluis",
    "incorpore",
    "voeg in",
    "flett", "anslut",
]

EXIT_RAMP = [
    "exit", "ramp", "off-ramp", "take the ramp",
    "sjeďte", "sjezd", "sjezdem", "nájezd",
    "ausfahrt", "abfahrt",
    "zjazd", "zjazdem",
    "salida",
    "sortie",
    "uscita", "esci",
    "saída",
    "afrit", "afslag",
    "avkjørsel", "avfart", "frakørsel", "poistu",
]

FERRY = [
    "ferry", "board the ferry",
    "trajekt", "přívoz", "fähre", "prom", "przepraw",
    "transbordador", "traghetto", "balsa", "veerboot",
    "ferge", "ferje", "ferja", "färja", "færge", "lautta",
]

RAILROAD = [
    "railroad", "railway", "level crossing", "grade crossing",
    "železniční přejezd", "přejezd", "bahnübergang", "przejazd kolejowy",
    "paso a nivel", "passage à niveau", "passaggio a livello",
    "passagem de nível", "overweg", "spoorwegovergang",
    "planovergang", "järnvägskorsning", "jernbaneoverskæring",
]

ARRIVE = [
    "arrive", "arrival", "destination", "you have arrived",
    "cíl", "dorazíte", "dorazili", "u cíle",
    "ziel", "cel podróży",
    "llegado", "llegada", "destino",
    "arrivé", "arrivée",
    "arrivat", "destinazione",
    "chegou", "chegada",
    "bestemming", "gearriveerd", "aankomst",
    "framme", "ankomst", "perillä", "määränpää",
]

# Family tokens that are also part of ordinary street names: matched by this
# pattern instead of as a substring (Swift `Keywords.bounded`).
BOUNDED = {
    "rondo": r"\brondo\b",                 # Rondowa, Marechal Rondon
    "rondel": r"\brondel(?:u|em)?\b",      # Rondelowa
    "wenden": r"\bwenden\b",               # Wendenstraße
    "merge": r"\bmerge\b",                 # Mergentheimer Straße
    "flett": r"\bflette?\b",               # Flettnerstraße
    # Rampart Street, Grampian Way, Brampton Road, Via Ramponi, Rampur, …
    "ramp": r"(?<![bcfg])ramp(?!art|al|az|on|ol|r|t|ur)",
    "esci": r"\besci\b",                   # Via Brescia
    "zjazd": r"\bzjazd(?:em|om|u|y|e|ów|owi|ami|ach)?\b",   # Zjazdowa
    "ferry": r"ferry(?! (?:road|street|lane)\b)",           # the Ferry Road
    "prom": r"\bprom(?:em|om|u|ie|y|ów|owi|ami|ach)?\b",    # Promenadeplatz
    "przepraw": r"\bprzepraw(?:a|ą|ę|y|ie)?\b",             # Przeprawowa
    "balsa": r"\bbalsas?\b",               # Via Balsamo
    "přívoz": r"\bpřívoz(?:u|em)?\b",      # Přívozní
    "ferge": r"ferge(?!ve[ig]|gat)",       # Fergeveien
    "ferje": r"ferje(?!ve[ig]|gat)",       # Ferjeveien
    "færge": r"færge(?!vej|gade)",         # Færgevej
    "lautta": r"lautta(?!saar)",           # Lauttasaarentie
    "cíl": r"\bcíl(?:e|i|em|ov\w*)?\b",    # Cílkova
    "ziel": r"ziel(?:e|en|s|ort\w*)?\b",   # Zielona
}

# ----------------------------------------------------------------------
# Direction tokens (WORD-BOUNDARY match).
# ----------------------------------------------------------------------

LEFT_TOKENS = [
    "left",
    "vlevo", "doleva",
    "vľavo", "doľava",
    "links", "linksaf",
    "lewo",
    "izquierda",
    "gauche",
    "sinistra",
    "esquerda",
    "venstre",
    "vänster",
    "vasemmalle", "vasen",
]
RIGHT_TOKENS = [
    "right",
    "vpravo", "doprava",
    "rechts", "rechtsaf",
    "prawo",
    "derecha",
    "droite",
    "destra",
    "direita",
    "høyre", "højre",
    "höger",
    "oikealle", "oikea",
]
SHARP_TOKENS = [
    "sharp",
    "ostře", "ostro",
    "scharf",
    "cerrada",
    "serré",
    "secca",
    "acentuada",
    "scherp",
    "skarp",
]
SLIGHT_TOKENS = [
    "slight",
    "mírně", "mierne",
    "leicht",
    "lekko",
    "ligera",
    "légère", "légèrement",
    "leggera",
    "ligeira",
    "licht", "flauw",
    "svak", "svag",
]


# ----------------------------------------------------------------------
# Matching primitives — KEEP IDENTICAL semantics to Swift.
# ----------------------------------------------------------------------

def _contains_any(s: str, needles: list[str]) -> bool:
    """Substring match (mirrors Swift `containsAny`)."""
    return any(n in s for n in needles)


def _contains_token(s: str, tokens: list[str]) -> bool:
    """Mirrors Swift `containsToken`: `BOUNDED` pattern, else substring."""
    return any(re.search(BOUNDED[t], s) if t in BOUNDED else t in s for t in tokens)


# Swift `Keywords.uTurnLead` / `ferryLead` / `streetAfterOnto`.
U_TURN_LEAD = r"^\w+\W+"
FERRY_LEAD = r"\b(?:the|die|le|el|il|de|het|den|det|na(?! \w+u\b)|a|till|til|onto) "
STREET_AFTER_ONTO = (
    r"\bonto\b(?! (?:the|an?)\b"
    r"| (?:ferry|ramp|exit)(?:$|[,.;]| \d| (?:ramp|to|towards?|for|and|then)\b))")


def _matches(s: str, tokens: list[str], before_direction: bool = False, behind: str | None = None) -> bool:
    """Does the instruction, minus its street name, name this family?
    Mirrors Swift `Keywords.matches`."""
    onto = re.search(STREET_AFTER_ONTO, s)
    text = s[:onto.start()] if onto else s
    if not _contains_token(text, tokens):
        return False
    cut = first_index(text, LEFT_TOKENS + RIGHT_TOKENS) if before_direction else None
    if cut is None or _contains_token(text[:cut], tokens):
        return True
    return behind is not None and any(
        re.search(f"{behind}(?:{BOUNDED.get(t) or re.escape(t)})", text[cut:]) for t in tokens)


def first_index(s: str, tokens: list[str]) -> int | None:
    """Offset of the earliest WORD-BOUNDARY match of any token, or None.
    Mirrors Swift `firstIndex` (`\\btoken\\b`, case-insensitive)."""
    best: int | None = None
    for tok in tokens:
        pattern = r"\b" + re.escape(tok) + r"\b"
        m = re.search(pattern, s, flags=re.IGNORECASE | re.UNICODE)
        if m and (best is None or m.start() < best):
            best = m.start()
    return best


# Family predicates (input expected lowercased by caller, as in Swift).
def is_roundabout(s: str) -> bool: return _matches(s, ROUNDABOUT)
def is_merge(s: str) -> bool:      return _matches(s, MERGE)
def is_exit_ramp(s: str) -> bool:  return _matches(s, EXIT_RAMP)


def is_u_turn(s: str, before_direction: bool = False) -> bool:
    return _matches(s, U_TURN, before_direction, U_TURN_LEAD)


def is_ferry(s: str, before_direction: bool = False) -> bool:
    return _matches(s, FERRY, before_direction, FERRY_LEAD)


def is_railroad(s: str, before_direction: bool = False) -> bool:
    return _matches(s, RAILROAD, before_direction)


def is_arrive(s: str, before_direction: bool = False) -> bool:
    return _matches(s, ARRIVE, before_direction)


def classify(instruction: str, geo_turn: str | None) -> str:
    """Mirror of the branch order in Swift `ManeuverKind.classify` (without
    the side of the handed glyphs and the roundabout exit). `geo_turn` is the
    turn the geometry reads at the node; None when it can't (an arrival)."""
    s = instruction.lower()
    known = geo_turn is not None
    turns_back = geo_turn in ("sharpLeft", "sharpRight", "uTurnLeft", "uTurnRight")
    if is_roundabout(s):
        return "roundabout"
    if is_u_turn(s, known and not turns_back):
        return "uTurn"
    if is_merge(s):
        return "merge"
    if is_exit_ramp(s):
        return "exit"
    if is_ferry(s, known):
        return "ferry"
    if is_railroad(s, known):
        return "railroad"
    if is_arrive(s, known):
        return "arrive"
    return geo_turn or textual_turn(s)


def textual_turn(s: str) -> str:
    """Direction from text alone — mirrors Swift `textualTurn`. Returns a
    ManeuverKind-style string: straight / {slight,,sharp}{Left,Right}."""
    li = first_index(s, LEFT_TOKENS)
    ri = first_index(s, RIGHT_TOKENS)
    if li is not None and ri is not None:
        side = "left" if li <= ri else "right"
    elif li is not None:
        side = "left"
    elif ri is not None:
        side = "right"
    else:
        return "straight"

    sharp = _contains_any(s, SHARP_TOKENS)
    slight = _contains_any(s, SLIGHT_TOKENS)
    if side == "left":
        if sharp:
            return "sharpLeft"
        return "slightLeft" if slight else "left"
    if sharp:
        return "sharpRight"
    return "slightRight" if slight else "right"
