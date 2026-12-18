#if DEBUG || TELL_DEV
import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import TellCore

/// `Tell --tempo-video <clip-id> <clips.jsonl> --out <ordner> [--cohere] [--runs 3]`: je Lauf ein ungeschnittenes Video.
///
/// Eigenes Fenster, das nie den Fokus nimmt. Aufgenommen wird ausschließlich dieses Fenster, kein Ton, keine anderen Apps.
/// Der Text kommt auf demselben Weg ins Feld wie bei `--tempo`. Uhr: Systemzeit seit dem Loslassen, je Bild neu gezeichnet.
/// Sie bleibt mit dem Bild stehen, in dem der Text erscheint; die kleine Uhr unten läuft zur Kontrolle weiter.
@available(macOS 15.0, *)
@MainActor
enum TempoVideo {
    @MainActor @Observable final class Stage {
        var down = false
        var elapsed: Double?
        var total = 0.0
        var label = ""
        @ObservationIgnored var keyUp: TimeInterval?
        @ObservationIgnored var textAt: TimeInterval?
        @ObservationIgnored var visibleAt: TimeInterval?
        @ObservationIgnored let began = ProcessInfo.processInfo.systemUptime
        @ObservationIgnored var frames = 0
        @ObservationIgnored var gaps: [String] = []
        @ObservationIgnored var last: TimeInterval = 0
    }

    struct FieldView: NSViewRepresentable {
        let field: TempoProbe.Field, k: CGFloat
        func makeNSView(context: Context) -> NSScrollView {
            let s = NSScrollView()
            s.documentView = field
            s.drawsBackground = false
            field.drawsBackground = false
            field.font = .systemFont(ofSize: 25 * k)
            field.textContainerInset = NSSize(width: 20 * k, height: 18 * k)
            field.autoresizingMask = [.width]
            return s
        }
        func updateNSView(_ v: NSScrollView, context: Context) {}
    }

    struct Scene: View {
        let stage: Stage, hud: HUDModel, field: TempoProbe.Field
        /// Punkte je Entwurfspunkt: Das Fenster hat immer 1920 × 960 Pixel, auch auf einem 1x-Schirm.
        let k: CGFloat
        private var t: TempoStageTokens { TempoStageTokens(k: k) }
        var body: some View {
            VStack(spacing: t.gap) {
                HStack(alignment: .center) {
                    HStack(spacing: t.keyGap) {
                        Text("fn").font(t.keyFont).frame(width: 62 * k, height: 54 * k)
                            .background(stage.down ? AnyShapeStyle(DS.vermilion) : AnyShapeStyle(.background), in: .rect(cornerRadius: t.keyRadius))
                            .foregroundStyle(stage.down ? .white : .primary)
                            .overlay(RoundedRectangle(cornerRadius: t.keyRadius).strokeBorder(.separator))
                        Text(stage.down ? "Taste gedrückt" : "Taste losgelassen").font(t.statusFont)
                    }
                    Spacer()
                    Text(stage.elapsed.map { "\(Int($0.rounded())) ms" } ?? "0 ms")
                        .font(t.clockFont)
                }
                FieldView(field: field, k: k).frame(height: 150 * k)
                    .background(.background, in: .rect(cornerRadius: t.keyRadius))
                    .overlay(RoundedRectangle(cornerRadius: t.keyRadius).strokeBorder(.separator))
                HUDView(model: hud).frame(width: HUDController.panelSize.width, height: 74).scaleEffect(k).frame(height: 74 * k)
                HStack {
                    Text(stage.label)
                    Spacer()
                    Text(String(format: "Aufnahme %.3f s", locale: Locale(identifier: "de_DE"), stage.total)).monospacedDigit()
                }.font(t.noteFont).foregroundStyle(.secondary)
            }
            .padding(32 * k).frame(width: 960 * k, height: 480 * k)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .light)
        }
    }

    @MainActor final class Ticker: NSObject {
        let stage: Stage
        init(_ s: Stage) { stage = s }
        @objc func tick(_ link: CADisplayLink) {
            // Zeitpunkt, zu dem dieses Bild auf dem Schirm steht (beide Uhren zählen Systemzeit ohne Ruhezustand)
            let shown = link.targetTimestamp
            stage.frames += 1
            let now = ProcessInfo.processInfo.systemUptime
            if stage.last > 0, now - stage.last > 0.0168 { stage.gaps.append(String(format: "%.3f:%.0f", now - (stage.keyUp ?? now), (now - stage.last) * 1000)) }
            stage.last = now
            stage.total = shown - stage.began
            guard let up = stage.keyUp, stage.visibleAt == nil, shown >= up else { return }
            stage.elapsed = (shown - up) * 1000
            if stage.textAt != nil { stage.visibleAt = shown }
        }
    }

    final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    static func run(args: [String]) async -> Int32 {
        guard ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]?.isEmpty == false, args.count >= 2,
              let out = SuperWisprHome.arg("--out", in: args), let list = try? String(contentsOfFile: args[1], encoding: .utf8),
              let clip = list.split(separator: "\n").compactMap({ try? JSONDecoder().decode(TempoProbe.Clip.self, from: Data($0.utf8)) })
                .first(where: { $0.id == args[0] }), let pcm = try? WavReader.read16kMono(clip.wav) else { print("Aufruf oder Clip fehlt"); return 2 }
        guard CGPreflightScreenCaptureAccess() else { print("Bildschirmaufnahme nicht freigegeben"); return 1 }
        let cohere = args.contains("--cohere")
        guard let profile = await TempoProbe.prepare(cohere: cohere) else { return 1 }
        NSApplication.shared.setActivationPolicy(.accessory)
        let warm = TempoProbe.Rig(profile: profile)
        _ = await warm.dictate(id: "warm", pcm: pcm, release: clip.release_ms * 16)
        for run in 1...(SuperWisprHome.arg("--runs", in: args).flatMap(Int.init) ?? 3) {
            do {
                let row = try await record(clip: clip, pcm: pcm, profile: profile, label: cohere ? "Cohere" : "Parakeet",
                                           to: URL(fileURLWithPath: out).appendingPathComponent("lauf-\(run).mov"))
                print(LatencyGate.json(row.merging(["run": run]) { $1 }))
            } catch { print("Video: \(error)"); return 1 }
        }
        return 0
    }

    static func record(clip: TempoProbe.Clip, pcm: [Int16], profile: SpeculationProfile, label: String, to url: URL) async throws -> [String: Any] {
        let k = 2 / (NSScreen.main?.backingScaleFactor ?? 2)
        let stage = Stage(), hud = HUDModel(), field = TempoProbe.Field(frame: NSRect(x: 0, y: 0, width: 890 * k, height: 150 * k))
        stage.label = "Tell Dev, \(label), synthetische Stimme, ungeschnitten"
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 960 * k, height: 480 * k), styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: Scene(stage: stage, hud: hud, field: field, k: k))
        panel.contentView = host
        panel.center()
        panel.orderFrontRegardless()
        defer { panel.close() }
        let ticker = Ticker(stage)
        let link = host.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        let fps = Float(panel.screen?.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: max(60, fps), preferred: max(60, fps))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }

        let content = try await SCShareableContent.currentProcess
        guard let window = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else { throw CocoaError(.featureUnsupported) }
        let cfg = SCStreamConfiguration()
        cfg.width = 1920; cfg.height = 960
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(60, fps)))
        cfg.queueDepth = 8
        cfg.showsCursor = false
        cfg.capturesAudio = false
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg, delegate: nil)
        let rec = SCRecordingOutputConfiguration()
        rec.outputURL = url
        rec.outputFileType = .mov
        rec.videoCodecType = .h264
        try? FileManager.default.removeItem(at: url)
        let done = Finish()
        let output = SCRecordingOutput(configuration: rec, delegate: done)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        try await Task.sleep(for: .milliseconds(900))

        let rig = TempoProbe.Rig(profile: profile, field: field)
        rig.capture.onMeter = { level, _ in DispatchQueue.main.async { hud.push(level: level) } }
        rig.onKey = { down in
            stage.down = down
            if down { hud.recordingStart = Date(); hud.phase = .recording(mode: .default, locked: false) } else { stage.keyUp = rig.released }
        }
        let watch = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: field, queue: nil) { _ in
            MainActor.assumeIsolated { if !field.string.isEmpty { stage.textAt = ProcessInfo.processInfo.systemUptime } }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        guard var row = await rig.dictate(id: clip.id, pcm: pcm, release: clip.release_ms * 16) else { throw CocoaError(.featureUnsupported) }
        if let ms = row["inserted"] as? Double { hud.phase = .done(ms: Int(ms.rounded())) }
        try await Task.sleep(for: .milliseconds(1600))
        try await stream.stopCapture()
        await done.wait()
        if let up = stage.keyUp {
            row["text_ms"] = stage.textAt.map { ($0 - up) * 1000 } ?? -1
            row["visible_ms"] = stage.visibleAt.map { ($0 - up) * 1000 } ?? -1
        }
        row["fps_screen"] = Double(fps); row["frames"] = stage.frames; row["gaps"] = stage.gaps
        return row
    }

    final class Finish: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false
        private func end() { lock.withLock { ended = true } }
        func recordingOutputDidFinishRecording(_ r: SCRecordingOutput) { end() }
        func recordingOutput(_ r: SCRecordingOutput, didFailWithError error: any Error) { print("Aufnahme: \(error)"); end() }
        func wait() async { for _ in 0..<100 where !lock.withLock({ ended }) { try? await Task.sleep(for: .milliseconds(50)) } }
    }
}
#endif
