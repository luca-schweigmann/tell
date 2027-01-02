import Foundation
import TellShared
import XCTest
@testable import Tell

/// Welle O5 (Oracle #5): the trust P0s and the 3-step onboarding, as contracts.
@MainActor
final class WaveO5TrustTests: XCTestCase {

    // MARK: - Onboarding: „Treffer.“ only for a real keyboard dictation

    func testThreeTypedWordsAreNeverAHit() throws {
        let defaults = try makeDefaults()
        let machine = OnboardingStateMachine(
            initialStep: .practice, microphoneGranted: true, fullAccess: .on, practiceKeyboardShown: true, defaults: defaults
        )
        machine.handlePracticeTextChange(from: "", to: "eins zwei drei", tellKeyboardShown: true)
        machine.practiceText = "eins zwei drei"
        XCTAssertEqual(machine.practiceGuidance, .keyboardSetUp, "typing proves the keyboard, not the dictation")
        XCTAssertFalse(machine.practiceDictated)

        // Typed with another keyboard: not even „set up“.
        let other = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true, fullAccess: .on, defaults: defaults)
        other.handlePracticeTextChange(from: "", to: "eins zwei drei", tellKeyboardShown: false)
        other.practiceText = "eins zwei drei"
        XCTAssertEqual(other.practiceGuidance, .switchWithGlobe)
    }

    func testHitNeedsANewResultConsumedOnceAndARealTextChange() throws {
        let defaults = try makeDefaults()
        let machine = OnboardingStateMachine(microphoneGranted: true, fullAccess: .on, defaults: defaults)
        machine.completeFirstSpeak(transcript: "Bin in fünf Minuten da.")
        machine.advanceFromSpeak(microphoneGranted: true, keyboardReady: true)
        XCTAssertEqual(machine.step, .practice)
        XCTAssertEqual(machine.practiceText, "Bin in fünf Minuten da.", "the step-1 sentence waits in the field")

        // The keyboard's last insert from before the practice never counts.
        machine.notePracticeBaselineResult("old")
        machine.notePracticeDictationInserted(resultID: "old")
        machine.practiceText = "Bin in fünf Minuten da. Hallo"
        XCTAssertNotEqual(machine.practiceGuidance, .hit("Bin in fünf Minuten da. Hallo"))

        // A new insert without a text change is not a hit either.
        machine.practiceText = "Bin in fünf Minuten da."
        machine.notePracticeDictationInserted(resultID: "new")
        XCTAssertFalse(machine.practiceDictated)

        machine.practiceText = "Bin in fünf Minuten da. Soll ich dir einen Kaffee mitbringen?"
        XCTAssertEqual(machine.practiceGuidance, .hit("Bin in fünf Minuten da. Soll ich dir einen Kaffee mitbringen?"))

        // Relaunched: the same insert ID is consumed and never counts twice.
        let relaunched = OnboardingStateMachine(initialStep: .practice, fullAccess: .on, practiceText: "Hallo", defaults: defaults)
        relaunched.notePracticeDictationInserted(resultID: "new")
        relaunched.practiceText = "Hallo Welt"
        XCTAssertFalse(relaunched.practiceDictated)
    }

    func testNothingHeardOnlyAfterThePracticeBegan() throws {
        let machine = OnboardingStateMachine(
            initialStep: .practice, fullAccess: .on, practiceKeyboardShown: true, practiceStartedAt: 1_000, defaults: try makeDefaults()
        )
        machine.notePracticeEmptyDictation(at: 900)
        XCTAssertEqual(machine.practiceGuidance, .tapTellKey, "an older empty dictation is not news")
        machine.notePracticeEmptyDictation(at: 1_100)
        XCTAssertEqual(machine.practiceGuidance, .nothingHeard)
        machine.handlePracticeTextChange(from: "", to: "Hallo", tellKeyboardShown: true)
        XCTAssertNotEqual(machine.practiceGuidance, .nothingHeard)
    }

    func testAppleKeyboardNeverOpensTheFullAccessGuideAndTheFieldStays() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, fullAccess: .unconfirmed, defaults: try makeDefaults())
        machine.notePracticeFullAccessTimedOut(tellKeyboardShown: false)
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        machine.notePracticeFullAccessTimedOut(tellKeyboardShown: true)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
    }

    func testCompletedIsSeparateFromARealKeyboardActivation() throws {
        let defaults = try makeDefaults()
        let machine = OnboardingStateMachine(initialStep: .keyboard, defaults: defaults)
        machine.later()
        XCTAssertTrue(machine.leftForLater)
        OnboardingProgress.complete(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: OnboardingProgress.completedKey))
        XCTAssertFalse(OnboardingProgress.keyboardActivated(defaults: defaults), "„Später“ is not an activation")
        OnboardingProgress.markKeyboardActivated(defaults: defaults)
        XCTAssertTrue(OnboardingProgress.keyboardActivated(defaults: defaults))
    }

    func testTheUsersSentenceIsNeverDiscarded() throws {
        let defaults = try makeDefaults()
        let machine = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
        machine.completeFirstSpeak(transcript: "Moritz kommt um neun.")
        machine.retryFirstSpeak(microphoneGranted: true, microphoneDenied: false)
        machine.completeFirstSpeak(transcript: "   ")
        XCTAssertEqual(machine.firstSpeak, .silent)
        XCTAssertEqual(machine.sentence, "Moritz kommt um neun.", "a silent retry keeps the earlier sentence")

        let relaunched = OnboardingStateMachine(initialStep: .keyboard, defaults: defaults)
        relaunched.advanceFromKeyboardConfirmed()
        XCTAssertEqual(relaunched.practiceText, "Moritz kommt um neun.")
    }

    // MARK: - Learned typing data stays viewable and deletable with learning off

    func testLearnedTypingDataStaysDeletableWithLearningOff() async throws {
        let defaults = try makeDefaults()
        let dir = try makeTempDir()
        let settings = TypingJournalSettings(defaults: defaults)
        settings.isEnabled = true
        let journal = TypingJournal(directory: dir, settings: settings)
        journal.record(.retyped, typed: "teh", final: "the")
        let url = dir.appendingPathComponent(TypingJournal.fileName)
        TypingJournal.waitForWrites()
        XCTAssertFalse(TypingJournal.load(from: url).corrections.isEmpty)

        settings.isEnabled = false
        XCTAssertFalse(TypingJournal.load(from: url).corrections.isEmpty, "turning learning off keeps it visible")

        _ = await TypingJournal.delete(in: dir, settings: settings)
        XCTAssertTrue(TypingJournal.load(from: url).isEmpty, "and it can still be deleted for good")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Glossary never overwrites the keyboard's words

    func testGlossaryAdoptsKeyboardWordsInsteadOfOverwritingThem() throws {
        let suite = "tell.o5.vocab.\(UUID().uuidString)"
        let vocabDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        CustomVocabularySettings(defaults: vocabDefaults).terms = ["Mauritz", "Supabase"]

        let store = TellGlossaryStore(directory: try makeTempDir(), vocabularySuite: suite)
        var glossary = TellGlossary(terms: ["Kubernetes"])
        glossary.aliases["super base"] = "Supabase"
        let merged = store.adoptingKeyboardWords(glossary)
        XCTAssertEqual(merged.terms, ["Kubernetes", "Mauritz"], "keyboard words join; an alias target is not duplicated")

        try store.save(merged, defaults: vocabDefaults)
        let mirrored = Set(CustomVocabularySettings(defaults: vocabDefaults).terms)
        XCTAssertTrue(mirrored.isSuperset(of: ["Mauritz", "Supabase", "Kubernetes"]), "\(mirrored)")

        // A store outside the App Group (tests, previews) never reads the shared suite by itself.
        XCTAssertNil(TellGlossaryStore(directory: try makeTempDir()).vocabularySuite)
    }

    // MARK: - Sync honesty

    func testSyncWithOnlyAKeyIsNotConnectedDevices() {
        XCTAssertEqual(TellSyncController.syncState(hasKey: false, lastSyncAt: nil), .off)
        XCTAssertEqual(TellSyncController.syncState(hasKey: true, lastSyncAt: nil), .setUpOnThisIPhone)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(TellSyncController.syncState(hasKey: true, lastSyncAt: at), .synced(lastSyncAt: at))

        let keyOnly = TellSyncController.statusSummary(for: .setUpOnThisIPhone, transportReady: true)
        XCTAssertEqual(keyOnly, String(localized: "Set up on this iPhone"))
        for claim in ["connected", "verbunden", "synced", "synchronisiert"] {
            XCTAssertFalse(keyOnly.localizedCaseInsensitiveContains(claim), keyOnly)
        }
        let paused = TellSyncController.statusSummary(for: .synced(lastSyncAt: at), transportReady: false, now: at.addingTimeInterval(60))
        XCTAssertTrue(paused.hasSuffix(String(localized: "Sync paused")), paused)
    }

    // MARK: - Search empty states

    func testSearchEmptyStatesAreHelpfulAndNeverPremature() {
        XCTAssertEqual(TellSearchEmptyState.idle(hasWords: false, hasSnippets: false), .nothingYet)
        XCTAssertEqual(TellSearchEmptyState.idle(hasWords: true, hasSnippets: false), .wordsAndSnippetsOnly)
        XCTAssertEqual(TellSearchEmptyState.afterSearch(isCurrent: false, scopeHits: 0, allHits: 0), .pending,
                       "no „Keine Treffer“ while the 80 ms debounce still runs")
        XCTAssertEqual(TellSearchEmptyState.afterSearch(isCurrent: true, scopeHits: 0, allHits: 3), .elsewhere(3))
        XCTAssertEqual(TellSearchEmptyState.afterSearch(isCurrent: true, scopeHits: 0, allHits: 0), .none)
        XCTAssertEqual(TellSearchEmptyState.afterSearch(isCurrent: true, scopeHits: 2, allHits: 5), .results)
    }

    // MARK: - Tap-on-word correction

    func testWordFixReplacesOnlyTheTappedWord() {
        let text = "Moritz kommt, Moritz bleibt."
        XCTAssertEqual(TellWordFix.replacingWord(at: 2, in: text, with: "Mauritz"), "Moritz kommt, Mauritz bleibt.")
        XCTAssertEqual(TellWordFix.replacingWord(at: 9, in: text, with: "Mauritz"), text)
        XCTAssertEqual(TellWordFix.replacingWord(at: 0, in: text, with: "  "), text)
        let url = try? XCTUnwrap(TellWordFix.url(forWordAt: 3))
        XCTAssertEqual(url.flatMap(TellWordFix.wordIndex(from:)), 3)
    }

    // MARK: - Meetings: markers jump into the transcript

    func testMarkerJumpsToTheTurnItFallsIn() {
        let turns = [
            TellTranscriptTurn(id: "a", speaker: "Aufnahme", timestamp: "00:00", text: "Hallo"),
            TellTranscriptTurn(id: "b", speaker: "Aufnahme", timestamp: "00:30", text: "Budget"),
            TellTranscriptTurn(id: "c", speaker: "Aufnahme", timestamp: "01:10", text: "Termine"),
        ]
        XCTAssertEqual(TellMeetingDetailView.turnID(for: TellMeetingMarker(offsetSeconds: 45, label: "M"), in: turns), "b")
        XCTAssertEqual(TellMeetingDetailView.turnID(for: TellMeetingMarker(offsetSeconds: 70, label: "M"), in: turns), "c")
        XCTAssertNil(TellMeetingDetailView.turnID(for: TellMeetingMarker(offsetSeconds: 5, label: "M"), in: []))
    }

    // MARK: - Settings: automatic language names what it picks

    func testAutomaticLanguageIsConcrete() {
        let automatic = String(localized: "Automatic")
        let picked = TellSettingsSheet.languageSummary(dictationLanguage: nil, automaticLanguage: "de-DE", keyboardLanguages: [])
        XCTAssertNotEqual(picked, automatic)
        XCTAssertTrue(picked.hasPrefix(automatic), picked)
        let follows = TellSettingsSheet.languageSummary(dictationLanguage: nil, automaticLanguage: nil, keyboardLanguages: ["de"])
        XCTAssertNotEqual(follows, automatic)
        // Several languages for the offline model: the overview names all of them, not the one below.
        let several = LanguageSelection("de,en")
        let both = TellSettingsSheet.languageSummary(
            dictationLanguage: "fr-FR", automaticLanguage: nil, keyboardLanguages: [], spokenLanguages: several
        )
        XCTAssertEqual(both, several.settingsName)
        for language in [CohereLanguage.german, .english] { XCTAssertTrue(both.contains(language.displayName), both) }
        XCTAssertEqual(OnboardingStyleChoice.allCases.count, 3)
        XCTAssertEqual(DictationStyle.allCases.count, 4, "Settings offers all four styles")
    }
}
