import UIKit
import XCTest
@testable import Tell

@MainActor
final class TypingPolicyH1Tests: XCTestCase {
    private var savedMajorVersion = 0

    override func setUp() async throws {
        savedMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = savedMajorVersion
    }

    private func corrector() throws -> AutocorrectEngine {
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
        ac.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
        ac.decoderKeys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 402)))
        return ac
    }

    private func replacement(_ text: String, _ ac: AutocorrectEngine, centered: Bool = false) -> String? {
        let token = AutocorrectEngine.currentToken(in: text) ?? ""
        ac.decoderTaps = centered ? token.lowercased().compactMap { ac.decoderKeys?.centres[$0] } : nil
        return ac.replacementOnSpace(beforeInput: text, field: .text, autocorrectionType: .default)?.replacement
    }

    func testStructuralTokensStayLiteral() throws {
        let ac = try corrector()
        for token in ["https://example.org/auth", "example.org?name=thwir", "user@example.org", "@thwir", "#thwir", "snake_thwir",
                      "--thwir", "v3", "p9thwir", "node.thwir", "obj->thwir", "Type::thwir",
                      "C:\\thwir", "`thwir", "`code thwir", "ALL_CAPS", "HTTP", "JSON",
                      "getUserId", "fetchData", "tableView", "viewModel", "isEnabled", "parseJSON", "userName"] {
            XCTAssertNil(replacement(token, ac, centered: true), token)
        }
        XCTAssertEqual(AutocorrectEngine.currentToken(in: "'hello"), "hello")
        XCTAssertEqual(AutocorrectEngine.currentToken(in: "a `code` hello"), "hello")
    }

    func testSingleShiftBoundaryRequiresCommonWordAndProperName() throws {
        let ac = try corrector()
        for (token, expected) in [("laterMary", "later Mary"), ("andMary", "and Mary"), ("toJohn", "to John"),
                                  ("leaveTom", "leave Tom"), ("andI", "and I")] {
            XCTAssertEqual(replacement(token, ac, centered: true), expected, token)
        }
        for token in ["getUserId", "fetchData", "tableView", "viewModel", "isEnabled", "parseJSON", "userName",
                      "andData", "andM", "andMARY", "qzxMary", "aMary", "x.andMary", "f(andMary", "x->andMary", "`andMary"] {
            XCTAssertNil(replacement(token, ac, centered: true), token)
        }
        ac.suppressAndKeep("andMary")
        XCTAssertNil(replacement("andMary", ac, centered: true))
    }

    func testProperNamePossessivesAndRealWordsEndingInS() throws {
        let ac = try corrector()
        for (token, expected) in [("Marys", "Mary's"), ("Melanies", "Melanie's"), ("Vladimirs", "Vladimir's")] {
            XCTAssertEqual(replacement(token, ac, centered: true), expected, token)
        }
        for token in ["Toms", "James", "Chris", "Thomas", "Paris", "Charles", "Lucas", "Carlos", "Texas", "Mars", "Windows", "Linux", "Notes", "Settings", "Lukas", "Numidians", "Gais"] {
            XCTAssertTrue(ac.knowsAsTyped(token) || ac.decoder?.model.index(of: token.lowercased()) != nil, token)
            XCTAssertNil(ac.properNamePossessive(token), token)
            XCTAssertNil(replacement(token, ac, centered: true), token)
        }
        ac.loadLexiconEntries([("Zelora", "Zelora")])
        XCTAssertEqual(replacement("Zeloras", ac), "Zelora's")
        ac.suppressAndKeep("Marys")
        XCTAssertNil(replacement("Marys", ac))
    }

    func testShiftedPronounNeedsOffCenterTapAndLowercasePredicate() throws {
        let ac = try corrector()
        let keys = try XCTUnwrap(ac.decoderKeys)
        let i = try XCTUnwrap(keys.centres["i"])
        for key: Character in ["j", "o", "u", "k"] {
            let center = try XCTUnwrap(keys.centres[key])
            let near = CGPoint(x: center.x + (i.x - center.x) * 0.45, y: center.y + (i.y - center.y) * 0.45)
            let letter = String(key).uppercased()
            XCTAssertEqual(ac.shiftedPronounRepair(letter, next: "had", taps: [near], keys: keys), "I", letter)
            XCTAssertNil(ac.shiftedPronounRepair(letter, next: "had", taps: [center], keys: keys))
            for next in ["Smith", "Henry", "grade", "Had", "captain"] {
                XCTAssertNil(ac.shiftedPronounRepair(letter, next: next, taps: [near], keys: keys), next)
            }
            XCTAssertNil(replacement(letter, ac), "must wait for the next word")
        }
        ac.setLanguage(.german)
        XCTAssertNil(ac.shiftedPronounRepair("J", next: "had", taps: [i], keys: keys))
    }

    func testUnknownCenterTapNamesAndIdentifiersArePreserved() throws {
        let ac = try corrector()
        for word in ["Rima", "Edmundo", "Adriano", "Mennad", "kubectl", "hxnm", "cmake", "xcodegen"] {
            XCTAssertNil(replacement(word, ac, centered: true), word)
        }
        XCTAssertEqual(replacement("teh", ac, centered: true), "the")
    }

    func testShiftedPronounCommitsOnlyOnFollowingSpaceAndCanBeUndone() throws {
        for (next, ending, drift, expected) in [("had", " ", 0.45, "I had "), ("Smith", " ", 0.45, "O Smith "),
                                               ("had", ".", 0.45, "O had."), ("had", " ", 0.0, "O had ")] {
            let ac = try corrector()
            let target = FixtureTextTarget(text: "better than ")
            target.autocapitalizationType = UITextAutocapitalizationType.none
            let engine = FullKeyboardEngine(target: target, autocorrect: ac)
            engine.width = 402
            engine.letterOdds = ac.decoder?.model
            var now = 1000.0
            engine.clock = { now }
            engine.configureForField()
            func tap(_ kind: KeyKind, towardI: Double = 0) throws {
                let f = try XCTUnwrap(engine.layout.key(kind)).frame
                let i = engine.layout.key(.character("i"))?.frame ?? f
                let p = CGPoint(x: f.midX + (i.midX - f.midX) * towardI, y: f.midY)
                engine.touchBegan(id: 1, at: p)
                engine.touchEnded(id: 1, at: p)
                now += 0.1
            }
            try tap(.shift)
            try tap(.character("o"), towardI: drift)
            try tap(.space)
            XCTAssertTrue(target.text.hasSuffix("O "), target.text)
            for letter in next {
                if engine.isUppercase != letter.isUppercase { try tap(.shift) }
                try tap(.character(String(letter).lowercased()))
            }
            if ending == " " { try tap(.space) } else {
                try tap(.layerSwitch(.numbers))
                try tap(.character("."))
            }
            XCTAssertEqual(SmartPunctuation.plain(target.text), "better than " + expected)
            if expected == "I had " {
                XCTAssertTrue(engine.undoRetroactiveRepairIfNeeded())
                XCTAssertEqual(SmartPunctuation.plain(target.text), "better than O had ")
            }
        }
    }

    func testContextualMarginRequiresAttestedPairAndAmbiguousTap() throws {
        let ac = try corrector()
        let decoder = try XCTUnwrap(ac.decoder), keys = try XCTUnwrap(ac.decoderKeys)
        let typed = "tour", reading = "your", previous = "of"
        let taps = try typed.map { try XCTUnwrap(keys.centres[$0]) }
        let costs = decoder.tapCosts(taps, keys: keys)
        XCTAssertEqual(decoder.contextualMargin(7, typed: typed, reading: reading, previous: previous, literalLM: 20, costs: costs, taps: taps, keys: keys), 7)
        var noisy = taps
        let y = try XCTUnwrap(keys.centres["y"])
        noisy[0] = CGPoint(x: (noisy[0].x + y.x) / 2, y: y.y)
        let ambiguous = decoder.tapCosts(noisy, keys: keys)
        XCTAssertTrue(decoder.model.hasPair(previous, reading))
        XCTAssertEqual(decoder.contextualMargin(7, typed: typed, reading: reading, previous: previous, literalLM: 20, costs: ambiguous, taps: noisy, keys: keys), 5.5)
        XCTAssertEqual(decoder.contextualMargin(7, typed: typed, reading: reading, previous: nil, literalLM: 20, costs: ambiguous, taps: noisy, keys: keys), 7)
        XCTAssertEqual(decoder.contextualMargin(7, typed: typed, reading: reading, previous: previous, literalLM: 0, costs: ambiguous, taps: noisy, keys: keys), 7)
    }

    func testExistingSentenceInitialContextAndQuestionTraps() throws {
        let ac = try corrector()
        XCTAssertEqual(ac.revision(of: "Were", before: "Were", next: "demanding", field: .text, autocorrectionType: .default), "We're")
        XCTAssertEqual(ac.revision(of: "Its", before: "Its", next: "like", field: .text, autocorrectionType: .default), "It's")
        for (word, next) in [("Were", "you"), ("Were", "the"), ("Well", "done"), ("Its", "color")] {
            XCTAssertNil(ac.revision(of: word, before: word, next: next, field: .text, autocorrectionType: .default), word + " " + next)
        }
        for modal in ["will", "could", "may", "must", "to"] {
            XCTAssertNil(replacement("they " + modal + " wed", ac))
            XCTAssertNil(ac.revision(of: "wed", before: "they " + modal + " wed", next: "her", field: .text, autocorrectionType: .default))
        }
    }

    func testTwoLetterTitleCaseRequiresEvidenceBeyondTextChecker() throws {
        let ac = try corrector()
        for unknown in ["js", "jt", "jn", "jf", "zq", "xk"] {
            XCTAssertNil(ac.properNoun(for: unknown), unknown)
            let titled = unknown.prefix(1).uppercased() + unknown.dropFirst()
            XCTAssertFalse(ac.knowsAsTyped(titled), titled)
        }
        // Real two-letter names/words with evidence behave as before.
        XCTAssertEqual(ac.properNoun(for: "jo"), "Jo")
        XCTAssertTrue(ac.knowsAsTyped("Jo"))
        for word in ["al", "Al", "ed", "Ed", "ok", "Ok", "is", "Is"] {
            XCTAssertTrue(ac.knowsAsTyped(word), word)
        }
        // User's own terms (Contacts/lexicon, vocabulary, text replacements, learned words) grant evidence.
        XCTAssertFalse(ac.knowsAsTyped("Jx"))
        XCTAssertNil(ac.properNoun(for: "jx"))
        ac.loadLexiconEntries([("Jx", "Jx")])
        XCTAssertTrue(ac.knowsAsTyped("Jx"))
        XCTAssertEqual(ac.properNoun(for: "jx"), "Jx")
        XCTAssertFalse(ac.knowsAsTyped("Zq"))
        ac.setVocabulary(["Zq"])
        XCTAssertTrue(ac.knowsAsTyped("Zq"))
    }

    func testLowITapTwoLetterWordsAndSameLengthCandidateReservation() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        func run(context: String, letters: String, fx: CGFloat, dy: CGFloat) throws -> String {
            let target = FixtureTextTarget(text: context)
            target.autocapitalizationType = .sentences
            let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
            ac.contextModel = model
            ac.decoder = TypingDecoder(model: model)
            let engine = FullKeyboardEngine(target: target, autocorrect: ac)
            engine.width = 402
            engine.letterOdds = model
            var now = 1_000.0
            engine.clock = { now }
            engine.configureForField()
            let jHit = try XCTUnwrap(engine.layout.key(.character("j"))).hitFrame
            let lowITap = CGPoint(x: jHit.minX + fx * jHit.width, y: jHit.minY + dy)
            func tap(_ point: CGPoint) {
                engine.touchBegan(id: 1, at: point)
                engine.touchEnded(id: 1, at: point)
                now += 0.1
            }
            for ch in letters {
                if ch == "j" {
                    tap(lowITap)
                } else {
                    let k = try XCTUnwrap(engine.layout.key(ch == " " ? .space : .character(String(ch))))
                    tap(CGPoint(x: k.frame.midX, y: k.frame.midY))
                }
            }
            return String(target.text.dropFirst(context.count)).trimmingCharacters(in: .whitespaces)
        }

        // Low i-taps across the measured band (12..26 pt above j's centre, plus fx=0.3 dy=18 where
        // r > 0.25 pitch and origin/dev produced Js/Jt): all eight scenarios resolve to i-words.
        let lowTaps: [(fx: CGFloat, dy: CGFloat)] = [
            (0.5, 6), (0.5, 10), (0.5, 14),
            (0.4, 6), (0.4, 10), (0.4, 14),
            (0.3, 6), (0.3, 10), (0.3, 14), (0.3, 18),
        ]
        for (fx, dy) in lowTaps {
            let label = "fx=\(fx) dy=\(dy)"
            XCTAssertEqual(try run(context: "that ", letters: "js ", fx: fx, dy: dy), "is", "that js \(label)")
            XCTAssertEqual(try run(context: "this ", letters: "js ", fx: fx, dy: dy), "is", "this js \(label)")
            XCTAssertEqual(try run(context: "coffee ", letters: "js ", fx: fx, dy: dy), "is", "coffee js \(label)")
            XCTAssertEqual(try run(context: "", letters: "js ", fx: fx, dy: dy), "Is", "sent Js \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "jt ", fx: fx, dy: dy), "it", "that jt \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "jn ", fx: fx, dy: dy), "in", "that jn \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "jf ", fx: fx, dy: dy), "if", "that jf \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "thjs ", fx: fx, dy: dy), "this", "that thjs \(label)")
        }

        // Near j's centre (r <= 0.25 pitch), bigram-backed taps still resolve via candidate reservation,
        // while unigram "coffee js" stays lowercase "js" (no stray capital "Js").
        for (fx, dy) in [(CGFloat(0.4), CGFloat(18)), (CGFloat(0.5), CGFloat(20))] {
            let label = "fx=\(fx) dy=\(dy)"
            XCTAssertEqual(try run(context: "that ", letters: "js ", fx: fx, dy: dy), "is", "that js \(label)")
            XCTAssertEqual(try run(context: "this ", letters: "js ", fx: fx, dy: dy), "is", "this js \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "jt ", fx: fx, dy: dy), "it", "that jt \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "jn ", fx: fx, dy: dy), "in", "that jn \(label)")
            XCTAssertEqual(try run(context: "that ", letters: "thjs ", fx: fx, dy: dy), "this", "that thjs \(label)")
            XCTAssertEqual(try run(context: "coffee ", letters: "js ", fx: fx, dy: dy), "js", "coffee js \(label)")
        }

        // Direct decoder check on the exact 402-pt i/j spec geometry (i keycap [283, 44, 33.5, 45],
        // j keycap [263.25, 100, 33.5, 45], hit frame [260.25, 94.5, 39.5, 56], pitch 39.5 x 56):
        // at (276.05, 112.5) (fx=0.4, dy=18), `i` costs 7.25 > deletionCost 7.0, yet `it` stays in readings.
        let decoder = TypingDecoder(model: model)
        var centres: [Character: CGPoint] = [:]
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        let rowY: [CGFloat] = [66.5, 122.5, 178.5]
        for (r, row) in rows.enumerated() {
            for (idx, ch) in row.enumerated() {
                centres[ch] = CGPoint(x: 201 + (CGFloat(idx) - CGFloat(row.count - 1) / 2) * 39.5, y: rowY[r])
            }
        }
        let specKeys = TypingDecoder.Keys(centres: centres, pitch: CGSize(width: 39.5, height: 56), bottomRowY: 178.5)
        let lowI = CGPoint(x: 260.25 + 0.4 * 39.5, y: 94.5 + 18)
        let tCenter = try XCTUnwrap(specKeys.centres["t"])
        let decision = try XCTUnwrap(decoder.decide(taps: [lowI, tCenter], typed: "jt", previous: "that", literalIsValid: false, keys: specKeys))
        XCTAssertEqual(decision.replacement, "it")
        XCTAssertTrue(decision.readings.contains { $0.text == "it" })
    }

    func testPreciseUnknownTwoLetterTokensStayAsTypedAtGeometricCentres() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let tokens = ["qa", "wp", "ig", "yt", "js", "ny", "hq", "gn", "tf", "nl", "zq", "xk", "qx"]
        func typeCentred(_ token: String, context: String) throws -> String {
            let target = FixtureTextTarget(text: context)
            target.autocapitalizationType = .sentences
            let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
            ac.contextModel = model
            ac.decoder = TypingDecoder(model: model)
            let engine = FullKeyboardEngine(target: target, autocorrect: ac)
            engine.width = 402
            engine.letterOdds = model
            var now = 1_000.0
            engine.clock = { now += 0.1; return now }
            engine.configureForField()
            for ch in token + " " {
                let k = try XCTUnwrap(engine.layout.key(ch == " " ? .space : .character(String(ch))))
                let pt = CGPoint(x: k.frame.midX, y: k.frame.midY)
                engine.touchBegan(id: 1, at: pt)
                engine.touchEnded(id: 1, at: pt)
            }
            return String(target.text.dropFirst(context.count)).trimmingCharacters(in: .whitespaces)
        }
        for tok in tokens {
            XCTAssertEqual(try typeCentred(tok, context: "coffee "), tok, "mid-sentence \(tok)")
            XCTAssertEqual(try typeCentred(tok, context: ""), tok.prefix(1).uppercased() + tok.dropFirst(), "sentence-start \(tok)")
        }

        // Uses geometric key centres, not learned offsets.
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 402)))
        let j = try XCTUnwrap(keys.centres["j"])
        let s = try XCTUnwrap(keys.centres["s"])
        XCTAssertTrue(TypingDecoder.arePrecise([j, s], on: "js", keys: keys, maxPitch: AutocorrectEngine.preciseTwoLetterMaxPitch))
        XCTAssertTrue(TypingDecoder.arePrecise([CGPoint(x: j.x + 3, y: j.y - 5), s], on: "js", keys: keys, maxPitch: AutocorrectEngine.preciseTwoLetterMaxPitch))
        XCTAssertFalse(TypingDecoder.arePrecise([CGPoint(x: j.x, y: j.y - 0.30 * keys.pitch.height), s], on: "js", keys: keys, maxPitch: AutocorrectEngine.preciseTwoLetterMaxPitch))

        let ac = try corrector()
        var shifted = keys
        shifted.centres["j"] = CGPoint(x: j.x, y: j.y + 18)
        ac.decoderGeometricKeys = keys
        ac.decoderKeys = shifted
        ac.decoderTaps = [j, s]
        XCTAssertNil(
            ac.replacementOnSpace(beforeInput: "coffee js", field: .text, autocorrectionType: .default),
            "a precise geometric hit keeps the real-word wall despite shifted decoderKeys"
        )
    }

    func testCenteredCrossRowTyposAutoCorrectAndNearMissesShowInStrip() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        func makeEngine() -> (FixtureTextTarget, FullKeyboardEngine) {
            let target = FixtureTextTarget()
            target.autocapitalizationType = UITextAutocapitalizationType.none
            let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
            ac.contextModel = model
            ac.decoder = TypingDecoder(model: model)
            let engine = FullKeyboardEngine(target: target, autocorrect: ac)
            engine.width = 402
            engine.letterOdds = model
            var now = 100.0
            engine.clock = { now += 0.1; return now }
            engine.configureForField()
            return (target, engine)
        }
        func tapCentered(_ word: String, on engine: FullKeyboardEngine) throws {
            for ch in word {
                let kind: KeyKind = ch == " " ? .space : .character(String(ch))
                let frame = try XCTUnwrap(engine.layout.key(kind)).frame
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                engine.touchBegan(id: 1, at: pt)
                engine.touchEnded(id: 1, at: pt)
            }
        }

        let (t1, e1) = makeEngine()
        try tapCentered("everythjnf ", on: e1)
        XCTAssertEqual(t1.text, "everything ")

        let (t2, e2) = makeEngine()
        try tapCentered("versikn ", on: e2)
        XCTAssertEqual(t2.text, "version ")

        let (t3, e3) = makeEngine()
        try tapCentered("tversikn", on: e3)
        XCTAssertTrue(
            e3.suggestions.dropFirst().contains { $0.replacement.lowercased() == "version" },
            "tversikn strip should surface 'version' via widened beam + near-miss: \(e3.suggestions)"
        )
        try tapCentered(" ", on: e3)
        XCTAssertEqual(t3.text, "tversikn ", "near-miss must not auto-replace when below autoMargin")

        let (t4, e4) = makeEngine()
        try tapCentered("suxjss", on: e4)
        XCTAssertTrue(
            e4.suggestions.dropFirst().contains { $0.replacement.lowercased() == "sucks" },
            "suxjss strip should surface 'sucks' as a tappable near-miss: \(e4.suggestions)"
        )
        try tapCentered(" ", on: e4)
        XCTAssertEqual(t4.text, "suxjss ", "near-miss 'sucks' must stay strip-only on space")
    }

    func testLowercaseRewritePenalizesStrongEnglishProperNouns() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let names = try XCTUnwrap(HexWordList.bundled("en", "names"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(names.value(of: "lakers")), 90)

        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 402)))
        func nudgedLakts() throws -> [CGPoint] {
            let l = try XCTUnwrap(keys.centres["l"])
            let a = try XCTUnwrap(keys.centres["a"])
            let k = try XCTUnwrap(keys.centres["k"])
            let t = try XCTUnwrap(keys.centres["t"])
            let r = try XCTUnwrap(keys.centres["r"])
            let s = try XCTUnwrap(keys.centres["s"])
            // Nudge 't' 30% toward 'r': without proper-noun penalty, 'lakers' clears autoMargin.
            let tNearR = CGPoint(x: t.x + 0.30 * (r.x - t.x), y: t.y)
            return [l, a, k, tNearR, s]
        }

        let taps = try nudgedLakts()
        let unpenalized = TypingDecoder(model: model)
        XCTAssertEqual(unpenalized.decide(taps: taps, typed: "lakts", previous: "have", literalIsValid: false, keys: keys)?.replacement, "lakers")

        var penalized = TypingDecoder(model: model)
        penalized.properNouns = names
        XCTAssertNil(
            penalized.decide(taps: taps, typed: "lakts", previous: "have", literalIsValid: false, keys: keys)?.replacement,
            "lowercase 'lakts' must not auto-replace into proper noun 'Lakers'"
        )

        // End-to-end through AutocorrectEngine: lowercase stays literal, exact 'lakers' still capitalises,
        // and unambiguous proper-noun typos ('mray' -> 'Mary') still correct.
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
        ac.contextModel = model
        ac.decoder = TypingDecoder(model: model)
        ac.decoderKeys = keys
        ac.decoderGeometricKeys = keys
        ac.decoderTaps = taps
        XCTAssertNil(ac.replacementOnSpace(beforeInput: "we have lakts", field: .text, autocorrectionType: .default))
        XCTAssertEqual(ac.replacementOnSpace(beforeInput: "we have Lakts", field: .text, autocorrectionType: .default)?.replacement, "Lakers")
        ac.decoderTaps = try "lakers".map { try XCTUnwrap(keys.centres[$0]) }
        XCTAssertEqual(ac.replacementOnSpace(beforeInput: "the lakers", field: .text, autocorrectionType: .default)?.replacement, "Lakers")
        ac.decoderTaps = try "mray".map { try XCTUnwrap(keys.centres[$0]) }
        XCTAssertEqual(ac.replacementOnSpace(beforeInput: "ask mray", field: .text, autocorrectionType: .default)?.replacement, "Mary")
    }

    /// One kept two-letter token blocks nothing for good: only a second keep teaches it.
    func testUnknownTwoLetterTokenNeedsTwoExplicitKeeps() throws {
        let name = "TwoLetterKeep-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        func makeEngine() -> (FixtureTextTarget, FullKeyboardEngine) {
            let target = FixtureTextTarget(text: "that ")
            let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults))
            ac.decoder = TypingDecoder(model: model)
            let engine = FullKeyboardEngine(target: target, autocorrect: ac)
            engine.width = 402
            engine.letterOdds = model
            var now = 1_000.0
            engine.clock = { now += 0.1; return now }
            engine.configureForField()
            return (target, engine)
        }
        func typeLowJs(_ engine: FullKeyboardEngine) throws {
            let j = try XCTUnwrap(engine.layout.key(.character("j"))).hitFrame
            let s = try XCTUnwrap(engine.layout.key(.character("s"))).frame
            let space = try XCTUnwrap(engine.layout.key(.space)).frame
            for point in [CGPoint(x: j.midX, y: j.minY + 10), CGPoint(x: s.midX, y: s.midY), CGPoint(x: space.midX, y: space.midY)] {
                engine.touchBegan(id: 1, at: point)
                engine.touchEnded(id: 1, at: point)
            }
        }

        // First session: one revert keeps "js" for the session only.
        let (firstText, first) = makeEngine()
        try typeLowJs(first)
        XCTAssertEqual(firstText.text, "that is ")
        first.deleteBackward()
        first.acceptSuggestion(try XCTUnwrap(first.suggestions.first { $0.kind == .revert }))
        XCTAssertEqual(firstText.text, "that js")
        XCTAssertTrue(first.autocorrect.suppressedInSession.contains("js"))
        XCTAssertFalse(LearnedWordsStore(defaults: defaults).contains("js"))

        // A new session still corrects it. The second keep now teaches it across sessions.
        let (secondText, second) = makeEngine()
        try typeLowJs(second)
        XCTAssertEqual(secondText.text, "that is ")
        XCTAssertFalse(second.autocorrect.learnedWords.contains("js"))
        second.autocorrect.suppressAndKeep("js")
        XCTAssertTrue(LearnedWordsStore(defaults: defaults).contains("js"))

        let (thirdText, third) = makeEngine()
        try typeLowJs(third)
        XCTAssertEqual(thirdText.text, "that js ")

        // A word with an apostrophe twin is only kept for the session, however often.
        third.autocorrect.suppressAndKeep("id")
        third.autocorrect.suppressAndKeep("id")
        XCTAssertTrue(third.autocorrect.suppressedInSession.contains("id"))
        XCTAssertFalse(LearnedWordsStore(defaults: defaults).contains("id"))

        let once = TypingJournalCorrection(kind: .undone, typed: "is", final: "js", at: 1)
        let twice = TypingJournalCorrection(kind: .keptTyped, typed: "is", final: "js", at: 2)
        XCTAssertFalse(TypingLearning.derive(from: [once]).rejected.contains("js"))
        XCTAssertTrue(TypingLearning.derive(from: [once, twice]).rejected.contains("js"))
    }
}
