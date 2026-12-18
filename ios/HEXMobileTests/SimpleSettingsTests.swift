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
