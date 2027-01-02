import SwiftUI
import TellCore
import TellMCP
import XCTest
@testable import SuperWispr

@MainActor
final class HistorySurfaceTests: XCTestCase {
    func testScrollEdgesFollowOnlyTheClippedContent() {
        func edges(_ y: CGFloat, _ height: CGFloat = 300) -> TellScrollEdges {
            .init(viewport: CGRect(x: 0, y: y, width: 400, height: 100), height: height)
        }
        XCTAssertEqual(edges(0, 80), .init())
        XCTAssertEqual(edges(-10).top, 0)
        XCTAssertEqual(edges(0).top, 0)
        XCTAssertEqual(edges(5).top, 5)
        XCTAssertEqual(edges(100).top, 18)
        XCTAssertEqual(edges(100).bottom, 18)
        XCTAssertEqual(edges(197).bottom, 3)
        XCTAssertEqual(edges(210).bottom, 0)
    }

    func testScrollMaskFadesAlphaOnlyWhereThereIsMoreContent() throws {
        func pixels(offset: CGFloat) throws -> NSBitmapImageRep {
            let edges = TellScrollEdges(viewport: CGRect(x: 0, y: offset, width: 10, height: 60), height: 120)
            let content = Color.red.frame(width: 10, height: 60).modifier(TellScrollFade(edges: edges))
            let renderer = ImageRenderer(content: content)
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        let middle = try pixels(offset: 30)
        for y in [0, 4, 9, 13, 17, 25] {
            for row in [y, 59 - y] {
                let pixel = try XCTUnwrap(middle.colorAt(x: 5, y: row)?.usingColorSpace(.sRGB))
                XCTAssertEqual(pixel.alphaComponent, min(1, (CGFloat(y) + 0.5) / 18), accuracy: 0.04)
                XCTAssertEqual(pixel.redComponent, 1, accuracy: 0.02)
            }
        }
        XCTAssertEqual(try pixels(offset: 0).colorAt(x: 5, y: 0)?.alphaComponent, 1)
        XCTAssertEqual(try pixels(offset: 60).colorAt(x: 5, y: 59)?.alphaComponent, 1)
    }

    /// Höhe des ersten und letzten nicht leeren Pixels unterhalb von `top`, ohne Verlauf-Import und Kopf
    private func inked(_ state: AppState, below top: CGFloat = 0) throws -> ClosedRange<Int>? {
        let suite = "history-surface-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let host = NSHostingView(rootView: HistoryPane(state: state, settings: settings).frame(width: 640, height: 480))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = image.pixelsHigh / 480
        let rows = (Int(top) * scale..<image.pixelsHigh).filter { y in
            stride(from: 0, to: image.pixelsWide, by: 2).contains { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.05 }
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        return first / scale...last / scale
    }

    private func ready() -> AppState {
        let state = AppState()
        (state.sttReady, state.hotkeyActive, state.accessibility, state.micAuthorized) = (true, true, true, true)
        return state
    }

    func testHistoryDoesNotClaimToBeEmptyWhileItLoads() throws {
        let state = ready()
        XCTAssertNil(try inked(state, below: 60), "Leerzustand blitzt vor dem Laden auf")
    }

    func testDictatingDoesNotMoveTheList() throws {
        let state = ready()
        state.previewHistory = [HistoryItem(id: 1, ts: Date().timeIntervalSince1970, app: nil, mode: nil, raw: nil, text: "Ein Beispiel")]
        let before = try XCTUnwrap(try inked(state))
        state.dictating = true
        XCTAssertEqual(try inked(state), before)
    }

    /// Die Freigabe wird beim Öffnen des Menüs gelesen, nicht beim Aufbau der Zeile.
    @available(macOS 14.4, *)
    func testContextMenuReadsAgentAccessWhenItOpens() throws {
        try MCPAccessSettings(dictations: true).save()
        defer {
            for url in [MCPAccessSettings.defaultURL, AgentPrivacyStore().url] { try? FileManager.default.removeItem(at: url) }
        }
        let state = AppState()
        var reads = 0
        state.loadAgentPrivacy = { reads += 1; return AgentPrivacyStore().load() }
        let row = HistoryRow(item: HistoryItem(id: 5, ts: 1_790_000_000, app: nil, mode: nil, raw: nil, text: "Ein Beispiel"), state: state)
        let host = NSHostingView(rootView: row.frame(width: 640))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 60)
        for _ in 0..<2 {
            host.layoutSubtreeIfNeeded()
            state.historyRevision += 1
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(reads, 0, "Zeile liest die Freigabe schon beim Aufbau")

        func titles() -> [String] { NSHostingMenu(rootView: row.menu).items.map(\.title) }
        XCTAssertTrue(titles().contains("Agent-Zugriff widerrufen"))
        XCTAssertEqual(reads, 1)
        // Außerhalb der Zeile geändert (Einstellungen, zweites Fenster)
        try AgentPrivacyStore().update { $0.hiddenDictations.insert(AgentPrivacy.historyID(5, 1_790_000_000)) }
        XCTAssertTrue(titles().contains("Für Agents freigeben"))
        XCTAssertEqual(reads, 2)
    }

    func testWaveformKeepsTheSameTimeBucketsOnReopen() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let levels = (0..<32).map { Int16($0 * 1000) }
        try WavWriter.write(samples: levels.flatMap { Array(repeating: $0, count: 4096) }, to: file)
        let first = try HistoryWaveform.peaks(url: file)
        XCTAssertEqual(first, levels.map { Float($0) / 32768 })
        XCTAssertEqual(try HistoryWaveform.peaks(url: file), first)
        try WavWriter.write(samples: [0], to: file)
        XCTAssertEqual(try HistoryWaveform.peaks(url: file), Array(repeating: 0, count: 32))
    }
}
