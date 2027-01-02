import SwiftUI
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class DoubleTapEscapeContracts: XCTestCase {
    func testHintFollowsTapDeadlineAndRecording() throws {
        for phase in [HUDPhase.recording(mode: .default, locked: true),
                      .recordingT3(target: "Test", withScreenshot: true, screenPermMissing: false)] {
            let model = HUDModel()
            model.phase = phase
            let start = model.recordingStart
            var engine = TriggerEngine()
            _ = engine.handle(.mouseDown(button: 3, flags: CGEventFlags.maskCommand.rawValue, t: 1))
            let result = engine.handle(.keyDown(keyCode: 53, flags: 0, isRepeat: false, t: 31))
            guard case .armCancel(let deadline) = result.actions.first else { return XCTFail("Hinweis fehlt") }
            model.cancelHintUntil = deadline
            XCTAssertTrue(model.showsCancelHint(at: 33.5))
            XCTAssertFalse(model.showsCancelHint(at: 33.501))
            XCTAssertEqual(model.recordingStart, start)
            XCTAssertEqual(model.phase, phase)
            for end in [HUDPhase.hidden, .processing(mode: .default)] {
                model.phase = phase
                model.cancelHintUntil = deadline
                model.phase = end
                XCTAssertFalse(model.showsCancelHint(at: 32))
                model.phase = phase
                XCTAssertFalse(model.showsCancelHint(at: 32))
            }
        }
    }

    func testAbortedAudioPrivacyAndRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var audio = [Int16](repeating: 123, count: 61 * 16_000)
        audio[audio.count - 1] = -456
        for (isPrivate, secure, pending) in [(true, false, false), (false, true, false), (false, false, true)] {
            let url = await AppController.saveAbortedRecording(audio, spool: nil, privateStart: isPrivate, secure: secure,
                                                                pendingCheck: pending ? Task { .sensitive } : nil, in: directory)
            XCTAssertNil(url)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
        let short = await AppController.saveAbortedRecording(Array(audio.prefix(48_000)), spool: nil, privateStart: false,
                                                            secure: false, pendingCheck: nil, in: directory)
        XCTAssertNil(short)
        for check in [nil, Task { FieldSafety.safe }, Task { FieldSafety.unreadable }] {
            let saved = await AppController.saveAbortedRecording(audio, spool: nil, privateStart: false,
                                                                secure: false, pendingCheck: check, in: directory)
            let url = try XCTUnwrap(saved)
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
            XCTAssertEqual(url.pathExtension, "wav")
            let wav = try Data(contentsOf: url)
            XCTAssertEqual(wav.dropFirst(44), audio.withUnsafeBytes { Data($0) })
        }
    }

    func testRecordingHUDLightAndDark() throws {
        func pill(_ hint: Bool) -> some View {
            HUDPill(phase: .recording(mode: .default, locked: true), levels: HUDRenderer.sampleLevels(),
                    elapsed: 62, vibrancy: false, cancelHint: hint, legendEdge: .top)
                .environment(\.pillClock, 0.3)
        }
        let before = try XCTUnwrap(ImageRenderer(content: pill(false)).nsImage)
        let armed = try XCTUnwrap(ImageRenderer(content: pill(true)).nsImage)
        XCTAssertEqual(before.size, armed.size)
        let proof = HStack(spacing: 0) {
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                pill(true)
                    .padding(.top, 30)
                    .frame(width: 300, height: 128)
                    .background(Color(white: scheme == .light ? 0.91 : 0.14))
                    .environment(\.colorScheme, scheme)
            }
        }
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 1800)
        if let path = ProcessInfo.processInfo.environment["TELL_ESC_HUD_PNG"] {
            let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path))
        }
    }
}
