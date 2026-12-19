import AppKit
import Foundation
import TellCore
import TellSync
import XCTest
@testable import SuperWispr

/// Welle O7 (macOS): Designsprache & UX-Parität zu iOS O5. Klick-auf-Wort-Korrektur mit Glossar, ehrlicher
/// Ein-Gerät-Sync mit QR auf Abruf, Signal-Vermilion-Kontrast, 150-ms-Treffer und ruhige Leerzustands-Copy.
@MainActor
final class WaveO7DesignParityTests: XCTestCase {
    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tell-o7-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testSettingsWindowKeepsItsFrameAcrossNavigationAndChangingContent() throws {
        _ = NSApplication.shared
        let state = SettingsRenderer.sampleState()
        state.settingsTab = .general
        let controller = SettingsWindowController(state: state)
        let window = try XCTUnwrap(controller.window)
        defer {
            window.delegate = nil
            window.close()
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frameAutosaveName, "TellSettings7")
        controller.windowFrameAutosaveName = ""
        XCTAssertTrue(window.styleMask.isSuperset(of: [.titled, .closable, .miniaturizable, .resizable]))
        let start = NSSize(width: 780, height: 580)
        let minimum = NSSize(width: 700, height: 480)
        XCTAssertEqual(window.frame.size, start)

        func checkFrame(_ frame: NSRect, file: StaticString = #filePath, line: UInt = #line) {
            for _ in 0..<5 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                window.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(window.frame, frame, state.settingsTab.title, file: file, line: line)
            }
            XCTAssertEqual(window.title, state.settingsTab.title, file: file, line: line)
            XCTAssertEqual(window.toolbar?.items.filter { $0.label == "Problem oder Idee melden" }.count, 1, file: file, line: line)
        }
        checkFrame(window.frame)
        for size in [start, minimum, NSSize(width: 922, height: 650)] {
            window.setContentSize(size)
            let frame = window.frame
            XCTAssertEqual(frame.size, size)
            for tab in SettingsTab.allCases {
                state.open(try XCTUnwrap(MainRoute(path: "einstellungen/\(tab.rawValue)")))
                XCTAssertEqual(state.settingsTab, tab)
                checkFrame(frame)
                if tab == .general {
                    state.accessibility = false
                    checkFrame(frame)
                    state.accessibility = true
                    checkFrame(frame)
                }
            }
        }
        window.setContentSize(NSSize(width: 500, height: 300))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        checkFrame(window.frame)
        XCTAssertEqual(window.frame.size, minimum)
        XCTAssertFalse(window.isVisible)
    }

    func testSettingsOpenAtLastSelectionAndSyncRoutesToGeneral() {
        let state = SettingsRenderer.sampleState()
        var opened: [SettingsTab] = []
        state.onOpenSettings = { [weak state] in
            if let state { opened.append(state.settingsTab) }
        }
        state.open(.agents)
        state.open(.settings)
        XCTAssertFalse(state.deviceSyncPresented)
        state.openDeviceSync()
        XCTAssertEqual(opened, [.agents, .agents, .general])
        XCTAssertTrue(state.deviceSyncPresented)
        XCTAssertFalse(state.feedbackPresented)
    }

    // MARK: Klick-auf-Wort-Korrektur

    func testWordFixUsesTheSameRangesAsTheVisibleWordLinks() {
        let texts = [
            "", "  \t\n", "Hallo x? T3? Ja!", "Müller’s E-Mail, 1.234,56 €.",
            "👩🏽‍💻 Gru\u{308}ße\u{00a0}aus Köln!\r\nこんにちは 世界. مرحبا", "a\u{200B}b 🏳️‍🌈 c",
            String(repeating: "Eins, zwei, drei.\n", count: 50),
        ]
        for text in texts {
            let links = WordFix.words(in: text)
            for index in -1...links.count {
                let match = WordFix.word(at: index, in: text)
                var expected = text
                if links.indices.contains(index) {
                    let link = links[index]
                    XCTAssertEqual(match?.range, link.range)
                    XCTAssertEqual(match?.word, link.word)
                    XCTAssertFalse(link.word.allSatisfy(\.isWhitespace))
                    expected.replaceSubrange(link.range, with: "neu 👋")
                } else {
                    XCTAssertNil(match)
                }
                let result = WordFix.replacingWord(at: index, in: text, with: " neu 👋\n")
                XCTAssertTrue(result.utf8.elementsEqual(expected.utf8), "Stelle \(index) in \(text)")
                XCTAssertEqual(WordFix.replacingWord(at: index, in: text, with: " \t"), text)
            }
        }
    }

    func testWordFixUpdatesVisibleTextAndPersistsGlossaryWithAlias() throws {
        let root = try tempDir("wordfix")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalGlossaryStore(url: root.appendingPathComponent("glossary.json"))
        let original = "Ich nutze Superbase heute."
        let outcome = WordFix.apply(text: original, at: 2, written: " Supabase ", heard: "Superbase",
                                    remember: true, store: store)
        XCTAssertTrue(outcome.valid)
        XCTAssertTrue(outcome.changedText)
        XCTAssertTrue(outcome.remembered)
        XCTAssertEqual(outcome.text, "Ich nutze Supabase heute.")
        let saved = store.load()
        XCTAssertTrue(saved.terms.contains("Supabase"))
        XCTAssertEqual(saved.aliases["superbase"], "Supabase")

        // „Nur diesmal ändern“ aktualisiert den Text, ohne das Glossar anzufassen.
        let once = WordFix.apply(text: "Hallo Moritz.", at: 1, written: "Mauritz", heard: "Moritz",
                                 remember: false, store: store)
        XCTAssertEqual(once.text, "Hallo Mauritz.")
        XCTAssertTrue(once.changedText)
        XCTAssertFalse(once.remembered)
        XCTAssertTrue(once.valid)
        XCTAssertNil(store.load().aliases["moritz"])

        // Ungültig leer ändert weder Text noch Glossar.
        let invalid = WordFix.apply(text: once.text, at: 1, written: "   ", heard: "Moritz", remember: true, store: store)
        XCTAssertFalse(invalid.valid)
        XCTAssertEqual(invalid.text, once.text)

        // Der korrigierte Text landet sofort im sichtbaren Verlauf (SQLite-Korrektur).
        let history = DictationHistory(url: root.appendingPathComponent("history.db"))
        let id = try XCTUnwrap(history.record(app: "com.apple.Notes", mode: "default", raw: "Hallo Moritz.",
                                              text: "Hallo Moritz.", sttMs: nil, polishMs: nil))
        XCTAssertTrue(history.setCorrected(id: id, corrected: outcome.text))
        XCTAssertEqual(history.row(id: id)?.corrected, "Ich nutze Supabase heute.")
        XCTAssertEqual(history.row(id: id)?.corrected, WordFix.replacingWord(at: 2, in: original, with: "Supabase"))

        // Wort-Links tragen den Index verlustfrei.
        let url = try XCTUnwrap(WordFix.url(forWordAt: 2))
        XCTAssertEqual(WordFix.wordIndex(from: url), 2)
        XCTAssertNil(WordFix.wordIndex(from: URL(string: "https://example.com")!))
    }

    // MARK: Ehrlicher Sync + QR auf Abruf

    func testSingleSyncKeyIsSetUpOnThisMacAndQRStaysHiddenUntilAsked() throws {
        XCTAssertEqual(DeviceSyncSection.statusTitle, "Auf diesem Mac eingerichtet")
        XCTAssertFalse(DeviceSyncSection.statusTitle.localizedCaseInsensitiveContains("verbunden"))
        XCTAssertEqual(DeviceSyncSection.addDeviceTitle, "Gerät hinzufügen")
        XCTAssertEqual(DeviceSyncSection.pairingSectionTitle, "Weiteres Gerät koppeln")
        XCTAssertFalse(DeviceSyncSection.showsPairingCode(isEnabled: true, requested: false))
        XCTAssertTrue(DeviceSyncSection.showsPairingCode(isEnabled: true, requested: true))
        XCTAssertFalse(DeviceSyncSection.showsPairingCode(isEnabled: false, requested: true))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(DeviceSync.lastSyncedText(nil, now: now), "Noch nicht abgeglichen")
        XCTAssertEqual(DeviceSync.lastSyncedText(now.addingTimeInterval(-20), now: now), "Zuletzt abgeglichen gerade eben")
        XCTAssertEqual(DeviceSync.lastSyncedText(now.addingTimeInterval(-125), now: now), "Zuletzt abgeglichen vor 2 Minuten")
        XCTAssertEqual(DeviceSync.lastSyncedText(now.addingTimeInterval(-7_260), now: now), "Zuletzt abgeglichen vor 2 Stunden")
        XCTAssertTrue(DeviceSync.lastSyncedText(now.addingTimeInterval(-3 * 86_400), now: now).hasPrefix("Zuletzt abgeglichen vor 3 Tagen"))

        // Ein lokaler Schlüssel aktiviert den Sync, macht aber noch kein verbundenes Gerät daraus.
        let root = try tempDir("sync")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "tell-o7-sync-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = DeviceSync(home: root, folder: .some(nil), relay: .some(nil), device: "o7-mac", defaults: defaults,
                              glossary: LocalGlossaryStore(url: root.appendingPathComponent("data/glossary.json")),
                              snippets: SnippetStore(url: root.appendingPathComponent("snippets/snippets.json"), device: "o7-mac"))
        try sync.store.enable(key: SyncKey.random())
        XCTAssertTrue(sync.isEnabled)
        XCTAssertFalse(DeviceSyncSection.statusTitle.localizedCaseInsensitiveContains("verbunden"))
        XCTAssertEqual(DeviceSyncSection.statusTitle, "Auf diesem Mac eingerichtet")
    }

    // MARK: Farb-Tokens + Treffer-Takt

    private func rgb(_ color: NSColor, in appearance: NSAppearance) -> (CGFloat, CGFloat, CGFloat) {
        var out: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        appearance.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB) ?? color
            out = (c.redComponent, c.greenComponent, c.blueComponent)
        }
        return out
    }

    private func relativeLuminance(_ c: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2)
    }

    private func whiteContrast(_ c: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
        (1.05) / (relativeLuminance(c) + 0.05)
    }

    func testVermilionAdaptsAndSmallWhiteTextKeepsContrast() throws {
        let light = rgb(DS.vermilionNS, in: try XCTUnwrap(NSAppearance(named: .aqua)))
        let dark = rgb(DS.vermilionNS, in: try XCTUnwrap(NSAppearance(named: .darkAqua)))
        XCTAssertEqual(light.0, CGFloat(0xD6) / 255, accuracy: 0.005)
        XCTAssertEqual(light.1, CGFloat(0x3A) / 255, accuracy: 0.005)
        XCTAssertEqual(light.2, CGFloat(0x24) / 255, accuracy: 0.005)
        XCTAssertEqual(dark.0, 1.0, accuracy: 0.005)
        XCTAssertEqual(dark.1, CGFloat(0x52) / 255, accuracy: 0.005)
        XCTAssertEqual(dark.2, CGFloat(0x32) / 255, accuracy: 0.005)
        XCTAssertEqual(DS.vermilionLightHex, 0xD63A24)
        XCTAssertEqual(DS.vermilionDarkHex, 0xFF5232)
        XCTAssertEqual(DS.signalVermilionFillHex, 0xD63A24)

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let fill = rgb(DS.vermilionFillNS, in: try XCTUnwrap(NSAppearance(named: appearance)))
            XCTAssertEqual(fill.0, CGFloat(0xD6) / 255, accuracy: 0.005)
            XCTAssertEqual(fill.1, CGFloat(0x3A) / 255, accuracy: 0.005)
            XCTAssertEqual(fill.2, CGFloat(0x24) / 255, accuracy: 0.005)
            XCTAssertGreaterThanOrEqual(whiteContrast(fill), 4.5, "Weiße Schrift auf Signal Vermilion muss ≥ 4,5:1 halten")
        }

        // 0 ms Textverzögerung, kurzer 150-ms-Treffer-Abschluss.
        XCTAssertEqual(DS.Motion.hitDuration, 0.15)
        XCTAssertEqual(HUDController.successHold, DS.Motion.hitDuration)
    }

    // MARK: Leerzustands-Copy ohne Entwickler-Jargon

    func testEmptyStateCopyIsCalmHelpfulAndFreeOfDeveloperJargon() {
        XCTAssertEqual(HistoryPane.emptyCopy,
                       "Dein erstes Diktat. Drücke deine Diktat-Taste und sprich. Jeder fertige Text bleibt hier griffbereit.")
        XCTAssertEqual(MeetingsEmptyState.copy,
                       "Dein erstes Meeting. Nimm ein Gespräch auf und finde später jede wichtige Stelle wieder.")
        XCTAssertEqual(WordsPane.emptyDictionaryCopy,
                       "Wie heißt jemand, den du oft erwähnst? Bring Tell die richtige Schreibweise bei.")
        XCTAssertEqual(WordsPane.emptySnippetsCopy,
                       "Ein Wort für einen ganzen Text. Sage „Meine Adresse“ und Tell setzt sie ein.")
        XCTAssertEqual(WordsPane.snippetHint, WordsPane.emptySnippetsCopy)
        XCTAssertEqual(CommandSearchModel.idleCopy,
                       "Was hast du gesagt? Finde Wörter, Nachrichten und Gesprächsstellen wieder.")
        XCTAssertTrue(CommandSearchModel.noResultsHint.contains("anderes Wort"))
        XCTAssertTrue(MeetingSearchResults.emptyHint.contains("anderes Wort"))

        let copy = [HistoryPane.emptyCopy, MeetingsEmptyState.copy, WordsPane.emptyDictionaryCopy,
                    WordsPane.emptySnippetsCopy, CommandSearchModel.idleCopy, CommandSearchModel.noResultsHint,
                    MeetingSearchResults.emptyHint, DeviceSyncSection.statusTitle, DeviceSyncSection.addDeviceTitle,
                    DeviceSyncSection.pairingSectionTitle]
        for text in copy {
            for term in ["Supabase", "Figma", "GraphQL", "Entwickler", "tell-mcp", "CLI", "·"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(term), "\(term) in \(text)")
            }
        }
        XCTAssertFalse(OnboardingCopy.all.contains {
            let lower = $0.lowercased()
            return ["supabase", "figma", "graphql", "entwickler", "tell-mcp", "cli"].contains { lower.contains($0) }
        })
        // Gelerntes bleibt auch bei ausgeschaltetem Auto-Lernen sichtbar und löschbar.
        XCTAssertNil(WordsPane.learnedNote(autoLearn: true, hasEntries: true))
        XCTAssertEqual(WordsPane.learnedNote(autoLearn: false, hasEntries: true),
                       "Automatisches Lernen ist aus. Gemerkte Wörter bleiben hier sichtbar und lassen sich jederzeit löschen.")
        XCTAssertNil(WordsPane.learnedNote(autoLearn: false, hasEntries: false))
        let entries = WordList.entries(LocalGlossaryData(terms: ["Mauritz"], aliases: ["moritz": "Mauritz"]))
        XCTAssertEqual(entries.first?.heardLine, "gehört als: moritz")
    }
}
