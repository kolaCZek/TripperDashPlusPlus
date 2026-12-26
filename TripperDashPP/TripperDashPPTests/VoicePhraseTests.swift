//
//  VoicePhraseTests.swift
//  TripperDashPPTests
//
//  Truth-table tests for the spoken-guidance phrase templates. Pure —
//  VoicePhrase has no AVFoundation dependency, so these run headless.
//

import Testing
import Foundation
@testable import TripperDashPP

struct VoicePhraseTests {

    // MARK: - Maneuver, English

    @Test func turnRightNearEnglish() {
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .english)
                == "In 300 metres, turn right")
    }

    @Test func turnLeftNowEnglish() {
        // "now" tier drops the distance clause.
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .english)
                == "turn left")
    }

    @Test func turnLeftFarEnglish() {
        #expect(VoicePhrase.maneuver(.left, tier: .far, language: .english)
                == "In one kilometre, turn left")
    }

    // MARK: - Maneuver, Czech

    @Test func turnRightNearCzech() {
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .czech)
                == "Za tři sta metrů odbočte vpravo")
    }

    @Test func turnLeftNowCzech() {
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .czech)
                == "odbočte vlevo")
    }

    // MARK: - Roundabout ordinals

    @Test func roundaboutExitEnglish() {
        #expect(VoicePhrase.maneuver(.roundabout(exit: 2, clockwise: false),
                                     tier: .now, language: .english)
                == "at the roundabout, take the second exit")
    }

    @Test func roundaboutExitCzech() {
        #expect(VoicePhrase.maneuver(.roundabout(exit: 3, clockwise: false),
                                     tier: .now, language: .czech)
                == "na kruhovém objezdu třetí výjezd")
    }

    @Test func roundaboutOutOfRangeFallsBack() {
        // Exit 0 / >9 → generic "follow the arrow" phrasing, never crash.
        #expect(VoicePhrase.maneuver(.roundabout(exit: 0, clockwise: false),
                                     tier: .now, language: .english)
                == "at the roundabout, follow the arrow")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 12, clockwise: true),
                                     tier: .now, language: .czech)
                == "na kruhovém objezdu jeďte podle šipky")
    }

    // MARK: - Straight suppression

    @Test func straightSuppressedFarAndNear() {
        // Plain "continue straight" is noise far out — nil until `.now`.
        #expect(VoicePhrase.maneuver(.straight, tier: .far, language: .english) == nil)
        #expect(VoicePhrase.maneuver(.straight, tier: .near, language: .czech) == nil)
        #expect(VoicePhrase.maneuver(.straight, tier: .now, language: .english)
                == "continue straight")
    }

    // MARK: - Non-maneuver prompts

    @Test func reroutingPhrases() {
        #expect(VoicePhrase.rerouting(.czech) == "Přepočítávám trasu.")
        #expect(VoicePhrase.rerouting(.english) == "Recalculating route.")
    }

    @Test func arrivedPhrases() {
        #expect(VoicePhrase.arrived(.czech) == "Dojeli jste do cíle.")
        #expect(VoicePhrase.arrived(.english) == "You have arrived at your destination.")
    }

    // MARK: - Additional languages

    @Test func turnRightNearOtherLanguages() {
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .german)
                == "In 300 Metern, rechts abbiegen")
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .french)
                == "Dans 300 mètres, tournez à droite")
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .italian)
                == "svolta a sinistra")
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .polish)
                == "skręć w lewo")
        #expect(VoicePhrase.maneuver(.right, tier: .now, language: .slovak)
                == "odbočte vpravo")
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .spanish)
                == "gire a la izquierda")
    }

    @Test func roundaboutOrdinalsOtherLanguages() {
        #expect(VoicePhrase.maneuver(.roundabout(exit: 2, clockwise: false),
                                     tier: .now, language: .german)
                == "im Kreisverkehr die zweite Ausfahrt nehmen")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 3, clockwise: false),
                                     tier: .now, language: .italian)
                == "alla rotonda, prendi la terza uscita")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 2, clockwise: false),
                                     tier: .now, language: .portuguese)
                == "na rotatória, pegue a segunda saída")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 1, clockwise: false),
                                     tier: .now, language: .hindi)
                == "गोल चक्कर पर पहला निकास लें")
    }

    @Test func imperialEnglishSaysMiles() {
        #expect(VoicePhrase.maneuver(.left, tier: .far, language: .english, imperial: true)
                == "In half a mile, turn left")
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .english, imperial: true)
                == "In 1000 feet, turn right")
        #expect(VoicePhrase.maneuver(.right, tier: .now, language: .english, imperial: true)
                == "turn right")
        // Languages without imperial phrases keep metric.
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .german, imperial: true)
                == VoicePhrase.maneuver(.right, tier: .near, language: .german))
    }

    @Test func englishOnAnIndianPhoneUsesTheIndianVoice() {
        #expect(VoiceNavigator.voiceCode("en-GB", region: "IN") == "en-IN")
        #expect(VoiceNavigator.voiceCode("en-GB", region: "GB") == "en-GB")
        #expect(VoiceNavigator.voiceCode("en-GB", region: nil) == "en-GB")
        #expect(VoiceNavigator.voiceCode("hi-IN", region: "IN") == "hi-IN")
    }

    @Test func portugueseAndHindiCompose() {
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .portuguese)
                == "Em 300 metros, vire à direita")
        #expect(VoicePhrase.maneuver(.left, tier: .far, language: .hindi)
                == "एक किलोमीटर बाद, बाएँ मुड़ें")
        #expect(VoicePhrase.speedLimit(60, language: .hindi) == "गति सीमा 60.")
    }

    @Test func ukrainianAndRussianCompose() {
        #expect(VoicePhrase.maneuver(.left, tier: .far, language: .ukrainian)
                == "Через кілометр, поверніть ліворуч")
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .russian)
                == "Через триста метров, поверните направо")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 2, clockwise: false),
                                     tier: .now, language: .ukrainian)
                == "на кільці другий з'їзд")
        #expect(VoicePhrase.maneuver(.roundabout(exit: 4, clockwise: false),
                                     tier: .now, language: .russian)
                == "на кольце четвёртый съезд")
        #expect(VoicePhrase.speedLimit(90, language: .ukrainian) == "Обмеження швидкості 90.")
    }

    @Test func nearPromptSaysTheRealDistance() {
        let texts: [(VoiceLanguage, String, String, String)] = [
            (.czech, "Za tři sta metrů", "Za dvě stě metrů", "Za sto metrů"),
            (.slovak, "O tristo metrov", "O dvesto metrov", "O sto metrov"),
            (.english, "In 300 metres", "In 200 metres", "In 100 metres"),
            (.german, "In 300 Metern", "In 200 Metern", "In 100 Metern"),
            (.polish, "Za trzysta metrów", "Za dwieście metrów", "Za sto metrów"),
            (.french, "Dans 300 mètres", "Dans 200 mètres", "Dans 100 mètres"),
            (.spanish, "En 300 metros", "En 200 metros", "En 100 metros"),
            (.italian, "Tra 300 metri", "Tra 200 metri", "Tra 100 metri"),
            (.portuguese, "Em 300 metros", "Em 200 metros", "Em 100 metros"),
            (.hindi, "तीन सौ मीटर बाद", "दो सौ मीटर बाद", "सौ मीटर बाद"),
            (.ukrainian, "Через триста метрів", "Через двісті метрів", "Через сто метрів"),
            (.russian, "Через триста метров", "Через двести метров", "Через сто метров"),
        ]
        #expect(texts.count == VoiceLanguage.allCases.count)
        func say(_ lang: VoiceLanguage, _ meters: Double, imperial: Bool = false) -> String? {
            VoicePhrase.maneuver(.right, tier: .near, language: lang, imperial: imperial, distance: meters)
        }
        for (lang, far, middle, close) in texts {
            let turn = lang.lexicon.join + lang.lexicon.action(.right)
            let cases: [(Double, String)] = [(320, far), (250, far), (249, middle), (180, middle),
                                             (150, middle), (149, close), (80, close)]
            for (meters, text) in cases {
                #expect(say(lang, meters) == text + turn, "\(lang.rawValue) \(meters)")
            }
        }
        #expect(say(.english, 320, imperial: true) == "In 1000 feet, turn right")
        #expect(say(.english, 180, imperial: true) == "In 600 feet, turn right")
        #expect(say(.english, 80, imperial: true) == "In 300 feet, turn right")
        #expect(say(.german, 180, imperial: true) == say(.german, 180))   // no imperial phrases: metric
        // The other tiers don't depend on it.
        #expect(VoicePhrase.maneuver(.left, tier: .far, language: .english, distance: 820)
                == "In one kilometre, turn left")
        #expect(VoicePhrase.maneuver(.left, tier: .now, language: .english, distance: 20) == "turn left")
    }

    @Test func everyLanguageHasNonEmptyPromptsForEveryManeuver() {
        let kinds: [ManeuverKind] = [
            .straight, .slightLeft, .left, .sharpLeft, .slightRight, .right,
            .sharpRight, .uTurnLeft, .uTurnRight, .mergeLeft, .mergeRight,
            .forkLeft, .forkRight, .forkStraight, .exitLeft, .exitRight,
            .roundabout(exit: 2, clockwise: false), .arrive, .ferry, .railroad,
        ]
        for lang in VoiceLanguage.allCases {
            #expect(!VoicePhrase.rerouting(lang).isEmpty)
            #expect(!VoicePhrase.arrived(lang).isEmpty)
            #expect(!VoicePhrase.speedCamera(lang).isEmpty)
            #expect(!lang.lexicon.speedLimit.isEmpty)
            #expect(VoicePhrase.speedLimit(50, language: lang) == "\(lang.lexicon.speedLimit) 50.")
            for k in kinds {
                let p = VoicePhrase.maneuver(k, tier: .now, language: lang)
                #expect(p != nil && !(p ?? "").isEmpty,
                        "empty prompt for \(k) in \(lang.rawValue)")
            }
        }
    }

    @Test func chainedPromptsCompose() {
        #expect(VoicePhrase.maneuver(.right, tier: .near, language: .english, then: .left)
                == "In 300 metres, turn right, then turn left")
        #expect(VoicePhrase.maneuver(.right, tier: .now, language: .czech, then: .left)
                == "odbočte vpravo, pak odbočte vlevo")
        #expect(VoicePhrase.maneuver(.left, tier: .near, language: .russian, then: .right)
                == "Через триста метров, поверните налево, затем поверните направо")
    }

    @Test func everyLanguageChainsWithItsConnector() {
        let connectors: [VoiceLanguage: String] = [
            .czech: ", pak ", .slovak: ", potom ", .english: ", then ",
            .german: ", dann ", .polish: ", a potem ", .french: ", puis ",
            .spanish: " y luego ", .italian: " e poi ", .portuguese: " e depois ",
            .hindi: ", फिर ", .ukrainian: ", потім ", .russian: ", затем ",
        ]
        for lang in VoiceLanguage.allCases {
            let lex = lang.lexicon
            #expect(lex.then == connectors[lang], "\(lang.rawValue)")
            let plain = VoicePhrase.maneuver(.right, tier: .near, language: lang)
            #expect(VoicePhrase.maneuver(.right, tier: .near, language: lang, then: .sharpLeft)
                    == (plain ?? "") + lex.then + lex.action(.sharpLeft))
        }
    }

    @Test func onlyTurnsChain() {
        #expect(VoicePhrase.chainable(.right) && VoicePhrase.chainable(.forkLeft)
                && VoicePhrase.chainable(.exitRight))
        for k: ManeuverKind in [.straight, .roundabout(exit: 2, clockwise: false), .arrive,
                                .arriveLeft, .arriveRight, .recalculating, .ferry, .railroad] {
            #expect(!VoicePhrase.chainable(k))
        }
    }

    // MARK: - Device-language default resolution

    @Test func matchingResolvesSupportedLanguagesRegionAgnostic() {
        #expect(VoiceLanguage.matching(Locale(identifier: "cs_CZ")) == .czech)
        #expect(VoiceLanguage.matching(Locale(identifier: "sk_SK")) == .slovak)
        #expect(VoiceLanguage.matching(Locale(identifier: "de_AT")) == .german)
        #expect(VoiceLanguage.matching(Locale(identifier: "pl_PL")) == .polish)
        #expect(VoiceLanguage.matching(Locale(identifier: "fr_CA")) == .french)
        #expect(VoiceLanguage.matching(Locale(identifier: "es_MX")) == .spanish)
        #expect(VoiceLanguage.matching(Locale(identifier: "it_IT")) == .italian)
        #expect(VoiceLanguage.matching(Locale(identifier: "pt_BR")) == .portuguese)
        #expect(VoiceLanguage.matching(Locale(identifier: "pt_PT")) == .portuguese)
        #expect(VoiceLanguage.matching(Locale(identifier: "hi_IN")) == .hindi)
        #expect(VoiceLanguage.matching(Locale(identifier: "uk_UA")) == .ukrainian)
        #expect(VoiceLanguage.matching(Locale(identifier: "ru_RU")) == .russian)
        #expect(VoiceLanguage.matching(Locale(identifier: "ru_KZ")) == .russian)
        // Indian English stays English (most Indian iPhones run English).
        #expect(VoiceLanguage.matching(Locale(identifier: "en_IN")) == .english)
        // English regions all collapse to English.
        #expect(VoiceLanguage.matching(Locale(identifier: "en_US")) == .english)
        #expect(VoiceLanguage.matching(Locale(identifier: "en_GB")) == .english)
    }

    @Test func matchingFallsBackToEnglishForUnsupported() {
        #expect(VoiceLanguage.matching(Locale(identifier: "ja_JP")) == .english)
        #expect(VoiceLanguage.matching(Locale(identifier: "nb_NO")) == .english)
        #expect(VoiceLanguage.matching(Locale(identifier: "nl_NL")) == .english)
    }
}
