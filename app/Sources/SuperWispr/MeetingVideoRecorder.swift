import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import TellClips
import TellCore
import TellMeetings

/// Meeting-Video: ein Call-Fenster (nie das ganze Display) über ScreenCaptureKit, Ton aus den beiden Meeting-Spuren,
/// geschrieben mit Tells `ClipWriter` (VideoToolbox-H.264, AAC, Index vorn). Die Datei heißt erst nach sauberem Abschluss
/// `video.mp4`. Jeder Fehler hier endet nur im Video, nie im Meeting: Text, Audio und Journal laufen unberührt weiter.

/// Bild- und Tonquelle der Video-Datei, ohne ScreenCaptureKit (damit der Probe-Lauf dieselbe Schreibstrecke testet).
/// Fester 24-fps-Takt setzt das jeweils letzte Fensterbild in den 1080p-Rahmen (Letterbox), Ton wird nach Zeitstempel gemischt.
final class MeetingVideoSession: @unchecked Sendable {
    let url: URL
    private let writer: ClipWriter
    private let compositor: ClipCompositor
    private let queue = DispatchQueue(label: "tell.meeting.video", qos: .userInitiated)
    private var gate = ClipFrameGate(fps: MeetingVideo.fps)
    private var mixer = ClipAudioMixer(latency: 0.2)
    private var origin: Double?
    private var latest: CVPixelBuffer?
    private var lastFrameTime: Double = -1
    private var timer: DispatchSourceTimer?
    private var sealed = false
    private var finished = false

    var framesWritten: Int { queue.sync { writer.videoFrames } }
    var isStopped: Bool { queue.sync { sealed || finished } }
    var hardwareEncoder: Bool { writer.hardwareRequired }

    init(url: URL, withAudio: Bool) throws {
        self.url = url
        writer = try ClipWriter(url: url, width: MeetingVideo.width, height: MeetingVideo.height, fps: MeetingVideo.fps,
                                audio: withAudio, realtime: true, bitrate: MeetingVideo.bitrate)
        compositor = ClipCompositor(width: MeetingVideo.width, height: MeetingVideo.height, pointScale: 2)
    }

    /// Host-Zeit (s) des ersten Bildes = Zeit 0 der Datei
    func start(atHost host: Double = ClipRecordingSession.hostNow()) {
        queue.sync { if origin == nil { origin = host } }
        startTicker()
    }

    func screen(_ buffer: CVPixelBuffer) {
        let box = UncheckedSendableBox(buffer)
        queue.async {
            guard !self.sealed, !self.finished else { return }
            self.latest = box.value
        }
    }

    /// 48 kHz, Stereo, Float32 interleaved; `host` = Host-Zeit des ersten Samples
    func audio(_ source: ClipAudioMixer.Source, samples: [Float], host: Double) {
        queue.async {
            guard !self.sealed, !self.finished, let origin = self.origin else { return }
            self.mixer.push(source, samples: samples, at: host - origin)
        }
    }

    /// Sperrt Bild und Ton sofort an der Pausengrenze, bevor `source.stop()` zurückkehrt.
    /// Bereits geschriebene Bilder bleiben erhalten und werden danach mit `finish()` abgeschlossen.
    func stopReceiving() {
        queue.sync {
            timer?.cancel(); timer = nil
            sealed = true
        }
    }

    private func startTicker() {
        queue.sync {
            guard timer == nil, !sealed, !finished else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: 1 / Double(MeetingVideo.fps), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.renderTick(host: ClipRecordingSession.hostNow()) }
            timer = t
            t.resume()
        }
    }

    /// Ein Takt (live vom Timer, im Probe-Lauf direkt mit virtueller Zeit)
    func tick(host: Double) { queue.sync { renderTick(host: host) } }

    private func renderTick(host: Double) {
        guard !sealed, !finished, let origin, let index = gate.admit(host - origin), let screen = latest else { return }
        let ft = gate.time(ofFrame: index)
        pump(upTo: host - origin, flush: false)
        if let out = writer.makePixelBuffer() {
            compositor.render(ClipCompositor.Frame(screen: screen), into: out)
            if writer.appendVideo(out, at: ft) { lastFrameTime = ft }
        }
    }

    private func pump(upTo t: Double, flush: Bool) {
        guard writer.hasAudio else { return }
        let mixed = flush ? mixer.flush(upTo: t) : mixer.pull(upTo: t)
        if !mixed.samples.isEmpty { writer.appendAudio(mixed.samples, startFrame: mixed.startFrame) }
    }

    struct Result { var duration: Double; var frames: Int; var dropped: Int }

    /// Abschließen: Ton bis zum letzten Bild, Datei schließen, Index nach vorn. Ohne ein einziges Bild: Fehler, nichts bleibt liegen.
    func finish() async throws -> Result {
        let end: Double = queue.sync {
            timer?.cancel(); timer = nil
            sealed = true
            finished = true
            let end = max(0, lastFrameTime + 1 / Double(MeetingVideo.fps))
            if writer.videoFrames > 0 { pump(upTo: end, flush: true) }
            return end
        }
        try await writer.finish(endTime: end)
        return queue.sync { Result(duration: end, frames: writer.videoFrames, dropped: writer.droppedVideoFrames + gate.dropped) }
    }

    /// Mehrfach erlaubt. Nur der erste Abbruch löscht die Datei, am selben Ort kann danach schon die nächste liegen.
    func cancel() {
        queue.sync {
            guard !finished else { return }
            timer?.cancel(); timer = nil
            finished = true
            writer.cancel()
        }
    }
}

/// Zweig einer Meeting-Tonspur (16 kHz mono) in die Video-Datei. Steht ab dem Start in der Senken-Kette, tut aber nichts,
/// solange kein Video läuft (`target == nil`): Video darf auch mitten im Meeting beginnen.
final class MeetingVideoAudioTap: TrackSink, @unchecked Sendable {
    private let source: ClipAudioMixer.Source
    private let lock = NSLock()
    private var session: MeetingVideoSession?
    /// Host-Zeit minus Meeting-Zeit, beim ersten Block nach dem Anschluss bestimmt (beide Uhren sind monoton)
    private var offset: Double?

    init(source: ClipAudioMixer.Source) { self.source = source }

    func attach(_ s: MeetingVideoSession?) {
        lock.lock(); session = s; offset = nil; lock.unlock()
    }

    func append(_ samples: [Int16], t: Double) {
        lock.lock()
        guard let session else { lock.unlock(); return }
        if offset == nil { offset = ClipRecordingSession.hostNow() - t }
        let host = t + (offset ?? 0)
        lock.unlock()
        session.audio(source, samples: Self.stereo48k(samples), host: host)
    }

    /// 16 kHz mono Int16 → 48 kHz Stereo Float32 (lineare Zwischenwerte, ×3)
    static func stereo48k(_ s: [Int16]) -> [Float] {
        guard !s.isEmpty else { return [] }
        var out = [Float](); out.reserveCapacity(s.count * 6)
        for i in 0..<s.count {
            let a = Float(s[i]) / 32768, b = i + 1 < s.count ? Float(s[i + 1]) / 32768 : a
            for k in 0..<3 {
                let v = a + (b - a) * Float(k) / 3
                out.append(v); out.append(v)
            }
        }
        return out
    }
}

/// Woher die Fensterbilder kommen. Echt: ScreenCaptureKit auf ein Fenster. Probe-Lauf: erzeugte Bilder.
@MainActor
protocol MeetingVideoFrameSource: AnyObject {
    /// Bilder in `session` einspeisen (`screen`, erstes Bild: `start(atHost:)`); `onStop` meldet ein Ende von außen (Fenster zu)
    func start(session: MeetingVideoSession, onStop: @escaping @Sendable (String) -> Void) async throws
    func stop() async
}

/// Empfänger der ScreenCaptureKit-Fensterbilder
private final class MeetingVideoSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let session: MeetingVideoSession
    var onStop: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var started = false

    init(session: MeetingVideoSession) { self.session = session }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        session.screen(pb)
        lock.lock(); let first = !started; started = true; lock.unlock()
        if first { session.start(atHost: sb.presentationTimeStamp.seconds) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStop?(ClipInterruption.from(streamError: error).reason)
    }
}

enum MeetingVideoError: Error, CustomStringConvertible {
    case noScreenPermission, windowGone
    var description: String {
        switch self {
        case .noScreenPermission: "Bildschirmaufnahme ist für Tell nicht erlaubt (Datenschutz & Sicherheit)."
        case .windowGone: "Das gewählte Fenster ist nicht mehr da."
        }
    }
}

/// ScreenCaptureKit auf genau ein Fenster (`desktopIndependentWindow`): nie das Display, nie andere Fenster.
@MainActor
final class ScreenCaptureWindowSource: MeetingVideoFrameSource {
    let window: CallWindowCandidate
    private var stream: SCStream?
    private var sink: MeetingVideoSink?
    private let screenQueue = DispatchQueue(label: "tell.meeting.video.screen", qos: .userInitiated)

    init(window: CallWindowCandidate) { self.window = window }

    /// Fenster des Systems, die als Aufnahmeziel in Frage kommen (nur sichtbare). Wirft ohne Freigabe.
    static func listWindows() async throws -> [CallWindowCandidate] {
        guard CGPreflightScreenCaptureAccess() else { throw MeetingVideoError.noScreenPermission }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows.compactMap { w in
            guard w.windowLayer == 0, let app = w.owningApplication else { return nil }
            return CallWindowCandidate(windowID: w.windowID, bundleID: app.bundleIdentifier, appName: app.applicationName,
                                       title: w.title ?? "", width: w.frame.width, height: w.frame.height, isOnScreen: w.isOnScreen)
        }
    }

    func start(session: MeetingVideoSession, onStop: @escaping @Sendable (String) -> Void) async throws {
        guard CGPreflightScreenCaptureAccess() else { throw MeetingVideoError.noScreenPermission }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.windowID == window.windowID }) else { throw MeetingVideoError.windowGone }
        let config = SCStreamConfiguration()
        // Retina-Pixel, aber höchstens 1080p; Seitenverhältnis des Fensters bleibt (der Compositor setzt es in den 16:9-Rahmen)
        let scale = 2.0
        let k = min(1, Double(MeetingVideo.width) / (w.frame.width * scale), Double(MeetingVideo.height) / (w.frame.height * scale))
        config.width = max(2, Int(w.frame.width * scale * k) / 2 * 2)
        config.height = max(2, Int(w.frame.height * scale * k) / 2 * 2)
        config.scalesToFit = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(MeetingVideo.fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.queueDepth = 5
        config.capturesAudio = false
        let sink = MeetingVideoSink(session: session)
        sink.onStop = onStop
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: config, delegate: sink)
        try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: screenQueue)
        try Task.checkCancellation()
        try await s.startCapture()
        stream = s
        self.sink = sink
    }

    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        sink = nil
    }
}

/// Schreibt eine Meeting-Video-Datei: Quelle (Fenster), Session (24 fps, `ClipWriter`) und die Ton-Zweige der beiden Spuren.
@MainActor
final class MeetingVideoRecorder {
    struct Finished: Equatable { var url: URL; var duration: Double; var frames: Int; var interruption: String? }

    let directory: URL
    let window: CallWindowCandidate
    let tapMic: MeetingVideoAudioTap
    let tapSystem: MeetingVideoAudioTap
    private let session: MeetingVideoSession
    private let source: any MeetingVideoFrameSource
    private(set) var stopReason: String?
    private var stopped = false
    /// Quelle beendet die Aufnahme von außen (Fenster zu, macOS stoppt): Grund, Main-Actor
    var onInterrupted: (@MainActor (String) -> Void)?

    var partialURL: URL { directory.appendingPathComponent(MeetingVideo.partialFileName) }
    var finalURL: URL { directory.appendingPathComponent(MeetingVideo.fileName) }

    init(directory: URL, window: CallWindowCandidate, tapMic: MeetingVideoAudioTap, tapSystem: MeetingVideoAudioTap,
         source: (any MeetingVideoFrameSource)? = nil) throws {
        self.directory = directory
        self.window = window
        self.tapMic = tapMic
        self.tapSystem = tapSystem
        self.source = source ?? ScreenCaptureWindowSource(window: window)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        session = try MeetingVideoSession(url: directory.appendingPathComponent(MeetingVideo.partialFileName), withAudio: true)
    }

    /// Läuft danach, oder wirft und lässt nichts zurück. Ein Abbruch beendet das Schreiben sofort, auch wenn die Quelle noch
    /// startet und schon Bilder liefert. Die Ton-Zweige gehören dann vielleicht schon dem nächsten Video.
    func start() async throws {
        try await withTaskCancellationHandler {
            try await source.start(session: session) { [weak self, session] reason in
                guard !session.isStopped else { return }
                Task { @MainActor in
                    guard let self, !self.stopped, !session.isStopped else { return }
                    self.stopReason = reason
                    self.onInterrupted?(reason)
                }
            }
        } onCancel: { [session] in
            session.cancel()
        }
        if Task.isCancelled {
            stopped = true
            await source.stop()
            throw CancellationError()
        }
        if !stopped {
            tapMic.attach(session); tapSystem.attach(session)
        }
    }

    /// Sperrt Bild- und Tonaufnahme synchron an der Pausengrenze, bevor `source.stop()` zurückkehrt.
    func stopReceiving() {
        stopped = true
        tapMic.attach(nil); tapSystem.attach(nil)
        session.stopReceiving()
    }

    /// Sauber abschließen: Datei zu, Index vorn, Umbenennen in `video.mp4`. Wirft ohne Bild (nichts bleibt liegen).
    func finish() async throws -> Finished {
        stopReceiving()
        await source.stop()
        let r: MeetingVideoSession.Result
        do { r = try await session.finish() } catch {
            try? FileManager.default.removeItem(at: partialURL)
            throw error
        }
        let fm = FileManager.default
        try? fm.removeItem(at: finalURL)
        try fm.moveItem(at: partialURL, to: finalURL)
        return Finished(url: finalURL, duration: r.duration, frames: r.frames, interruption: stopReason)
    }

    func cancel() async {
        stopped = true
        tapMic.attach(nil); tapSystem.attach(nil)
        session.cancel()
        await source.stop()
    }
}
