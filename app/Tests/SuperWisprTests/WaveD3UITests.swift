import AppKit
import Foundation
import TellClips
import TellMeetings
import XCTest
@testable import SuperWispr

/// Welle D3 (macOS): adaptiver Indigo-Text, Video-Treffer in ⌘K, Rettungs-Karte im Verlauf und weitere UI-Copy.
@MainActor
final class WaveD3UITests: XCTestCase {
    private func rgb(_ color: NSColor, in appearance: NSAppearance) -> (CGFloat, CGFloat, CGFloat) {
        var out: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        appearance.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB) ?? color
            out = (c.redComponent, c.greenComponent, c.blueComponent)
        }
        return out
    }

    func testRewriteIndigoTextAdaptsToLightAndDarkGlass() throws {
        let light = rgb(DS.rewriteIndigoTextNS, in: try XCTUnwrap(NSAppearance(named: .aqua)))
        let dark = rgb(DS.rewriteIndigoTextNS, in: try XCTUnwrap(NSAppearance(named: .darkAqua)))
        XCTAssertEqual(light.0, CGFloat(0x4B) / 255, accuracy: 0.005)
        XCTAssertEqual(light.1, CGFloat(0x3B) / 255, accuracy: 0.005)
        XCTAssertEqual(light.2, CGFloat(0xD9) / 255, accuracy: 0.005)
        XCTAssertEqual(dark.0, CGFloat(0xB6) / 255, accuracy: 0.005)
        XCTAssertEqual(dark.1, CGFloat(0xAB) / 255, accuracy: 0.005)
        XCTAssertEqual(dark.2, 1, accuracy: 0.005)
    }

    func testCommandSearchFindsVideoTitleAndTranscriptAndJumpsToVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-waved3-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        let dir = root.appendingPathComponent("\(id.uuidString).tellclip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let segments = [ClipTranscriptSegment(start: 0, end: 2, text: "Quartalsplan mit Supabase besprechen")]
        try JSONEncoder().encode(segments).write(to: dir.appendingPathComponent(ClipPackage.transcriptName))
        let created = Date(timeIntervalSince1970: 1_796_400_000)
        let manifest = ClipManifest(id: id, createdAt: created, duration: 12, pixelWidth: 1920, pixelHeight: 1080,
                                    source: .display(displayID: 1), audio: ClipAudio(), profile: .privat,
                                    state: .ready, transcript: .ready, title: "Landingpage Review")
        let clip = ClipPackage(url: dir, manifest: manifest)
        let history = HistoryItem(id: 7, ts: created.timeIntervalSince1970, app: "com.apple.Notes", mode: "default",
                                  raw: nil, text: "Landingpage Text")
        let word = WordEntry(term: "Landingpage", heard: [], isTerm: true)
        let index = CommandSearchIndex(history: [history], meetings: [], words: [word], snippets: [], clips: [clip])

        let byTitle = index.search("landingpage")
        XCTAssertEqual(byTitle.map(\.group), [.history, .videos, .words])
        let videoTitle = try XCTUnwrap(byTitle.first { $0.group == .videos })
        XCTAssertEqual(videoTitle.text, "Landingpage Review")
        XCTAssertEqual(videoTitle.place, "Video")
        XCTAssertEqual(videoTitle.date, created)
        XCTAssertEqual(videoTitle.target, .video(id))

        let byTranscript = index.search("supabase quartalsplan")
        let videoTranscript = try XCTUnwrap(byTranscript.first { $0.group == .videos })
        XCTAssertTrue(videoTranscript.text.contains("Quartalsplan"))
        XCTAssertNotNil(videoTranscript.match)
        XCTAssertEqual(videoTranscript.place, "Landingpage Review")
        XCTAssertEqual(videoTranscript.target, .video(id))

        let state = AppState()
        state.previewHistory = []
        let model = CommandSearchModel()
        model.state = state
        state.section = .history
        model.activate(videoTranscript)
        XCTAssertEqual(state.section, .videos)
        XCTAssertEqual(state.videoHighlight, id)
        XCTAssertTrue(CommandSearchModel.placeholder.contains("Videos"))
    }

    func testRescueCardIsInMemoryOnlyAndShowsExpiry() throws {
        let buffer = RescueBuffer()
        var changes = 0
        buffer.onChange = { changes += 1 }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        buffer.keep("Geheime Notiz", isPrivate: true, reason: .secureField, now: start)
        XCTAssertEqual(changes, 1)
        let item = try XCTUnwrap(buffer.latest(now: start))
        XCTAssertTrue(item.isPrivate)
        let info = RescueCardInfo(item)
        XCTAssertEqual(RescueCardInfo.title, "Gerettetes Diktat")
        XCTAssertEqual(RescueCardInfo.insertTitle, "Einfügen")
        XCTAssertEqual(RescueCardInfo.copyTitle, "Kopieren")
        XCTAssertEqual(info.text, "Geheime Notiz")
        XCTAssertTrue(info.canInsert)
        XCTAssertTrue(info.detail.contains("Arbeitsspeicher"))
        XCTAssertTrue(info.detail.contains("Privat bis"))
        XCTAssertFalse(info.detail.contains("–"))
        XCTAssertNotNil(item.privateUntil)

        let state = AppState()
        state.updateRescue(from: buffer)
        XCTAssertEqual(state.rescueItem?.id, item.id)
        XCTAssertEqual(state.rescueItem?.text, "Geheime Notiz")

        XCTAssertNil(buffer.latest(now: start.addingTimeInterval(RescueBuffer.privateLifetime)))
        state.updateRescue(from: buffer)
        XCTAssertNil(state.rescueItem)

        let copyOnlyBuffer = RescueBuffer()
        copyOnlyBuffer.keep("Schon da", isPrivate: false, reason: .notDelivered)
        let copyInfo = RescueCardInfo(try XCTUnwrap(copyOnlyBuffer.latest()))
        XCTAssertFalse(copyInfo.canInsert)
        XCTAssertTrue(copyInfo.detail.contains("Feld prüfen"))
        let id = try XCTUnwrap(copyOnlyBuffer.current()?.id)
        XCTAssertNotNil(copyOnlyBuffer.take(id: id))
        XCTAssertNil(copyOnlyBuffer.latest())
    }

    func testDictationGlassLockedSlotKeepsBarsReadable() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("DictationGlass ist ab macOS 26 verfügbar") }
        XCTAssertEqual(DictationGlass.slotWidth(locked: false), DictationGlass.meterWidth)
        XCTAssertEqual(DictationGlass.slotWidth(locked: true),
                       DictationGlass.meterWidth + DictationGlass.lockWidth + DS.pillSpacing)
        let bar = DictationGlass.meterWidth / CGFloat(HUDModel.barCount) * 0.60
        XCTAssertGreaterThanOrEqual(bar, 1.1)
    }

    func testUserFacingCopy() {
        XCTAssertEqual(FeedbackKind.bug.title, "Problem")
        XCTAssertEqual(SpeakerRole.them.label, "Gegenüber")
        let state = AppState()
        XCTAssertFalse(state.micText.contains("–"))
        XCTAssertFalse(state.modelPlaceText.contains("–"))
        XCTAssertEqual(state.modelPlaceText, "unbekannt")
    }

    func testClipLinkMessagesUseVideoServerLanguage() {
        let errors: [ClipShareError] = [.notConfigured, .unauthorized, .insecureWorker, .offline, .timeout,
                                        .badResponse, .otherWorker("alt.example.com")]
        for error in errors {
            let message = ClipLinkModel.message(for: error)
            XCTAssertTrue(message.contains("Video-Server"), message)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("worker"), message)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("upload-token"), message)
        }
    }
}
