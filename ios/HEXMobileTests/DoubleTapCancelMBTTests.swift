import SwiftUI
import XCTest
@testable import Tell

@MainActor
final class DoubleTapCancelMBTTests: DictationControllerTestCase {
    func testExactThresholdAndInclusiveWindow() {
        var gate = DoubleTapCancel()
        XCTAssertEqual(gate.tap(startedAt: 100, now: 129.999), .cancel)
        for duration in [30.0, 30.001, 240.0] {
            for gap in [2.499, 2.5, 2.501] {
                gate.reset()
                let first = 100 + duration
                XCTAssertEqual(gate.tap(startedAt: 100, now: first), .confirm)
                XCTAssertEqual(gate.tap(startedAt: 100, now: first + gap), gap <= 2.5 ? .cancel : .confirm)
                XCTAssertEqual(gate.isArmed, gap > 2.5)
            }
        }
    }

    func testRandomKeyboardAndAppSessions() async throws {
        let clock = Clock()
        let audio = FakeAudioManager()
        audio.hasRecordPermission = true
        let app = try await recorder(clock, audio: audio, transcriber: ControlledTranscriber())
        app.cancelCurrentJob()
        var seed: UInt64 = 126
        func pick(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % upper
        }
        let keyboard = KeyboardViewModel()
        var stops = 0, cancels = 0
        keyboard.onStopTap = { stops += 1 }
        keyboard.onCancelTap = { cancels += 1 }
        let ages = [1, 29_999, 30_000, 30_001, 240_000]
        let gaps = [1, 500, 2_499, 2_500, 2_501, 6_000]
        for job in 0..<512 {
            let age = ages[pick(ages.count)]
            var time = 0
            let start = Double(240_000 - age) / 1000
            clock.now = start
            app.startRecording()
            XCTAssertFalse(app.cancelConfirmation.isArmed)
            defer { app.cancelCurrentJob() }
            func poll(_ state: KeyboardDictationState) {
                let t = 240 + Double(time) / 1000
                keyboard.configureFixture(snapshot: KeyboardSnapshot(
                    state: state, heartbeat: t, expiresAt: t + 60,
                    recordingStartedAt: start, jobID: String(job)
                ), now: t)
            }
            poll(.recording)
            XCTAssertFalse(keyboard.cancelConfirmation.isArmed, "Session \(job)")
            var deadline: Int?
            for step in 0..<8 {
                let before = (stops, cancels)
                let event = step == 0 ? 0 : pick(6)
                if event == 3 {
                    keyboard.stopTapped()
                    app.finishRecording()
                    XCTAssertFalse(app.cancelConfirmation.isArmed)
                    XCTAssertEqual(app.phase, .transcribing)
                    XCTAssertEqual(stops, before.0 + 1)
                    XCTAssertEqual(cancels, before.1)
                    XCTAssertFalse(keyboard.cancelConfirmation.isArmed)
                    break
                }
                if event == 4 {
                    poll(.failed)
                    let url = try XCTUnwrap(app.capture.activeSession?.capture.url)
                    audio.onUnexpectedCaptureEnd?(url, false)
                    XCTAssertFalse(app.cancelConfirmation.isArmed)
                    XCTAssertEqual(app.phase, .transcribing)
                    XCTAssertFalse(keyboard.cancelConfirmation.isArmed)
                    XCTAssertEqual(cancels, before.1)
                    break
                }
                if event == 5 { break } // A new job can replace a live snapshot directly.
                poll(.recording)
                let discard = age + time < 30_000 || time <= (deadline ?? -1)
                let t = 240 + Double(time) / 1000
                clock.now = t
                app.cancelTapped()
                XCTAssertEqual(app.phase, discard ? .ready : .recording, "Session \(job), step \(step)")
                XCTAssertEqual(app.cancelConfirmation.isArmed, !discard)
                keyboard.cancelTapped(now: t)
                XCTAssertEqual(cancels, before.1 + (discard ? 1 : 0), "Session \(job), step \(step)")
                XCTAssertEqual(stops, before.0)
                XCTAssertEqual(keyboard.cancelConfirmation.isArmed, !discard)
                if discard { break }
                XCTAssertEqual(keyboard.stagePhase, .recording)
                deadline = time + 2_500
                time += gaps[pick(gaps.count)]
            }
        }
        keyboard.cancelConfirmation.reset()
    }

    private final class Clock {
        var now = 1_000.0
    }

    private func recorder(_ clock: Clock, audio: FakeAudioManager, transcriber: ControlledTranscriber) async throws -> DictationController {
        let controller = DictationController(
            audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber, transcriberFactory: { transcriber },
            now: { clock.now }, autoPrepareOnInit: false, recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        return controller
    }

    func testAppKeepsAudioAndTranscribesOnDoneThenStartsUnarmed() async throws {
        let clock = Clock()
        let audio = FakeAudioManager()
        audio.nextCaptureDuration = 240
        let transcriber = ControlledTranscriber()
        await transcriber.setCannedOutput("saved before call")
        let app = try await recorder(clock, audio: audio, transcriber: transcriber)
        let capture = try XCTUnwrap(audio.createdCaptures.first)
        clock.now += 240
        app.cancelTapped()
        XCTAssertTrue(app.cancelConfirmation.isArmed)
        XCTAssertTrue(capture.isRecording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: capture.url.path))
        XCTAssertEqual(app.phase, .recording)
        app.finishRecording()
        XCTAssertFalse(app.cancelConfirmation.isArmed)
        XCTAssertEqual(app.phase, .transcribing)
        try await waitUntil { app.phase == .ready }
        XCTAssertEqual(app.transcript, "Saved before call.")

        app.startRecording()
        try await waitUntil { app.phase == .recording }
        clock.now += 30
        app.cancelTapped()
        XCTAssertTrue(app.cancelConfirmation.isArmed)
        clock.now += 2.501
        app.cancelTapped()
        XCTAssertEqual(app.phase, .recording)
        clock.now += 2.5
        app.cancelTapped()
        XCTAssertFalse(app.cancelConfirmation.isArmed)
        XCTAssertEqual(app.phase, .ready)
        XCTAssertFalse(try XCTUnwrap(audio.createdCaptures.last).isRecording)
    }

    func testPromptExpiresWithoutAnotherTap() async throws {
        let keyboard = KeyboardViewModel()
        keyboard.configureFixture(snapshot: KeyboardSnapshot(
            state: .recording, heartbeat: 240, expiresAt: 300, recordingStartedAt: 0, jobID: "timeout"
        ), now: 240)
        XCTAssertFalse(keyboard.cancelTapped(now: 240))
        XCTAssertTrue(keyboard.cancelConfirmation.isArmed)
        try await waitUntil { !keyboard.cancelConfirmation.isArmed }
        XCTAssertEqual(keyboard.stagePhase, .recording)
        XCTAssertFalse(keyboard.cancelTapped(now: 243))
        keyboard.stopTapped()
        XCTAssertFalse(keyboard.cancelConfirmation.isArmed)
    }

    func testCollapsedKeyboardKeepsTheSameTargetUntilConfirmation() async throws {
        let model = KeyboardViewModel()
        let keyboard = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
        keyboard.frame = CGRect(x: 0, y: 0, width: 402, height: keyboard.preferredHeight)
        keyboard.layoutIfNeeded()
        let t = Date().timeIntervalSince1970
        model.configureFixture(snapshot: KeyboardSnapshot(
            state: .recording, heartbeat: t, expiresAt: t + 60, recordingStartedAt: t - 240, jobID: "mini"
        ), now: t)
        try await waitUntil { keyboard.recordingPanel != nil }
        keyboard.setRecordingCollapsed(true)
        keyboard.frame.size.height = keyboard.preferredHeight
        keyboard.layoutIfNeeded()
        let bar = try XCTUnwrap(keyboard.recordingMiniBar)
        let target = bar.cancelButton.center
        var cancels = 0
        model.onCancelTap = { cancels += 1 }
        bar.onCancel?()
        try await waitUntil { bar.cancelButton.showsPrompt }
        bar.layoutIfNeeded()
        XCTAssertTrue(keyboard.isRecordingCollapsed)
        XCTAssertEqual(cancels, 0)
        XCTAssertTrue(bar.cancelButton.frame.contains(target))
        XCTAssertFalse(bar.cancelButton.frame.intersects(bar.doneButton.frame))
        XCTAssertEqual(bar.cancelButton.accessibilityLabel, String(localized: "Tap again to cancel dictation"))
        bar.onCancel?()
        XCTAssertEqual(cancels, 1)
        XCTAssertFalse(keyboard.isRecordingCollapsed)
    }

    #if targetEnvironment(simulator)
    @available(iOS 26, *)
    func testArmedBarsInBothAppearances() async throws {
        let clock = Clock()
        let audio = FakeAudioManager()
        audio.nextCaptureDuration = 240
        let app = try await recorder(clock, audio: audio, transcriber: ControlledTranscriber())
        defer { app.cancelCurrentJob() }
        clock.now += 240
        app.recordingDuration = 240
        app.cancelTapped()
        let model = KeyboardViewModel()
        let input = UIInputViewController()
        model.inputViewController = input
        model.configureFixture(snapshot: KeyboardSnapshot(
            state: .recording, heartbeat: clock.now, expiresAt: clock.now + 60,
            recordingStartedAt: 1_000, jobID: "render"
        ), now: clock.now)
        model.cancelTapped(now: clock.now)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first(where: { $0.isKeyWindow }))
        let size = CGSize(width: 402, height: 440)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: CGSize(width: size.width, height: size.height * 2), format: format).image { output in
            for dark in [false, true] {
                let palette = FullKeyboardPalette(isDark: dark)
                let container = UIView(frame: CGRect(origin: .zero, size: size))
                container.overrideUserInterfaceStyle = dark ? .dark : .light
                container.backgroundColor = palette.backdrop
                let content = VStack(spacing: 0) {
                    KeyboardSurfaceView(model: model).frame(height: 146)
                    Spacer().frame(height: 126)
                    VStack(spacing: 16) {
                        HistoryRecorder(dictation: app)
                        TellVerlaufStageBar(dictation: app)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemBackground))
                }
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.displayScale, 3)
                let host = UIHostingController(rootView: content)
                host.safeAreaRegions = []
                window.insertSubview(container, at: 0)
                host.view.backgroundColor = .clear
                host.view.frame = container.bounds
                container.addSubview(host.view)
                defer {
                    host.view.removeFromSuperview()
                    container.removeFromSuperview()
                }
                let panel = HexKeyRecordingPanel(loudness: { -20 })
                panel.trailingAccessorySize = 44
                panel.palette = palette
                panel.bindClock(model.clock)
                panel.cancelButton.bind(model.cancelConfirmation)
                panel.update(phase: .recording)
                panel.setControls(shown: true)
                let mini = RecordingMiniBar(loudness: { -20 })
                mini.palette = palette
                mini.bindClock(model.clock)
                mini.cancelButton.bind(model.cancelConfirmation)
                mini.update(phase: .recording)
                for (index, bar) in [panel as UIView, mini].enumerated() {
                    bar.frame = CGRect(x: 0, y: 152 + index * 58, width: 402, height: 52)
                    container.addSubview(bar)
                }
                container.layoutIfNeeded()
                XCTAssertTrue(app.cancelConfirmation.isArmed && panel.cancelButton.showsPrompt && mini.cancelButton.showsPrompt)
                XCTAssertGreaterThan(panel.scope.bounds.width, 40)
                XCTAssertGreaterThanOrEqual(panel.elapsedFrame.width, 44)
                XCTAssertLessThanOrEqual(panel.elapsedFrame.maxX, panel.trailingAccessorySlot.minX)
                XCTAssertLessThanOrEqual(mini.cancelButton.frame.maxX, mini.doneButton.frame.minX)
                Self.advanceWaves(container)
                XCTAssertTrue(container.drawHierarchy(in: container.bounds, afterScreenUpdates: true))
                output.cgContext.translateBy(x: 0, y: size.height)
                panel.tearDown()
                mini.tearDown()
            }
        }
        // A detached SwiftUI host can render completely blank while UIKit geometry still passes.
        let pixels = try XCTUnwrap(image.cgImage)
        for offset in [0, Int(size.height)] {
            for y in [70, 178, 236, 322, 393] {
                for x in [y == 236 ? 306 : 52, y == 236 ? 370 : 345] {
                    let rect = CGRect(x: (x - 20) * 3, y: (y + offset - 15) * 3, width: 120, height: 90)
                    let sample = try XCTUnwrap(pixels.cropping(to: rect))
                    var gray = [UInt8](repeating: 0, count: 120 * 90)
                    try gray.withUnsafeMutableBytes { bytes in
                        let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 120, height: 90,
                            bitsPerComponent: 8, bytesPerRow: 120, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue))
                        context.draw(sample, in: CGRect(origin: .zero, size: rect.size))
                    }
                    XCTAssertGreaterThan((gray.max() ?? 0) - (gray.min() ?? 0), 90, "Missing control at \(rect)")
                }
            }
        }
        let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = "ios-double-tap-cancel-light-dark.png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func advanceWaves(_ view: UIView) {
        if let wave = view as? TellVoiceWaveView {
            for _ in 0..<75 { wave.debugStep(dt: 1 / 60, loudnessDB: -20) }
            wave.layer.displayIfNeeded()
        }
        for child in view.subviews { advanceWaves(child) }
    }
    #endif
}
