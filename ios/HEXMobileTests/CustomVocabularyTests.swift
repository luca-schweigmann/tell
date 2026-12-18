import TellShared
import XCTest
@testable import Tell

final class VocabularySpellingTests: XCTestCase {
    func testMatchesWholeWordsOnly() {
        XCTAssertEqual(
            VocabularySpelling.apply(["Hex"], to: "hexagon"),
            "hexagon"
        )
        XCTAssertEqual(
            VocabularySpelling.apply(["Hex"], to: "hex"),
            "Hex"
        )
    }

    func testPrefersTheLongestWindow() {
        XCTAssertEqual(
            VocabularySpelling.apply(["Open", "OpenCode"], to: "open code"),
            "OpenCode"
        )
    }

    func testDoesNotGlueOrdinaryWordsIntoAName() {
        XCTAssertEqual(
            VocabularySpelling.apply(["Ina"], to: "live in a house"),
            "live in a house"
        )
        XCTAssertEqual(
            VocabularySpelling.apply(["Isa"], to: "this is a test"),
            "this is a test"
        )
        XCTAssertEqual(
            VocabularySpelling.apply(["Arun"], to: "go for a run"),
            "go for a run"
        )
    }

    func testDoesNotJoinWordsAcrossNewlines() {
        XCTAssertEqual(
            VocabularySpelling.apply(["OpenCode"], to: "open\n\ncode"),
            "open\n\ncode"
        )
    }
}

/// Engines write a name's commonest spelling (TestFlight build 130: "I added the name 'Stacey'
/// but it keeps coming back and says Stacy"). The heard words are what Apple Speech and
/// Parakeet V2 wrote on the Mac Studio for these names.
final class SoundAlikeSpellingTests: XCTestCase {
    private func spell(_ terms: [String], _ text: String, language: String = "en-US") -> String {
        SoundAlikeSpelling.apply(terms, to: text, language: language)
    }

    func testWritesTheListedSpellingOfANameHeardAnotherWay() {
        let names = ["Stacey", "Jon", "Katherine", "Sara", "Kris", "Aimee", "Bryan", "Rachael", "Meghan", "Phillip"]
        XCTAssertEqual(spell(names, "Can you send the invoice to Stacy tomorrow?"), "Can you send the invoice to Stacey tomorrow?")
        XCTAssertEqual(spell(names, "Stacy and John are coming over tonight."), "Stacey and Jon are coming over tonight.")
        XCTAssertEqual(spell(names, "We're going to Catherine's party."), "We're going to Katherine's party.")
        XCTAssertEqual(spell(names, "I borrowed Sarah’s car."), "I borrowed Sara’s car.")
        XCTAssertEqual(spell(names, "Chris sent over the designs."), "Kris sent over the designs.")
        XCTAssertEqual(spell(names, "Thanks, Amy, that helped."), "Thanks, Aimee, that helped.")
        XCTAssertEqual(spell(names, "Brian booked it with Rachel and Megan."), "Bryan booked it with Rachael and Meghan.")
        XCTAssertEqual(spell(names, "Philip is late."), "Phillip is late.")
    }

    func testTwoTermsThatFitEquallyLeaveTheWordAsHeard() {
        XCTAssertEqual(spell(["Stacey", "Stacie"], "Ask Stacy."), "Ask Stacy.")
    }
}

final class CustomVocabularySettingsTests: XCTestCase {
}

final class WordReplacementsTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "WordReplacementsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @MainActor
    func testReplacementsApplyBeforeLearnedFixesAndWinOverOneWithTheSameWords() async {
        let pipeline = DictationPipeline(
            style: .verbatim,
            language: "en-US",
            corrections: [
                DictationCorrection(heard: "jet hub", meant: "JetHub"),
                DictationCorrection(heard: "cloud code", meant: "Claude Code"),
            ],
            replacements: [
                DictationCorrection(heard: "jet hub", meant: "GitHub"),
                DictationCorrection(heard: "one two three four five six seven eight", meant: "eight words"),
            ]
        )
        let stages = await pipeline.run("Push to jet hub with cloud code, one two three four five six seven eight.")
        XCTAssertEqual(stages.fixed, "Push to GitHub with Claude Code, eight words.")
    }

    /// Never a translated dictation: the translator gets the words as heard, and a dictation
    /// that goes in as spoken still gets its replacements.
    @MainActor
    func testReplacementsNeverTouchATranslatedDictation() async {
        let translation = DictationTranslationSettings()
        let wasEnabled = translation.isEnabled, wasTarget = translation.targetLanguage, wasFailure = translation.lastFailure
        defer {
            translation.isEnabled = wasEnabled
            translation.targetLanguage = wasTarget
            translation.lastFailure = wasFailure
        }
        translation.isEnabled = true
        translation.targetLanguage = "en"
        let stub = StubTranslator()
        stub.replies = [.success("Push it to jet hub")]
        var pipeline = DictationPipeline(
            style: .verbatim,
            language: "es-ES",
            replacements: [DictationCorrection(heard: "jet hub", meant: "GitHub")]
        )
        pipeline.translationEngine = stub.engine
        var stages = await pipeline.run("Súbelo a jet hub")
        XCTAssertEqual(stub.inputs, ["Súbelo a jet hub"])
        XCTAssertEqual(stages.formatted, "Push it to jet hub")

        stub.status = .supported
        stages = await pipeline.run("Súbelo a jet hub")
        XCTAssertEqual(stages.formatted, "Súbelo a GitHub", "went in as spoken")
    }

    func testAnImportThatTurnsCustomVocabularyOnIsUndoneWithItsSwitch() {
        withDefaults { defaults in
            // On by default (D-020): someone turned it off before the import.
            CustomVocabularySettings(defaults: defaults).isEnabled = false
            let store = HexWordsImport(defaults: defaults)
            let file = HexWordsFile(
                vocabulary: [HexWordsTerm(term: "OpenCode", soundsLike: ["open code"])],
                replacements: [HexWordsReplacement(heard: "jet hub", write: "GitHub")]
            )
            store.add(file, turnOnCustomVocabulary: true)
            XCTAssertTrue(CustomVocabularySettings(defaults: defaults).isEnabled)
            XCTAssertEqual(store.lists.vocabulary, ["OpenCode"])
            XCTAssertNotNil(store.availableUndo)
            XCTAssertTrue(store.undo())
            XCTAssertFalse(CustomVocabularySettings(defaults: defaults).isEnabled)
            XCTAssertEqual(store.lists, HexWordsLists())
            XCTAssertNil(store.availableUndo)
        }
    }

    /// Keys that differ only in normalization are two keys to JSON; bridging them into one Swift
    /// dictionary would trap, so the reader never does.
    func testKeysThatDifferOnlyInNormalizationAreTwoUnknownFields() {
        let text = "{\"format\": \"hex.words\", \"version\": 1, \"\u{E9}\": 1, \"e\u{301}\": 2}"
        guard case .read(let file) = HexWordsReader.read(Data(text.utf8)) else { return XCTFail("refused") }
        XCTAssertEqual(file.skipped.count, 2)
        XCTAssertTrue(file.skipped.allSatisfy { $0.reason == .unknownField })
    }
}

final class DictationGlossaryTests: XCTestCase {
    func testGlossaryMirrorsToCustomVocabularyAndExpandsSnippets() throws {
        let dir = try makeTempDir()
        let suite = "tell.glossary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let glossaryStore = TellGlossaryStore(directory: dir)
        var glossary = TellGlossary()
        XCTAssertTrue(glossary.addTerm("Supabase"))
        XCTAssertTrue(glossary.setAlias(heard: "super base", written: "Supabase"))
        XCTAssertTrue(glossary.addTerm("FluidAudio"))
        try glossaryStore.save(glossary, mirrorToCustomVocabulary: true, defaults: defaults)

        let vocab = CustomVocabularySettings(defaults: defaults)
        XCTAssertTrue(vocab.isEnabled, "adding words enables CustomVocabulary automatically")
        XCTAssertEqual(vocab.terms, ["Supabase", "FluidAudio"])

        let entries = TellWordEntry.list(glossary)
        let supabaseEntry = entries.first { $0.written == "Supabase" }
        XCTAssertEqual(supabaseEntry?.heardText, "gehört als „super base“")

        var book = TellSnippetBook()
        XCTAssertTrue(book.add(trigger: "mfg", text: "Mit freundlichen Grüßen,\nLuca"))
        XCTAssertTrue(book.add(trigger: "mein termin", text: "Dienstag um 14:00 Uhr"))
        XCTAssertFalse(book.add(trigger: "MFG", text: "Duplicate"))

        XCTAssertEqual(book.expand(in: "mfg."), "Mit freundlichen Grüßen,\nLuca")
        XCTAssertEqual(
            book.expand(in: "Bitte bestätige mein termin, mfg"),
            "Bitte bestätige Dienstag um 14:00 Uhr, Mit freundlichen Grüßen,\nLuca"
        )
    }

    @MainActor
    func testTellCorePostprocessingAndSnippetsInDictationPipeline() async {
        let snippet = TellSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen,\nLuca")
        let pipeline = DictationPipeline(
            style: .polished,
            language: "de-DE",
            spokenPunctuation: true,
            numbersAsDigits: true,
            tellGlossaryTerms: ["Supabase", "POINT"],
            tellGlossaryAliases: ["super base": "Supabase"],
            tellSnippets: [snippet],
            usesTellPostprocess: true
        )

        let stages = await pipeline.run("Ähm wir testen testen testen testen super base mit zwanzig prozent Rabatt fragezeichen")
        XCTAssertEqual(stages.formatted, "Wir testen Supabase mit 20 % Rabatt?")

        let snippetStages = await pipeline.run("mfg")
        XCTAssertEqual(snippetStages.formatted, "Mit freundlichen Grüßen,\nLuca")
    }

    @MainActor
    func testCohereHybridNumberMatchesCleanAppleLivePreview824() async {
        let raw = "ä Wieso können wir nicht aber 15.8undzwanzig machen?"
        let preview = "Wieso können wir nicht aber 15.824 machen?"
        XCTAssertEqual(
            TellPostprocessor.preFormat(raw, language: "de-DE", livePreview: preview),
            "Wieso können wir nicht aber 15.824 machen?"
        )
        let pipeline = DictationPipeline(style: .polished, language: "de-DE", usesTellPostprocess: true)
        let stages = await pipeline.run(raw, livePreview: preview)
        XCTAssertEqual(stages.formatted, "Wieso können wir nicht aber 15.824 machen?")
    }

    @MainActor
    func testCohereHybridNumberMatchesCleanAppleLivePreview828() async {
        let raw = "ä Wieso können wir nicht aber 15.8undzwanzig machen?"
        let preview = "Wieso können wir nicht aber 15.828 machen?"
        XCTAssertEqual(
            TellPostprocessor.preFormat(raw, language: "de-DE", livePreview: preview),
            "Wieso können wir nicht aber 15.828 machen?"
        )
        let pipeline = DictationPipeline(style: .polished, language: "de-DE", usesTellPostprocess: true)
        let stages = await pipeline.run(raw, livePreview: preview)
        XCTAssertEqual(stages.formatted, "Wieso können wir nicht aber 15.828 machen?")
    }

    @MainActor
    func testNormalCohereNumberIsNotOverwrittenByLivePreview() async {
        let raw = "Wieso können wir nicht aber 15.824 machen?"
        let preview = "Wieso können wir nicht aber 15.828 machen?"
        XCTAssertEqual(
            TellPostprocessor.preFormat(raw, language: "de-DE", livePreview: preview),
            "Wieso können wir nicht aber 15.824 machen?"
        )
        let pipeline = DictationPipeline(style: .polished, language: "de-DE", usesTellPostprocess: true)
        let stages = await pipeline.run(raw, livePreview: preview)
        XCTAssertEqual(stages.formatted, "Wieso können wir nicht aber 15.824 machen?")
    }

    @MainActor
    func testGermanNumberSpansConvertWholeBeforeSpokenPunctuation() async {
        let cases: [(String, String)] = [
            ("drei Komma fünf Euro", "3,50 €"),
            ("zwei hundert Euro", "200 €"),
            ("zweihundert Euro", "200 €"),
            ("drei tausend fünfhundert Euro", "3.500 €"),
            ("fünfzehn tausend achthundert achtundzwanzig Euro", "15.828 €"),
            ("zwei Komma fünf Prozent", "2,5 %"),
            ("null Komma fünf Sekunden", "0,5 Sekunden"),
            ("eins Komma fünf Stunden", "1,5 Stunden"),
            ("zwölf Komma neun neun Euro", "12,99 €"),
            ("Hallo Komma wir brauchen zwei Komma fünf Prozent", "Hallo, wir brauchen 2,5 %"),
            ("Hallo Komma wie geht es dir", "Hallo, wie geht es dir"),
            ("irgendwas drei Komma fünf Euro", "irgendwas 3,50 €"),
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(TellPostprocessor.preFormat(raw, language: "de-DE"), expected, raw)
        }

        let pipeline = DictationPipeline(
            style: .polished,
            language: "de-DE",
            spokenPunctuation: true,
            numbersAsDigits: true,
            usesTellPostprocess: true
        )
        let stages = await pipeline.run("Hallo Komma wir brauchen zwei Komma fünf Prozent Fragezeichen")
        XCTAssertEqual(stages.formatted, "Hallo, wir brauchen 2,5 %?")
    }

    @MainActor
    func testGermanNumbersLeaveFormattedDigitsCodesAndArticlesUntouched() {
        let fixed = "15.828 und 3,50 € und 50 % um 12:30 mit B2B A8 3D 4K iPhone 13 8fach 80er."
        XCTAssertEqual(TellPostprocessor.preFormat(fixed, language: "de-DE"), fixed)
        for text in ["ein paar Minuten", "eine Minute bitte", "eine Stunde", "drei fünfzig Euro"] {
            XCTAssertEqual(TellPostprocessor.preFormat(text, language: "de-DE"), text, text)
        }
        XCTAssertEqual(TellPostprocessor.preFormat("ein Euro", language: "de-DE"), "1 €")
    }
}
