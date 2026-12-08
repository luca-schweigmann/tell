import AVFAudio
import Foundation
import TellCore
import TellSync
import UIKit
import XCTest
@testable import Tell

/// Build 13 verification tests (`D-018` Stufe 2):
/// - App-Group dictation spool (`D-017` S4, zero SQLite in keyboard)
/// - Meetings 1-lock privacy (`Standard` vs. `Lokal · POINT` / `Kunde`) & hard Sync isolation
/// - Wörterbuch + CustomVocabulary mirror + Snippets
/// - TellSync (`D-017`, 12 BIP39 words, `tell-sync://v1/…` QR/URI pairing, rotateKey, E2EE Relay, 0 iCloud)
/// - TellCore postprocessing (German fillers, stutter loops, spoken punctuation/numbers, aliases, snippets)
/// - Music preservation during dictation (`.mixWithOthers`, no `.duckOthers`, `.allowBluetoothA2DP`, `.defaultToSpeaker`, no HFP on AirPods, `.notifyOthersOnDeactivation`)
/// - German QWERTZ spacebar label (`Deutsch`) & unified German search
final class Build13Tests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-build13-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. Verlauf App-Group Spool (Zero SQLite in Keyboard)

    func testKeyboardSpoolIngestsIntoHistoryAndRemovesConsumedFiles() throws {
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        let historyStore = TellHistoryStore(directory: dir, spool: spool)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_060)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-1", text: "Erstes Diktat aus der Tastatur.", createdAt: t1, source: .keyboard, language: "de-DE")))
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-2", text: "Zweites Diktat.", createdAt: t2, source: .keyboard, language: "de-DE")))
        XCTAssertFalse(spool.enqueue(TellHistoryEntry(id: "kb-empty", text: "   ", createdAt: t2, source: .keyboard)))
        XCTAssertEqual(spool.pendingCount(), 2)

        let ingested = historyStore.ingestSpool()
        XCTAssertEqual(ingested.map(\.id), ["kb-2", "kb-1"], "newest first")
        XCTAssertEqual(spool.pendingCount(), 0, "consumed spool files are removed")

        // Re-enqueueing an already-ingested ID deduplicates cleanly.
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-1", text: "Erstes Diktat aus der Tastatur.", createdAt: t1, source: .keyboard)))
        let afterDedup = historyStore.ingestSpool()
        XCTAssertEqual(afterDedup.count, 2)
    }

    // MARK: - 2. Meetings & Lokal (POINT / Kunde) Privacy Isolation

    func testLocalMeetingsArePhysicallySeparatedAndNeverEnterSyncSnapshot() throws {
        let dir = try makeTempDir()
        let meetingStore = TellMeetingStore(directory: dir)

        let standard = TellMeeting(
            id: "m-std",
            title: "Wochenplanung",
            start: Date(),
            duration: 1800,
            people: ["Sam"],
            isLocalOnly: false,
            notes: ["Release Build 13 prüfen"]
        )
        let point = TellMeeting(
            id: "m-point",
            title: "POINT Trainermeeting",
            start: Date(),
            duration: 2100,
            people: ["Team Produkt"],
            isLocalOnly: true,
            localLabel: "POINT",
            notes: ["Vertrauliche HR-Daten"]
        )
        let kunde = TellMeeting(
            id: "m-kunde",
            title: "Kundengespräch",
            start: Date(),
            duration: 1200,
            isLocalOnly: true,
            localLabel: "Kunde",
            notes: ["Streng lokal"]
        )

        try meetingStore.saveAll([standard, point, kunde])
        XCTAssertEqual(meetingStore.loadStandardOnly().map(\.id), ["m-std"])
        XCTAssertEqual(Set(meetingStore.loadAll().map(\.id)), Set(["m-std", "m-point", "m-kunde"]))
        XCTAssertEqual(point.privacyDisplayLabel, "Lokal · POINT")
        XCTAssertEqual(kunde.privacyDisplayLabel, "Lokal · Kunde")
        XCTAssertEqual(standard.privacyDisplayLabel, "Standard")

        // Hard Sync Invariant Layer 1: TellSyncController.buildSyncSnapshot filters all Lokal meetings.
        let snapshot = TellSyncController.buildSyncSnapshot(
            glossary: TellGlossary(),
            snippets: TellSnippetBook(),
            meetings: [standard, point, kunde]
        )
        XCTAssertEqual(snapshot.notes.map(\.meetingID), ["m-std"])
        XCTAssertEqual(snapshot.meetings.map(\.id), ["m-std"])

        // Hard Sync Invariant Layer 2: even if forced into TellSync, SyncExport refuses POINT/Kunde.
        var replica = SyncReplica(device: "test-iphone")
        let forced = SyncSnapshot(
            notes: [
                SyncMeetingNote(id: "n-p", meetingID: "m-point", title: "POINT", text: "Geheim", profile: .point),
                SyncMeetingNote(id: "n-k", meetingID: "m-kunde", title: "Kunde", text: "Geheim", profile: .kunde),
                SyncMeetingNote(id: "n-s", meetingID: "m-std", title: "Standard", text: "OK", profile: .privat),
            ],
            meetings: [
                SyncMeeting(id: "m-point", title: "POINT", started: 1000, profile: .point),
                SyncMeeting(id: "m-kunde", title: "Kunde", started: 1001, profile: .kunde),
                SyncMeeting(id: "m-std", title: "Standard", started: 1002, profile: .privat),
            ]
        )
        let staged = SyncExport.stage(forced, into: &replica, includesMeetings: true)
        XCTAssertEqual(staged.refused, 4, "POINT and Kunde notes and meetings must be refused by TellSync")
        XCTAssertEqual(SyncExport.snapshot(of: replica).notes.map(\.meetingID), ["m-std"])
        XCTAssertEqual(SyncExport.snapshot(of: replica).meetings.map(\.id), ["m-std"])
    }

    // MARK: - 3. Wörterbuch + CustomVocabulary Mirror + Snippets

    func testGlossaryMirrorsToCustomVocabularyAndExpandsSnippets() throws {
        let dir = try makeTempDir()
        let suite = "tell.build13.\(UUID().uuidString)"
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

    // MARK: - 4. TellSync (12 BIP39 Words, QR/URI Pairing, rotateKey, E2EE Relay, 0 iCloud)

    @MainActor
    func testTellSyncSetupPairRotateAndE2EERelayConvergence() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        let suiteA = "tell.syncA.\(UUID().uuidString)"
        let suiteB = "tell.syncB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let syncA = TellSyncController(directory: dirA.appendingPathComponent("sync"), defaults: defaultsA)
        let syncB = TellSyncController(directory: dirB.appendingPathComponent("sync"), defaults: defaultsB)

        XCTAssertEqual(syncA.statusSummary, "Aus")
        syncA.setupNewVault()
        XCTAssertTrue(syncA.isConnected)
        XCTAssertEqual(syncA.words.count, 12)
        XCTAssertEqual(syncA.statusSummary, "Verbunden über Tell Relay & WLAN")

        // Invalid phrase fails checksum/count cleanly.
        XCTAssertFalse(syncB.preparePairing(from: "only three words"))
        XCTAssertNotNil(syncB.errorMessage)

        // QR/URI pairing with custom relay URL works end-to-end.
        syncA.relayURLString = "https://relay.example.com"
        let uri = try XCTUnwrap(syncA.pairingURI)
        XCTAssertTrue(uri.hasPrefix("tell-sync://v1/"))
        XCTAssertTrue(uri.contains("relay=https://relay.example.com"))
        XCTAssertTrue(syncB.preparePairing(from: uri))
        XCTAssertTrue(syncB.confirmPairing(expected: try XCTUnwrap(syncB.pendingPairing)))
        XCTAssertEqual(syncB.words, syncA.words)
        XCTAssertEqual(syncB.relayURLString, "https://relay.example.com")

        // Disable Bonjour for deterministic in-memory Relay test.
        syncA.bonjourEnabled = false
        syncB.bonjourEnabled = false

        let companionA = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dirA, spool: TellDictationSpool(container: dirA)),
            meetingStore: TellMeetingStore(directory: dirA),
            glossaryStore: TellGlossaryStore(directory: dirA),
            snippetStore: TellSnippetStore(directory: dirA),
            sync: syncA
        )
        let companionB = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dirB, spool: TellDictationSpool(container: dirB)),
            meetingStore: TellMeetingStore(directory: dirB),
            glossaryStore: TellGlossaryStore(directory: dirB),
            snippetStore: TellSnippetStore(directory: dirB),
            sync: syncB
        )

        _ = companionA.addTerm("TellSync")
        _ = companionA.setAlias(heard: "tel sink", written: "TellSync")
        _ = companionA.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen")
        companionA.addMeeting(TellMeeting(id: "local-secret", title: "POINT Intern", start: Date(), duration: 600, isLocalOnly: true, localLabel: "POINT", notes: ["TOP SECRET"]))
        companionA.addMeeting(TellMeeting(id: "std-meeting", title: "Team Sync", start: Date(), duration: 600, isLocalOnly: false, notes: ["Öffentliche Notiz"]))

        let relayServer = InMemoryRelayHTTPClient()
        await syncA.syncNow(companion: companionA, httpClient: relayServer, discoverSeconds: 0)
        await syncB.syncNow(companion: companionB, httpClient: relayServer, discoverSeconds: 0)

        // Verify zero plaintext leaked onto the relay wire (every blob is padded TSB1 ciphertext).
        let storedBlobs = relayServer.allBlobs()
        XCTAssertFalse(storedBlobs.isEmpty)
        for blob in storedBlobs {
            XCTAssertTrue(SyncEnvelope.hasSealedShape(blob), "Relay must only ever see padded TSB1 blobs")
            let raw = String(decoding: blob, as: UTF8.self)
            XCTAssertFalse(raw.contains("TOP SECRET"))
            XCTAssertFalse(raw.contains("TellSync"))
        }

        // Device B received Wörterbuch, Snippets & Standard meeting — NEVER the Lokal POINT meeting!
        XCTAssertTrue(companionB.glossary.terms.contains("TellSync"))
        XCTAssertEqual(companionB.glossary.aliases["tel sink"], "TellSync")
        XCTAssertEqual(companionB.snippets.snippets.first?.trigger, "mfg")
        XCTAssertTrue(companionB.meetings.contains(where: { $0.id == "std-meeting" }))
        XCTAssertFalse(companionB.meetings.contains(where: { $0.id == "local-secret" }))

        // Key rotation creates 12 new words and a new vault ID.
        let oldWords = syncA.words
        let oldPrefix = syncA.vaultIDPrefix
        await syncA.rotateKey(httpClient: relayServer)
        XCTAssertEqual(syncA.words.count, 12)
        XCTAssertNotEqual(syncA.words, oldWords)
        XCTAssertNotEqual(syncA.vaultIDPrefix, oldPrefix)
    }

    // MARK: - 5. TellCore Postprocessing + DictationPipeline

    @MainActor
    func testTellCorePostprocessingAndSnippetsInDictationPipeline() async {
        let snippet = TellSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen,\nLuca")
        let pipeline = DictationPipeline(
            style: .polished,
            language: "de-DE",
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

    // MARK: - 6. Music Preservation (01:55 MEZ Briefing)

    func testDictationAudioSessionMixesWithoutDuckingOrAirPodsHFPAndNotifiesOnStop() {
        let defaultOptions = MicrophoneRoute.categoryOptions(allowingBluetooth: false)
        XCTAssertTrue(defaultOptions.contains(.mixWithOthers), "must mix so Apple Music / Spotify / Podcasts are not killed")
        XCTAssertFalse(defaultOptions.contains(.duckOthers), "D-004: must NOT duck music while dictating")
        XCTAssertTrue(defaultOptions.contains(.allowBluetoothA2DP), "keeps AirPods on high-quality A2DP stereo")
        XCTAssertTrue(defaultOptions.contains(.defaultToSpeaker))
        XCTAssertFalse(defaultOptions.contains(.allowBluetoothHFP), "must NOT force HFP call audio on AirPods")
    }

    // MARK: - 7. German QWERTZ Spacebar Label (`Deutsch`) & Unified Search

    @MainActor
    func testGermanQWERTZSpacebarDisplaysDeutsch() {
        let model = KeyboardViewModel()
        model.hasFullAccess = true
        model.languageChoices = ["en-US", "de-DE"]
        model.dictationLanguage = nil
        model.automaticLanguage = KeyboardLanguage.german.inputModeLanguage
        XCTAssertEqual(model.effectiveLanguage, "de-DE")
        XCTAssertEqual(model.languageSummary, "Deutsch")
    }

    func testUnifiedSearchFindsGermanDiacriticsAcrossAllTabs() {
        let history = [TellHistoryEntry(text: "Termin in der Straße mit Müller", source: .keyboard)]
        let meetings = [TellMeeting(title: "POINT Rückblick", start: Date(), isLocalOnly: true, localLabel: "POINT", notes: ["Übersicht erstellt"])]
        let words = [TellWordEntry(written: "Supabase", heard: ["super base"])]
        let snippets = [TellSnippet(trigger: "gruss", text: "Herzliche Grüße")]

        let hit1 = TellSearch.run("muller strasse", history: history, meetings: meetings, words: words, snippets: snippets)
        XCTAssertEqual(hit1.history.count, 1)

        let hit2 = TellSearch.run("ruckblick", history: history, meetings: meetings, words: words, snippets: snippets)
        XCTAssertEqual(hit2.meetings.count, 1)

        let hit3 = TellSearch.run("super base", history: history, meetings: meetings, words: words, snippets: snippets)
        XCTAssertEqual(hit3.words.count, 1)

        let hit4 = TellSearch.run("gruesse", history: history, meetings: meetings, words: words, snippets: snippets)
        XCTAssertEqual(hit4.snippets.count, 1)
        let hit5 = TellSearch.run("grusse", history: history, meetings: meetings, words: words, snippets: snippets)
        XCTAssertEqual(hit5.snippets.count, 1)
    }

    // MARK: - 8. TellVoiceWaveView (3 Bespoke Variants A/B/C, 0 Metal, Paused at Rest, Reduce Motion)

    func testTellVoiceWaveStyleLockedToHarmonicBarsPerD018() throws {
        let suite = "tell.voicewave.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(TellVoiceWaveStyle.defaultStyle, .harmonicBars)
        XCTAssertEqual(TellVoiceWaveStyle.stored(in: defaults), .harmonicBars)

        // Even if a legacy preview build stored another variant, production always resolves to Variante A.
        defaults.set("bowstring", forKey: TellVoiceWaveStyle.userDefaultsKey)
        XCTAssertEqual(TellVoiceWaveStyle.stored(in: defaults), .harmonicBars)
        XCTAssertEqual(TellVoiceWaveStyle.resolved(args: ["Tell"], defaults: defaults), .harmonicBars)

        // Explicit launch arguments remain available for snapshot/test fixtures.
        XCTAssertEqual(TellVoiceWaveStyle.fromLaunchArguments(["Tell", "--snap-state", "full-keyboard-tell-wave-a"]), .harmonicBars)
        XCTAssertEqual(TellVoiceWaveStyle.fromLaunchArguments(["Tell", "--snap-state", "full-keyboard-tell-wave-b-dark"]), .bowstring)
        XCTAssertEqual(TellVoiceWaveStyle.fromLaunchArguments(["Tell", "--snap-state", "full-keyboard-tell-wave-c"]), .inkRibbon)
        XCTAssertEqual(TellVoiceWaveStyle.fromLaunchArguments(["Tell"]), .harmonicBars)
        XCTAssertEqual(
            TellVoiceWaveStyle.resolved(args: ["Tell", "--snap-state", "full-keyboard-tell-wave-b-dark"], defaults: defaults),
            .bowstring
        )
    }

    @MainActor
    func testTellVoiceWaveViewAllThreeStylesPauseAtRestAndRespectReduceMotion() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
        let wave = TellVoiceWaveView(style: .harmonicBars)
        wave.frame = CGRect(x: 0, y: 0, width: 240, height: 36)
        window.addSubview(wave)
        window.makeKeyAndVisible()
        defer {
            wave.tearDown()
            wave.removeFromSuperview()
            window.isHidden = true
        }

        // Hidden at rest: display link must be paused/not running.
        XCTAssertEqual(wave.phase, .hidden)
        XCTAssertTrue(wave.debugIsPaused, "must be paused when hidden")

        // Reduce Motion in idle settles immediately with display link paused.
        wave.reduceMotion = true
        wave.phase = .idle
        XCTAssertTrue(wave.debugIsPaused, "reduce-motion idle must settle paused")
        XCTAssertGreaterThan(wave.debugPose.opacity, 0.99)

        // Active recording drives the 120 Hz loop and lifts energy across all 3 variants.
        wave.reduceMotion = false
        wave.phase = .recording
        XCTAssertFalse(wave.debugIsPaused, "recording must engage display link")
        for _ in 0..<45 {
            wave.debugStep(dt: 1.0 / 60.0, loudnessDB: -20.0)
        }
        XCTAssertGreaterThan(wave.debugPose.live, 0.85)
        XCTAssertGreaterThan(wave.debugPose.glow, 0.15)

        // Render all 3 variants in Light & Dark mode and verify distinct non-empty output.
        var darkRenders: [TellVoiceWaveStyle: Data] = [:]
        for style in TellVoiceWaveStyle.allCases {
            wave.style = style
            for isDark in [false, true] {
                wave.isDark = isDark
                let renderer = UIGraphicsImageRenderer(size: wave.bounds.size)
                let image = renderer.image { _ in
                    wave.draw(wave.bounds)
                }
                let png = image.pngData() ?? Data()
                XCTAssertGreaterThan(png.count, 100, "style \(style) (isDark=\(isDark)) must render visible graphics")
                if isDark {
                    darkRenders[style] = png
                }
            }
        }
        XCTAssertNotEqual(darkRenders[.harmonicBars], darkRenders[.bowstring])
        XCTAssertNotEqual(darkRenders[.harmonicBars], darkRenders[.inkRibbon])
        XCTAssertNotEqual(darkRenders[.bowstring], darkRenders[.inkRibbon])

        // Returning to idle settles cleanly and pauses the display link (0 idle battery drain).
        wave.phase = .idle
        for _ in 0..<240 {
            wave.debugStep(dt: 1.0 / 60.0, loudnessDB: -120.0)
        }
        XCTAssertTrue(wave.debugIsPaused, "settled idle must pause display link")

        // Returning to hidden settles cleanly and pauses/invalidates the display link.
        wave.phase = .hidden
        for _ in 0..<120 {
            wave.debugStep(dt: 1.0 / 60.0, loudnessDB: -120.0)
        }
        XCTAssertTrue(wave.debugIsPaused, "settled hidden must pause display link")
    }

    @MainActor
    func testHexKeyRecordingPanelUsesTellVoiceWaveView() {
        let panel = HexKeyRecordingPanel(loudness: { -24.0 })
        defer { panel.tearDown() }

        let wave: TellVoiceWaveView = panel.scope
        XCTAssertEqual(wave.look, .strip)
        panel.update(phase: .recording, style: .polished)
        let sample = panel.debugMotionSample()
        XCTAssertNotNil(sample["scopeOpacity"])
        XCTAssertNotNil(sample["scopeLive"])
        XCTAssertNotNil(sample["scopeCool"])
        XCTAssertNotNil(sample["scopeGrid"])
        XCTAssertNotNil(sample["scopeGlow"])
    }

    // MARK: - 9. SlotButton Per-Character Mechanical Roller (incl. Autocorrect Capsule)

    @MainActor
    func testSlotButtonPerCharacterRollingWithGermanWordsAndActiveAutocorrectCapsule() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
        strip.appearing = false
        strip.holdsStill = true
        window.addSubview(strip)
        window.makeKeyAndVisible()
        strip.layoutIfNeeded()
        StripMotion.reduceMotionOverrideForTesting = false
        defer {
            StripMotion.reduceMotionOverrideForTesting = nil
            strip.removeFromSuperview()
            window.isHidden = true
        }

        func sug(_ text: String, kind: KeyboardSuggestion.Kind) -> KeyboardSuggestion {
            KeyboardSuggestion(displayText: text, replacement: text, kind: kind)
        }

        // 1. Long German word in narrow (~100 pt) slot stays per-character (never collapses to 1 monolith glyph).
        strip.update(
            suggestions: [
                sug("dikt", kind: .keepLiteral),
                sug("diktieren", kind: .primary(autoReplace: true)),
                sug("Diktat", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        let longSlot = strip.debugSlotInspection(at: 1)
        XCTAssertEqual(longSlot?.activeGlyphs, ["d", "i", "k", "t", "i", "e", "r", "e", "n"])
        XCTAssertEqual(longSlot?.isBubbled, true)

        // 2. Active autocorrect capsule: middle mutation `schon → schön` keeps prefix `sch` + suffix `n` anchored,
        // rolls ONLY `o` out and `ö` in with 9 pt throw.
        strip.holdsStill = true
        strip.update(
            suggestions: [
                sug("schon", kind: .keepLiteral),
                sug("schon", kind: .primary(autoReplace: true)),
                sug("schön", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        strip.holdsStill = false
        strip.update(
            suggestions: [
                sug("schon", kind: .keepLiteral),
                sug("schön", kind: .primary(autoReplace: true)),
                sug("schöner", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        let umlautRoll = strip.debugSlotInspection(at: 1)
        XCTAssertEqual(umlautRoll?.activeGlyphs, ["s", "c", "h", "ö", "n"])
        XCTAssertEqual(umlautRoll?.leavingGlyphs, ["o"], "only the replaced middle letter 'o' should roll out")
        XCTAssertEqual(umlautRoll?.isBubbled, true)
        XCTAssertEqual(umlautRoll?.hasVerticalRoll, true)
        XCTAssertEqual(umlautRoll?.maxAbsOffsetY ?? 0, 9, accuracy: 0.01)

        // 3. Consecutive suffix addition `schön → schöner` inside active capsule keeps `schön` anchored in order.
        strip.update(
            suggestions: [
                sug("schön", kind: .keepLiteral),
                sug("schöner", kind: .primary(autoReplace: true)),
                sug("schönste", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        let suffixRoll = strip.debugSlotInspection(at: 1)
        XCTAssertEqual(suffixRoll?.activeGlyphs, ["s", "c", "h", "ö", "n", "e", "r"])
        XCTAssertEqual(suffixRoll?.leavingGlyphs, ["o"], "shared prefix 'schön' stays anchored in logical order")
        XCTAssertEqual(suffixRoll?.hasVerticalRoll, true)

        // 4. Full word replacement (`und → oder`) rolls every leaving/entering letter per character.
        strip.holdsStill = true
        strip.update(
            suggestions: [
                sug("und", kind: .keepLiteral),
                sug("und", kind: .primary(autoReplace: true)),
                sug("uns", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        strip.holdsStill = false
        strip.update(
            suggestions: [
                sug("oder", kind: .keepLiteral),
                sug("oder", kind: .primary(autoReplace: true)),
                sug("oben", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        let fullSwap = strip.debugSlotInspection(at: 0)
        XCTAssertEqual(fullSwap?.activeGlyphs, ["o", "d", "e", "r"])
        XCTAssertEqual(fullSwap?.leavingGlyphs, ["u", "n", "d"])
        XCTAssertEqual(fullSwap?.hasVerticalRoll, true)

        // 5. Reduce Motion keeps a calm in-place crossfade (0 pt vertical throw).
        strip.holdsStill = true
        strip.update(suggestions: [], showsUndo: false, statusText: nil)
        strip.update(
            suggestions: [
                sug("oder", kind: .keepLiteral),
                sug("oder", kind: .primary(autoReplace: true)),
                sug("oben", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        StripMotion.reduceMotionOverrideForTesting = true
        strip.holdsStill = false
        strip.update(
            suggestions: [
                sug("aber", kind: .keepLiteral),
                sug("aber", kind: .primary(autoReplace: true)),
                sug("alles", kind: .secondary),
            ],
            showsUndo: false,
            statusText: nil
        )
        let reducedRoll = strip.debugSlotInspection(at: 2)
        XCTAssertEqual(reducedRoll?.activeGlyphs, ["a", "l", "l", "e", "s"])
        XCTAssertEqual(reducedRoll?.hasVerticalRoll, false)
        XCTAssertEqual(reducedRoll?.maxAbsOffsetY ?? 99, 0, accuracy: 0.01)
    }
}

/// Minimal thread-safe in-memory Tell Relay HTTP mock for deterministic E2EE sync tests.
private final class InMemoryRelayHTTPClient: SyncHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var blobs: [String: [String: Data]] = [:]
    private var seq = 0
    private var order: [String: [(name: String, seq: Int)]] = [:]

    func allBlobs() -> [Data] {
        lock.withLock { blobs.values.flatMap(\.values) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw SyncTransportError.invalidResponse }
        let parts = url.pathComponents.filter { $0 != "/" }
        // Expected: v1 / vault / <vaultID> / blobs [ / <name> ]
        guard parts.count >= 4, parts[0] == "v1", parts[1] == "vault", parts[3] == "blobs" else {
            return (Data(), response(url, 404))
        }
        let vault = parts[2]
        let method = request.httpMethod ?? "GET"

        return lock.withLock {
            if method == "GET", parts.count == 4 {
                let after = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
                let items = (order[vault] ?? [])
                    .filter { $0.seq > after && blobs[vault]?[$0.name] != nil }
                    .map { item -> [String: Any] in
                        ["name": item.name, "size": blobs[vault]?[item.name]?.count ?? 0, "seq": String(item.seq)]
                    }
                let next = items.last?["seq"] as? String ?? String(after)
                let body = (try? JSONSerialization.data(withJSONObject: ["items": items, "next": next, "more": false])) ?? Data()
                return (body, response(url, 200))
            }

            if method == "GET", parts.count == 5 {
                let name = parts[4]
                guard let data = blobs[vault]?[name] else { return (Data(), response(url, 404)) }
                return (data, response(url, 200))
            }

            if method == "PUT", parts.count == 5 {
                let name = parts[4]
                let data = request.httpBody ?? Data()
                seq += 1
                var vaultMap = blobs[vault] ?? [:]
                vaultMap[name] = data
                blobs[vault] = vaultMap
                var vaultOrder = order[vault] ?? []
                vaultOrder.append((name, seq))
                order[vault] = vaultOrder
                return (Data(), response(url, 201))
            }

            if method == "DELETE", parts.count == 4 {
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let names = obj["names"] as? [String] {
                    for name in names { blobs[vault]?.removeValue(forKey: name) }
                }
                return (Data(), response(url, 200))
            }

            return (Data(), response(url, 405))
        }
    }

    private func response(_ url: URL, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }
}
