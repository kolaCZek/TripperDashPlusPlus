//
//  ManeuverKeywords.swift
//  TripperDashPP
//
//  Locale keyword tables + the TEXT half of the hybrid maneuver
//  classifier (see `ManeuverKind.classify`). Geometry decides the
//  direction of a plain turn; this file decides the maneuver FAMILY
//  (roundabout / U-turn / merge / exit / ferry / railroad / arrive) and
//  provides a word-boundary textual direction fallback for the rare case
//  where geometry is unavailable (very first step, or a degenerate
//  zero-length polyline).
//
//  Why a dedicated type:
//  - Keeps the keyword lists in ONE place, mirrored 1:1 by the Python
//    `maneuver_keywords.py` so the fake_dash sync test can diff them.
//  - The old inline `s.contains("left")` checks matched ANY substring
//    anywhere in the clause (so "…onto Leftbank Road" tripped the left
//    branch) and checked left before right unconditionally. Both are
//    fixed here: direction tokens are matched on WORD BOUNDARIES and the
//    EARLIEST token in the string wins.
//

import Foundation

enum Keywords {

    // MARK: - Family keyword sets. Substring match, so inflected and compound
    // forms count. Apple puts the street name in the same string, though;
    // `bounded` and `matches` are what keep "Zielona" from arriving.

    static let roundabout = [
        // EN
        "roundabout", "rotary", "traffic circle",
        // CZ / SK
        "kruhový", "kruhovém", "kruhovým", "kruháč", "kruhák", "kruhovom",
        // PL
        "rondel", "rondo", "rondzie",
        // DE
        "kreisverkehr", "kreisel",
        // ES (rotonda / glorieta)
        "rotonda", "glorieta",
        // FR (rond-point / giratoire)
        "rond-point", "rond point", "giratoire",
        // IT (rotatoria / rotonda — shares "rotonda" with ES)
        "rotatoria",
        // PT (rotunda)
        "rotunda",
        // NL (rotonde)
        "rotonde",
        // Nordics: NO rundkjøring, SV rondell, DA rundkørsel, FI liikenneympyrä
        "rundkjøring", "rondell", "rundkørsel", "liikenneympyrä",
    ]

    static let uTurn = [
        // EN
        "u-turn", "u turn", "make a u-turn",
        // CZ
        "otočte se", "otočte", "otočit", "otočení",
        // DE / PL
        "wenden", "zawróć",
        // ES (cambio de sentido / media vuelta)
        "cambio de sentido", "media vuelta",
        // FR (demi-tour)
        "demi-tour", "demi tour",
        // IT (inversione a U)
        "inversione",
        // PT (retorno / inverta o sentido)
        "retorno", "inverta",
        // NL (keer om / U-bocht)
        "keer om", "u-bocht",
        // Nordics: NO u-sving, FI käänny ympäri. (Short SV "vänd" / NO
        // "snu" omitted — they collide as substrings inside common words
        // e.g. SV "användning", so they'd cause false U-turn matches.)
        "u-sving", "käänny ympäri",
    ]

    static let merge = [
        // EN
        "merge",
        // CZ
        "zařaďte se", "zařaďte", "připojte se", "připojit",
        // DE / PL
        "einfädeln", "auffahren", "włącz się",
        // ES (incorpórese)
        "incorpór",
        // FR (insérez-vous / rejoignez)
        "insérez", "rejoignez",
        // IT (immettiti / confluisci)
        "immett", "confluis",
        // PT (incorpore-se)
        "incorpore",
        // NL (voeg in)
        "voeg in",
        // Nordics: NO flett, SV anslut
        "flett", "anslut",
    ]

    static let exitRamp = [
        // EN
        "exit", "ramp", "off-ramp", "take the ramp",
        // CZ
        "sjeďte", "sjezd", "sjezdem", "nájezd",
        // DE
        "ausfahrt", "abfahrt",
        // SK / PL
        "zjazd", "zjazdem",
        // ES (salida)
        "salida",
        // FR (sortie)
        "sortie",
        // IT (uscita / esci)
        "uscita", "esci",
        // PT (saída)
        "saída",
        // NL (afrit / afslag)
        "afrit", "afslag",
        // Nordics: NO avkjørsel, SV avfart, DA frakørsel, FI poistu
        "avkjørsel", "avfart", "frakørsel", "poistu",
    ]

    static let ferry = [
        // EN
        "ferry", "board the ferry",
        // CZ / DE / PL
        "trajekt", "přívoz", "fähre", "prom", "przepraw",
        // ES transbordador, IT traghetto, PT balsa, NL veerboot
        // (short FR "bac" / NL "veer" omitted — they collide as substrings
        // inside ordinary words, so they'd cause false ferry matches).
        "transbordador", "traghetto", "balsa", "veerboot",
        // Nordics: NO ferge/ferje/ferja, SV färja, DA færge, FI lautta
        "ferge", "ferje", "ferja", "färja", "færge", "lautta",
    ]

    static let railroad = [
        // EN
        "railroad", "railway", "level crossing", "grade crossing",
        // CZ / DE / PL
        "železniční přejezd", "přejezd", "bahnübergang", "przejazd kolejowy",
        // ES paso a nivel, FR passage à niveau, IT passaggio a livello,
        // PT passagem de nível, NL overweg/spoorwegovergang
        "paso a nivel", "passage à niveau", "passaggio a livello",
        "passagem de nível", "overweg", "spoorwegovergang",
        // Nordics: NO planovergang, SV järnvägskorsning, DA jernbaneoverskæring
        "planovergang", "järnvägskorsning", "jernbaneoverskæring",
    ]

    static let arrive = [
        // EN
        "arrive", "arrival", "destination", "you have arrived",
        // CZ
        "cíl", "dorazíte", "dorazili", "u cíle",
        // DE / PL
        "ziel", "cel podróży",
        // ES (ha llegado / destino)
        "llegado", "llegada", "destino",
        // FR (arrivé / destination — shares "destination" with EN)
        "arrivé", "arrivée",
        // IT (arrivat / destinazione)
        "arrivat", "destinazione",
        // PT (chegou / chegada / destino — shares "destino" with ES)
        "chegou", "chegada",
        // NL (bestemming / gearriveerd / aankomst)
        "bestemming", "gearriveerd", "aankomst",
        // Nordics: NO framme/ankomst, SV framme, FI perillä/määränpää
        "framme", "ankomst", "perillä", "määränpää",
    ]

    /// Family tokens that are also part of ordinary street names. They match
    /// by this pattern (the word and its inflections) instead of as a
    /// substring; compounds of the real thing ("Autobahnrampe", "Reiseziel",
    /// "bilferge") still count. Mirrored by `BOUNDED` in Python.
    static let bounded: [String: String] = [
        "rondo": #"\brondo\b"#,                    // Rondowa, Marechal Rondon
        "rondel": #"\brondel(?:u|em)?\b"#,         // Rondelowa
        "wenden": #"\bwenden\b"#,                  // Wendenstraße
        "merge": #"\bmerge\b"#,                    // Mergentheimer Straße
        "flett": #"\bflette?\b"#,                  // Flettnerstraße
        // Rampart Street, Grampian Way, Brampton / Crampton / Frampton Road,
        // Via Ramponi, Rampazzo, Rampur, Rampally, Ramprastha, Trampolinweg
        "ramp": #"(?<![bcfg])ramp(?!art|al|az|on|ol|r|t|ur)"#,
        "esci": #"\besci\b"#,                      // Via Brescia
        "zjazd": #"\bzjazd(?:em|om|u|y|e|ów|owi|ami|ach)?\b"#,   // Zjazdowa
        "ferry": #"ferry(?! (?:road|street|lane)\b)"#,           // the Ferry Road
        "prom": #"\bprom(?:em|om|u|ie|y|ów|owi|ami|ach)?\b"#,    // Promenadeplatz
        "przepraw": #"\bprzepraw(?:a|ą|ę|y|ie)?\b"#,             // Przeprawowa
        "balsa": #"\bbalsas?\b"#,                  // Via Balsamo
        "přívoz": #"\bpřívoz(?:u|em)?\b"#,         // Přívozní
        "ferge": #"ferge(?!ve[ig]|gat)"#,          // Fergeveien
        "ferje": #"ferje(?!ve[ig]|gat)"#,          // Ferjeveien
        "færge": #"færge(?!vej|gade)"#,            // Færgevej
        "lautta": #"lautta(?!saar)"#,              // Lauttasaarentie
        "cíl": #"\bcíl(?:e|i|em|ov\w*)?\b"#,       // Cílkova
        "ziel": #"ziel(?:e|en|s|ort\w*)?\b"#,      // Zielona
    ]

    // MARK: - Direction tokens. Matched on WORD BOUNDARIES (see
    // `firstIndex`) so a road NAME containing one of these can't flip the
    // turn. Order within each list does not matter — we use the earliest
    // MATCH POSITION in the instruction, not list order.
    //
    // Multi-language note: tokens are whole words Apple Maps emits as the
    // turn verb in each locale. Where a language fuses the direction into
    // a single word (NL "linksaf"/"rechtsaf", FI "vasemmalle"/"oikealle"),
    // the fused form is listed explicitly because the `\b...\b` matcher
    // won't find "links" inside "linksaf".

    static let leftTokens = [
        "left",                       // EN
        "vlevo", "doleva",            // CZ
        "vľavo", "doľava",            // SK
        "links", "linksaf",           // DE / NL
        "lewo",                       // PL
        "izquierda",                  // ES
        "gauche",                     // FR
        "sinistra",                   // IT
        "esquerda",                   // PT
        "venstre",                    // NO / DA
        "vänster",                    // SV
        "vasemmalle", "vasen",        // FI
    ]
    static let rightTokens = [
        "right",                      // EN
        "vpravo", "doprava",          // CZ / SK
        "rechts", "rechtsaf",         // DE / NL
        "prawo",                      // PL
        "derecha",                    // ES
        "droite",                     // FR
        "destra",                     // IT
        "direita",                    // PT
        "høyre", "højre",             // NO / DA
        "höger",                      // SV
        "oikealle", "oikea",          // FI
    ]
    static let sharpTokens  = [
        "sharp",                      // EN
        "ostře", "ostro",             // CZ / SK
        "scharf",                     // DE
        "cerrada",                    // ES
        "serré",                      // FR
        "secca",                      // IT
        "acentuada",                  // PT
        "scherp",                     // NL
        "skarp",                      // NO / SV
    ]
    static let slightTokens = [
        "slight",                     // EN
        "mírně", "mierne",            // CZ / SK
        "leicht",                     // DE
        "lekko",                      // PL
        "ligera",                     // ES
        "légère", "légèrement",       // FR
        "leggera",                    // IT
        "ligeira",                    // PT
        "licht", "flauw",             // NL
        "svak", "svag",               // NO / SV
    ]

    // MARK: - Family predicates

    static func isRoundabout(_ s: String) -> Bool { matches(s, roundabout) }
    static func isMerge(_ s: String)      -> Bool { matches(s, merge) }
    static func isExitRamp(_ s: String)   -> Bool { matches(s, exitRamp) }

    // `beforeDirection`: only a keyword ahead of the left/right word counts,
    // because what follows it is the street ("Skręć w lewo w Zielna",
    // "Turn right on Ferry Road"). Pass true only when the geometry supplies
    // the turn instead. Not offered for the three families above: "turn right
    // at the roundabout", "keep left to merge", "keep right for the exit".
    // Behind the left/right word a U-turn still counts as the very next word
    // ("Make a left U-turn"), a ferry right after an article or preposition.
    static func isUTurn(_ s: String, beforeDirection: Bool = false) -> Bool {
        matches(s, uTurn, beforeDirection: beforeDirection, behind: uTurnLead)
    }
    static func isFerry(_ s: String, beforeDirection: Bool = false) -> Bool {
        matches(s, ferry, beforeDirection: beforeDirection, behind: ferryLead)
    }
    static func isRailroad(_ s: String, beforeDirection: Bool = false) -> Bool {
        matches(s, railroad, beforeDirection: beforeDirection)
    }
    static func isArrive(_ s: String, beforeDirection: Bool = false) -> Bool {
        matches(s, arrive, beforeDirection: beforeDirection)
    }

    static func hasLeftToken(_ s: String)  -> Bool { firstIndex(s, leftTokens) != nil }
    static func hasRightToken(_ s: String) -> Bool { firstIndex(s, rightTokens) != nil }

    // MARK: - Textual turn fallback (geometry unavailable)

    /// Direction from text alone, used only when geometry can't supply an
    /// angle (first step / degenerate polyline). Two fixes vs the legacy
    /// code: (1) word-boundary matching so road names don't trip it,
    /// (2) the EARLIEST direction token in the clause wins (the turn verb
    /// comes before "onto <Road>"), not a hardcoded left-before-right.
    static func textualTurn(_ s: String) -> ManeuverKind {
        let li = firstIndex(s, leftTokens)
        let ri = firstIndex(s, rightTokens)

        let side: Side?
        switch (li, ri) {
        case let (l?, r?): side = l <= r ? .left : .right
        case (_?, nil):    side = .left
        case (nil, _?):    side = .right
        case (nil, nil):   side = nil
        }

        guard let side else { return .straight }

        let sharp = containsAny(s, sharpTokens)
        let slight = containsAny(s, slightTokens)
        switch (side, sharp, slight) {
        case (.left,  true,  _):    return .sharpLeft
        case (.left,  false, true): return .slightLeft
        case (.left,  false, false): return .left
        case (.right, true,  _):    return .sharpRight
        case (.right, false, true): return .slightRight
        case (.right, false, false): return .right
        }
    }

    private enum Side { case left, right }

    // MARK: - Matching primitives

    /// What may stand between the start of the left/right word and a U-turn.
    static let uTurnLead = #"^\w+\W+"#

    /// What stands right before a ferry that is the maneuver, not the street:
    /// "board the ferry", "auf die Fähre", "na prom", "onto ferry". Czech "na"
    /// with a name in -u is a street ("Na Přívozu").
    static let ferryLead = #"\b(?:the|die|le|el|il|de|het|den|det|na(?! \w+u\b)|a|till|til|onto) "#

    /// English names the street after "onto" ("Continue onto Railway Street");
    /// "onto the ramp", "onto ferry" or "onto exit 12" is the maneuver.
    static let streetAfterOnto = #"\bonto\b(?! (?:the|an?)\b| (?:ferry|ramp|exit)(?:$|[,.;]| \d| (?:ramp|to|towards?|for|and|then)\b))"#

    /// Does the instruction, minus its street name, name this family?
    /// `behind`: a keyword past the left/right word (where the searched text
    /// starts) still counts right after this pattern.
    private static func matches(_ s: String, _ tokens: [String], beforeDirection: Bool = false,
                                behind: String? = nil) -> Bool {
        let onto = s.range(of: streetAfterOnto, options: .regularExpression)
        let text = onto.map { String(s[..<$0.lowerBound]) } ?? s
        guard containsToken(text, tokens) else { return false }
        guard beforeDirection, let dir = firstIndex(text, leftTokens + rightTokens) else { return true }
        if containsToken((text as NSString).substring(to: dir), tokens) { return true }
        guard let behind else { return false }
        let tail = (text as NSString).substring(from: dir)
        return tokens.contains { token in
            let word = bounded[token] ?? NSRegularExpression.escapedPattern(for: token)
            return tail.range(of: behind + "(?:" + word + ")", options: .regularExpression) != nil
        }
    }

    private static let boundedRegexes: [String: NSRegularExpression] = bounded.mapValues {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: $0, options: [])
    }

    private static func containsToken(_ s: String, _ tokens: [String]) -> Bool {
        let full = NSRange(location: 0, length: (s as NSString).length)
        return tokens.contains { token in
            guard let re = boundedRegexes[token] else { return s.contains(token) }
            return re.firstMatch(in: s, options: [], range: full) != nil
        }
    }

    private static func containsAny(_ s: String, _ needles: [String]) -> Bool {
        needles.contains { s.contains($0) }
    }

    /// Index (UTF-16 offset) of the earliest WORD-BOUNDARY match of any
    /// token in `tokens`, or `nil`. Word boundary avoids matching "left"
    /// inside "Leftbank" / "cleft" or "right" inside "Wrightson".
    static func firstIndex(_ s: String, _ tokens: [String]) -> Int? {
        var best: Int?
        let ns = s as NSString
        for tok in tokens {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: tok) + "\\b"
            guard let re = try? NSRegularExpression(pattern: pattern,
                                                    options: [.caseInsensitive]) else { continue }
            let m = re.firstMatch(in: s, options: [],
                                  range: NSRange(location: 0, length: ns.length))
            if let m, m.range.location != NSNotFound {
                if best == nil || m.range.location < best! {
                    best = m.range.location
                }
            }
        }
        return best
    }
}
