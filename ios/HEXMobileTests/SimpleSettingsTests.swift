import XCTest
@testable import Tell

/// The settings are six rows and Erweitert: Tell decides the rest, and whoever set something
/// differently before keeps that and can still change it.
@MainActor
final class SimpleSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "hex.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testOnlyWhatSomeoneChangedShowsUnderAdvanced() {
        XCTAssertEqual(ChangedSetting.changed(defaults: defaults), [], "nothing for a new install")
        for setting in ChangedSetting.allCases {
            setting.set(!setting.standard, defaults: defaults)
            XCTAssertEqual(setting.isOn(defaults: defaults), !setting.standard, "\(setting) keeps its value")
            XCTAssertEqual(ChangedSetting.changed(defaults: defaults), [setting], "only \(setting) shows")
            setting.set(setting.standard, defaults: defaults)
            XCTAssertEqual(ChangedSetting.changed(defaults: defaults), [], "\(setting) back to what Tell does")
        }
    }

    func testTheDictationBarHidesWhatOnlyTheFullKeyboardHas() {
        ChangedSetting.swipeTyping.set(false, defaults: defaults)
        ChangedSetting.numbers.set(false, defaults: defaults)
        FullKeyboardSettings(defaults: defaults).isEnabled = false
        XCTAssertEqual(ChangedSetting.changed(defaults: defaults), [.numbers])
    }

    /// Lucas' Build-37 requirement: the strength row is always visible once Haptics is on,
    /// including a fresh install whose default is Light (previously hidden until changed).
    @MainActor
    func testHapticStrengthIsAlwaysOfferedOnceHapticsAreOn() {
        XCTAssertTrue(AdvancedSettingsPage.showsHapticStrength(hapticsOn: true))
        XCTAssertFalse(AdvancedSettingsPage.showsHapticStrength(hapticsOn: false))
        let keyboard = FullKeyboardSettings(defaults: defaults)
        XCTAssertTrue(keyboard.haptics, "Haptics default is on")
        XCTAssertEqual(keyboard.hapticStrength, .light, "fresh install default is Light")
        XCTAssertTrue(AdvancedSettingsPage.showsHapticStrength(hapticsOn: keyboard.haptics))
    }

    private enum LivePreviewStep: CaseIterable {
        case switchOn, switchOff, oldBuildTypingOn, oldBuildTypingOff, fullKeyboard, dictationBar, reopen
    }

    /// Live preview across the old "into field" switch and the keyboard choice: looking never
    /// rewrites an old choice, the switch ends it, and the dictation bar only hides the row.
    func testLivePreviewSurvivesMigrationAndModeSwitchesMBT() {
        XCTAssertFalse(LiveDictationSettings(defaults: defaults).showsPreview, "off for a new install")
        for index in 0..<64 {
            let seed = XorShift64.seed(base: 0x11FE, index: index)
            var random = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "live-preview", seed: seed)
            defaults.removePersistentDomain(forName: suite)
            var preview: Bool?, typing: Bool?
            var full = FullKeyboardSettings(defaults: defaults).isEnabled
            for _ in 0..<24 {
                let step = random.pick(LivePreviewStep.allCases)
                trace.record("\(step)")
                let settings = LiveDictationSettings(defaults: defaults)
                switch step {
                case .switchOn: settings.showsPreview = true; preview = true; typing = nil
                case .switchOff: settings.showsPreview = false; preview = false; typing = nil
                case .oldBuildTypingOn: defaults.set(true, forKey: LiveDictationSettings.typingKey); typing = true
                case .oldBuildTypingOff: defaults.set(false, forKey: LiveDictationSettings.typingKey); typing = false
                case .fullKeyboard: FullKeyboardSettings(defaults: defaults).isEnabled = true; full = true
                case .dictationBar: FullKeyboardSettings(defaults: defaults).isEnabled = false; full = false
                case .reopen: break
                }
                XCTAssertEqual(LiveDictationSettings(defaults: defaults).showsPreview, preview == true || typing == true, trace.failure("the choice"))
                XCTAssertEqual(defaults.object(forKey: LiveDictationSettings.previewKey) as? Bool, preview, trace.failure("preview untouched by looking"))
                XCTAssertEqual(defaults.object(forKey: LiveDictationSettings.typingKey) as? Bool, typing, trace.failure("old switch untouched by looking"))
                let row = TellSettingsSheet.offersLivePreview(fullKeyboard: FullKeyboardSettings(defaults: defaults).isEnabled)
                if #available(iOS 26.0, *) {
                    XCTAssertEqual(row, full, trace.failure("row only with the full keyboard"))
                } else {
                    XCTAssertFalse(row, trace.failure("no row before iOS 26"))
                }
            }
        }
    }

    private nonisolated static func stored(in suite: String) -> CleanupTaggerSettings {
        CleanupTaggerSettings(defaults: UserDefaults(suiteName: suite)!)
    }

    /// Polished drops ums whatever the old switch says; Casual and Notes still follow it.
    func testPolishedAlwaysCleansUp() async {
        let settings = CleanupTaggerSettings(defaults: defaults)
        for on in [true, false] {
            settings.isEnabled = on
            XCTAssertTrue(settings.cleans(.polished))
            XCTAssertEqual(settings.cleans(.casual), on)
            XCTAssertEqual(settings.cleans(.notes), on)
            XCTAssertFalse(settings.cleans(.verbatim))
        }
        let spoken = "Wir treffen uns ähm morgen um neun."
        let polished = await CleanupTagger.cleanIfEnabled(spoken, style: .polished, language: "de-DE", settings: Self.stored(in: suite))
        XCTAssertEqual(polished, "Wir treffen uns morgen um neun.")
        let casual = await CleanupTagger.cleanIfEnabled(spoken, style: .casual, language: "de-DE", settings: Self.stored(in: suite))
        XCTAssertEqual(casual, spoken)
    }

    func testInstantStartPicksItsDurationAndKeepsAnOlderChoice() {
        let bridge = KeyboardBridge(defaults: defaults)
        XCTAssertEqual(bridge.warmDuration, .off)
        XCTAssertEqual(bridge.instantStartDuration, .fifteenMinutes, "Tell's choice")

        // Picked in an older version, then switched off and on again.
        defaults.set("focus", forKey: "settings.warmDuration")
        XCTAssertEqual(bridge.instantStartDuration, .focus)
        bridge.warmDuration = .off
        bridge.warmDuration = .off
        XCTAssertEqual(bridge.instantStartDuration, .focus)
        bridge.warmDuration = .fifteenMinutes
        bridge.warmDuration = .off
        XCTAssertEqual(bridge.instantStartDuration, .fifteenMinutes)
    }

    func testCohereIsOfferedOnceAndOnlyWhereTheKeyboardCanRunIt() {
        func offered(_ memory: UInt64 = 8_000_000_000) -> Bool { CohereOffer.isOffered(defaults: defaults, physicalMemory: memory) }
        XCTAssertFalse(offered(), "the keyboard hasn't opened yet: its limit is unknown")
        KeyboardParakeetSettings(defaults: defaults).recordKeyboardLimit(77 * KeyboardParakeetBudget.megabyte)
        XCTAssertFalse(offered(), "the keyboard would keep Apple's speech recognition")
        KeyboardParakeetSettings(defaults: defaults).recordKeyboardLimit(177 * KeyboardParakeetBudget.megabyte)
        XCTAssertTrue(offered())
        XCTAssertFalse(offered(4_000_000_000), "an iPhone 13")

        let cohere = CohereNanoSettings(defaults: defaults)
        XCTAssertFalse(cohere.isEnabled, "Apple until the tap")
        cohere.isEnabled = true
        XCTAssertFalse(offered())
        cohere.isEnabled = false
        CohereOffer.answer(defaults: defaults)
        XCTAssertFalse(offered(), "never twice")
    }

    func testParakeetKeyboardResetRotatesOnToggleAndTryAgain() {
        let settings = KeyboardParakeetSettings(defaults: defaults)
        let initial = settings.keyboardReset
        settings.purgesCompiled = true
        let afterTryAgain = settings.keyboardReset
        XCTAssertNotEqual(afterTryAgain, initial, "Try again resets the keyboard's Parakeet load guard")
        settings.purgesCompiled = false
        XCTAssertEqual(settings.keyboardReset, afterTryAgain, "clearing the flag keeps the reset")

        settings.isEnabled = true
        let afterOn = settings.keyboardReset
        XCTAssertNotEqual(afterOn, afterTryAgain, "turning Parakeet on resets the guard")
        settings.isEnabled = true
        XCTAssertEqual(settings.keyboardReset, afterOn, "an unchanged toggle does not rotate")
        settings.isEnabled = false
        XCTAssertNotEqual(settings.keyboardReset, afterOn, "turning it off resets the guard too")
    }

    func testOneOfflineModelForEveryOldCombination() {
        XCTAssertEqual(OfflineSpeechModel.current(cohere: false, denglisch: false), .apple)
        XCTAssertEqual(OfflineSpeechModel.current(cohere: false, denglisch: true), .denglisch)
        XCTAssertEqual(OfflineSpeechModel.current(cohere: true, denglisch: false), .cohere)
        XCTAssertEqual(OfflineSpeechModel.current(cohere: true, denglisch: true), .cohere)
    }

    /// The best choice keeps the multilingual fallback on; only the ticked row shows a status.
    func testOnlyTheChoiceInUseShowsItsStatus() {
        XCTAssertEqual(OfflineSpeechModel.current(cohere: true, denglisch: true), .cohere)
        XCTAssertFalse(OfflineSpeechModel.showsMultilingualStatus(cohere: true, denglisch: true), "only the fallback")
        XCTAssertFalse(OfflineSpeechModel.showsMultilingualStatus(cohere: true, denglisch: false))
        XCTAssertFalse(OfflineSpeechModel.showsMultilingualStatus(cohere: false, denglisch: false))
        XCTAssertTrue(OfflineSpeechModel.showsMultilingualStatus(cohere: false, denglisch: true))
    }

    /// „Mehrere zugleich: Wähle …“ under Sprachen: only while Apple recognizes one language at a time.
    func testTheSeveralLanguagesHintShowsOnlyWithApple() {
        let shows = LanguagesSettingsPage.showsSeveralLanguagesHint
        XCTAssertTrue(shows(false, false, true))
        XCTAssertFalse(shows(false, true, true), "Mixed languages already takes several")
        XCTAssertFalse(shows(true, false, true), "Best accuracy is on")
        XCTAssertFalse(shows(true, true, true))
        XCTAssertFalse(shows(false, false, false), "an iPhone 13 can't choose it")
    }

    /// Mixed languages tapped, then Best accuracy: the 632 MB download must not go on unseen.
    func testChoosingTheBestModelKeepsOnlyADownloadedMultilingualFallback() {
        let keeps = OfflineSpeechModel.keepsMultilingualFallbackWhenChoosingCohere
        XCTAssertFalse(keeps(true, false), "still downloading: off, so the download stops")
        XCTAssertTrue(keeps(true, true), "on the iPhone: stays as the fallback")
        XCTAssertFalse(keeps(false, true), "off stays off, even with its files on the iPhone")
        XCTAssertFalse(keeps(false, false))
    }

    /// Turning Multilingual off after Cohere is on drops Cohere's load: off always comes first.
    func testSwitchingTheOfflineModelTurnsOffBeforeOn() {
        func steps(
            to choice: OfflineSpeechModel, cohere: Bool, multilingual: Bool, downloaded: Bool
        ) -> [OfflineSpeechModel.ToggleStep] {
            OfflineSpeechModel.switchSteps(
                to: choice,
                currentCohere: cohere,
                currentMultilingual: multilingual,
                isMultilingualDownloaded: downloaded
            )
        }
        XCTAssertEqual(
            steps(to: .cohere, cohere: false, multilingual: true, downloaded: false),
            [.setMultilingual(false), .setCohere(true)],
            "still downloading: stops before the best one loads"
        )
        XCTAssertEqual(
            steps(to: .cohere, cohere: false, multilingual: true, downloaded: true),
            [.setCohere(true)],
            "on the iPhone: the fallback stays untouched"
        )
        XCTAssertEqual(
            steps(to: .denglisch, cohere: true, multilingual: false, downloaded: false),
            [.setCohere(false), .setMultilingual(true)]
        )
        XCTAssertEqual(
            steps(to: .apple, cohere: true, multilingual: true, downloaded: true),
            [.setCohere(false), .setMultilingual(false)]
        )
        XCTAssertEqual(
            steps(to: .cohere, cohere: true, multilingual: true, downloaded: true),
            [],
            "the choice in use tapped again changes nothing"
        )
    }

    func testAnIPhoneWithoutTheMemorySaysWhyThereIsNoChoice() {
        let small = OfflineSpeechModel.availableModels(fitsLargeOffline: false, cohere: false, denglisch: false)
        XCTAssertEqual(small, [.apple], "an iPhone 13")
        XCTAssertTrue(OfflineSpeechModel.showsSingleOptionNote(small))

        let large = OfflineSpeechModel.availableModels(fitsLargeOffline: true, cohere: false, denglisch: false)
        XCTAssertEqual(large, [.cohere, .denglisch, .apple], "8 GB")
        XCTAssertFalse(OfflineSpeechModel.showsSingleOptionNote(large))

        // One already on stays, so it can still be turned off.
        let kept: [(cohere: Bool, denglisch: Bool, expected: [OfflineSpeechModel])] = [
            (true, false, [.cohere, .apple]),
            (false, true, [.denglisch, .apple]),
        ]
        for (cohere, denglisch, expected) in kept {
            let models = OfflineSpeechModel.availableModels(fitsLargeOffline: false, cohere: cohere, denglisch: denglisch)
            XCTAssertEqual(models, expected)
            XCTAssertFalse(OfflineSpeechModel.showsSingleOptionNote(models))
        }
    }

    /// What Erweitert › Spracherkennung says, in both languages, whatever language the test runs in.
    func testSpeechRecognitionTextsArePlainInEnglishAndGerman() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("HEXMobile/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])

        var shown = [OfflineSpeechModel.singleOptionNote]
        for model in OfflineSpeechModel.allCases { shown += [model.label, model.detail] }
        for choice in SpeechModelChoice.allCases where choice != .english { shown += [choice.label, choice.detail] }

        let sizes = [CohereNanoDownload.downloadSize, ParakeetUltraTranscriber.downloadSize]
        let forbidden = ["denglisch", "parakeet", "cohere", "hex", "debug", "lab", "model", "\u{2014}", "\u{2013}", " -- "]
        let keys = [
            "Best accuracy (Recommended)",
            "German, English and 12 more languages offline (%@).",
            "Mixed languages",
            "Mix German and English. 25 languages offline (%@).",
            "Apple (ready now)",
            "No download. Less accurate with technical terms.",
            "Ready right away with no download. Higher-accuracy offline recognition needs an iPhone with at least 8 GB of memory.",
            "For multiple languages, choose Advanced › Speech recognition › Best accuracy.",
        ]
        var catalogTexts: Set<String> = []
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "missing: \(key)")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
            for language in ["en", "de"] {
                let localization = try XCTUnwrap(localizations[language] as? [String: Any], "\(language) missing: \(key)")
                let unit = try XCTUnwrap(localization["stringUnit"] as? [String: Any])
                let text = try XCTUnwrap(unit["value"] as? String)
                XCTAssertEqual(text.contains("%@"), key.contains("%@"), "\(language) loses the size: \(text)")
                for word in forbidden {
                    XCTAssertFalse(text.lowercased().contains(word), "\(language) shows \(word): \(text)")
                }
                catalogTexts.insert(text)
                for size in sizes { catalogTexts.insert(text.replacingOccurrences(of: "%@", with: size)) }
            }
        }
        // Sprachen sends people to this choice: by the name it has there.
        for (language, name) in [("en", "Best accuracy"), ("de", "Beste Genauigkeit")] {
            for key in [keys[0], keys[keys.count - 1]] {
                let entry = strings[key] as? [String: Any]
                let texts = entry?["localizations"] as? [String: [String: [String: String]]]
                let text = try XCTUnwrap(texts?[language]?["stringUnit"]?["value"])
                XCTAssertTrue(text.contains(name), "\(language) names another choice: \(text)")
            }
        }
        // The checked texts are the ones on screen.
        for text in shown {
            XCTAssertTrue(catalogTexts.contains(text), "not checked: \(text)")
        }
    }

    /// Release settings speak plain user language: no internal model names or developer terms.
    func testSpeechModelOptionLabelsAvoidDeveloperJargon() {
        let forbidden = ["denglisch", "parakeet", "cohere", "hex", "debug", "lab"]
        for model in OfflineSpeechModel.allCases {
            let visible = "\(model.label) \(model.detail)".lowercased()
            for word in forbidden {
                XCTAssertFalse(visible.contains(word), "OfflineSpeechModel.\(model) shows \(word): \(visible)")
            }
            // Erweitert › Spracherkennung names the choice, not the machinery behind it.
            XCTAssertFalse(visible.contains("model"), "OfflineSpeechModel.\(model) says model: \(visible)")
        }
        for choice in SpeechModelChoice.allCases {
            let visible = "\(choice.label) \(choice.detail)".lowercased()
            for word in forbidden {
                XCTAssertFalse(visible.contains(word), "SpeechModelChoice.\(choice) shows \(word): \(visible)")
            }
        }
        let modelErrors: [CohereNanoTranscriber.TranscriberError] = [
            .notDownloaded, .notEnoughMemory, .emptyTranscript, .truncated,
        ]
        for error in modelErrors {
            let visible = (error.errorDescription ?? "").lowercased()
            for word in forbidden {
                XCTAssertFalse(visible.contains(word), "TranscriberError.\(error) shows \(word): \(visible)")
            }
        }
        let setAside = CohereNanoTranscriber.setAsideMessage.lowercased()
        for word in forbidden {
            XCTAssertFalse(setAside.contains(word), "setAsideMessage shows \(word): \(setAside)")
        }
    }

    /// Typing logs are developer tools: hidden behind #if DEBUG, and release strings stay free
    /// of internal names and developer wording.
    func testReleaseSettingsHideDeveloperJargonAndTypingLogs() throws {
        let mobile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("HEXMobile")
        let files = [
            "Settings/AdvancedSettingsPage.swift",
            "Settings/TypingDataSection.swift",
            "Settings/SpeechModelChoiceRow.swift",
            "SettingsComponents.swift",
            "Tell/TellSettingsSheet.swift",
            "CohereNanoDownload.swift",
        ]
        let forbidden = ["denglisch", "parakeet", "cohere", "tipp-protokoll", "typing logs", "debug", "lab"]
        for file in files {
            let source = try String(contentsOf: mobile.appendingPathComponent(file), encoding: .utf8)
            let release = SettingsSourceAudit.withoutDebugBlocks(source)
            for literal in SettingsSourceAudit.stringLiterals(in: release) {
                let visible = SettingsSourceAudit.visibleText(of: literal).lowercased()
                for word in forbidden {
                    XCTAssertFalse(visible.contains(word), "\(file) release string shows \(word): \(literal)")
                }
            }
        }

        let typingSource = try String(
            contentsOf: mobile.appendingPathComponent("Settings/TypingDataSection.swift"),
            encoding: .utf8
        )
        let releaseTyping = SettingsSourceAudit.withoutDebugBlocks(typingSource)
        XCTAssertFalse(releaseTyping.contains("TypingLogsView"), "typing log UI must stay behind #if DEBUG")
        XCTAssertFalse(releaseTyping.contains("typingLogs"), "typing log state must stay behind #if DEBUG")
        XCTAssertFalse(releaseTyping.contains("Tipp-Protokoll"), "typing log copy must stay behind #if DEBUG")
    }
}

private enum SettingsSourceAudit {
    /// Removes every `#if DEBUG … #endif` block, including nested conditional blocks.
    static func withoutDebugBlocks(_ source: String) -> String {
        var kept: [String] = []
        var debugDepth = 0
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if debugDepth == 0, trimmed == "#if DEBUG" {
                debugDepth = 1
                continue
            }
            if debugDepth > 0 {
                if trimmed.hasPrefix("#if ") {
                    debugDepth += 1
                } else if trimmed == "#endif" {
                    debugDepth -= 1
                }
                continue
            }
            kept.append(String(line))
        }
        return kept.joined(separator: "\n")
    }

    /// Double-quoted Swift string literals, ignoring comments.
    static func stringLiterals(in source: String) -> [String] {
        let chars = Array(source)
        var literals: [String] = []
        var current = ""
        var index = 0
        var inLineComment = false
        var blockDepth = 0
        var inString = false
        var escaped = false
        while index < chars.count {
            let char = chars[index]
            let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
            if inLineComment {
                if char == "\n" { inLineComment = false }
                index += 1
                continue
            }
            if blockDepth > 0 {
                if char == "/", next == "*" {
                    blockDepth += 1
                    index += 2
                    continue
                }
                if char == "*", next == "/" {
                    blockDepth -= 1
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            if inString {
                if escaped {
                    current.append(char)
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                    current.append(char)
                } else if char == "\"" {
                    literals.append(current)
                    current = ""
                    inString = false
                } else {
                    current.append(char)
                }
                index += 1
                continue
            }
            if char == "/", next == "/" {
                inLineComment = true
                index += 2
                continue
            }
            if char == "/", next == "*" {
                blockDepth = 1
                index += 2
                continue
            }
            if char == "\"" {
                inString = true
                current = ""
                index += 1
                continue
            }
            index += 1
        }
        return literals
    }

    /// Removes Swift string interpolations (`\(…)`) so only the text a person sees remains.
    static func visibleText(of literal: String) -> String {
        let chars = Array(literal)
        var result = ""
        var index = 0
        while index < chars.count {
            if chars[index] == "\\", index + 1 < chars.count, chars[index + 1] == "(" {
                var depth = 1
                index += 2
                while index < chars.count, depth > 0 {
                    if chars[index] == "(" {
                        depth += 1
                    } else if chars[index] == ")" {
                        depth -= 1
                    }
                    index += 1
                }
            } else {
                result.append(chars[index])
                index += 1
            }
        }
        return result
    }
}
