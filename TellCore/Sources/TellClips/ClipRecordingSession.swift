import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import TellCore

/// Verpackt nicht-Sendable CoreVideo-Puffer für den Weg auf die Session-Queue (der Puffer wird danach nur dort gelesen).
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

/// Eine laufende Clip-Aufnahme: Bildschirm-, Kamera- und Tonpuffer kommen von beliebigen Threads, alles Weitere passiert auf
/// einer seriellen Queue. Ein fester Bildtakt (30 fps) setzt das jeweils letzte Bildschirm- und Kamerabild mit der Zeichnung
/// zusammen: auch bei unbewegtem Fenster laufen Kamera und Stift weiter. Ton wird nach Zeitstempel gemischt und nie verworfen.
/// Die Oberfläche bekommt nur Zustandsdaten (`onTick`).
public final class ClipRecordingSession: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var width: Int
        public var height: Int
        public var fps: Int
        public var source: ClipSource
        public var audio: ClipAudio
        /// nil = ohne Kamera
        public var camera: CameraBoxLayout?
        public var profile: MeetingPrivacyProfile
        /// Ausgabepixel pro Bildschirmpunkt (Strichstärke, Kamerarand)
        public var pointScale: CGFloat
        /// false = Test/Synthese: kein Echtzeit-Encoder, Writer wartet statt Bilder zu verwerfen
        public var realtime: Bool
        public var mirrorCamera: Bool
        public var autoZoomOnClick: Bool
        public var title: String?
        /// Kommt so lange (s) kein Kamerabild, gilt die Kamera als weg (abgezogen, verweigert, hängt). `nil` = nie (Synthese).
        public var cameraStallTimeout: Double?

        public init(width: Int, height: Int, fps: Int = 30, source: ClipSource, audio: ClipAudio, camera: CameraBoxLayout?,
                    profile: MeetingPrivacyProfile, pointScale: CGFloat = 2, realtime: Bool = true, mirrorCamera: Bool = true,
                    autoZoomOnClick: Bool = false, title: String? = nil, cameraStallTimeout: Double? = nil) {
            self.cameraStallTimeout = cameraStallTimeout
            self.width = width
            self.height = height
            self.fps = fps
            self.source = source
            self.audio = audio
            var cam = camera
            if source.kind == .camera {
                cam = cam ?? CameraBoxLayout()
                cam?.fullscreen = true
            }
            self.camera = cam
            self.profile = profile
            self.pointScale = pointScale
            self.realtime = realtime
            self.mirrorCamera = mirrorCamera
            self.autoZoomOnClick = autoZoomOnClick
            self.title = title
        }
    }

    public struct Tick: Sendable, Equatable {
        public var time: Double
        public var videoFrames: Int
        public var droppedFrames: Int
        public var lateAudioFrames: Int64
    }

    public let id: UUID
    public let configuration: Configuration
    public let store: ClipStore
    public let partialURL: URL
    public var hardwareEncoder: Bool { writer.hardwareRequired }
    public var usesMetal: Bool { compositor.usesMetal }
    /// läuft auf der Session-Queue; die Oberfläche hüpft selbst auf den Main-Actor
    public var onTick: (@Sendable (Tick) -> Void)?
    /// Kamera fiel während der Aufnahme aus (Clip-Zeit in s); läuft auf der Session-Queue, einmal pro Aufnahme.
    /// Setzen, Löschen und Aufrufen laufen alle über die Session-Queue: nach `onCameraLost = nil` kommt kein Aufruf mehr.
    public var onCameraLost: (@Sendable (Double) -> Void)? {
        get { onQueue { cameraLostHandler } }
        set { onQueue { cameraLostHandler = newValue } }
    }

    public enum FinishError: Error, Equatable, CustomStringConvertible {
        /// Nicht einmal das Ersatzbild ließ sich schreiben: keine MP4 statt einer kaputten
        case noFrames
        public var description: String { "Aufnahme ohne ein einziges Bild, kein Clip entstanden" }
    }

    private let queue = DispatchQueue(label: "tell.clips.session", qos: .userInteractive)
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()
    private var cameraLostHandler: (@Sendable (Double) -> Void)?
    /// nur Tests: Ersatzbild beim Stopp vor dem ersten Bild schlägt fehl (Pool leer, `append` = false)
    var failFallbackFrameForTesting = false
    private let writer: ClipWriter
    private let compositor: ClipCompositor
    private var clock = ClipClock()
    private var gate: ClipFrameGate
    private var mixer = ClipAudioMixer()
    private var voiceMixer: ClipAudioMixer
    private var voiceTail: [Float] = []
    private var voice: [Int16] = []
    private var latestScreen: CVPixelBuffer?
    private var latestCamera: CVPixelBuffer?
    private var cameraTrack: ClipCameraTrack?
    private var drawing = ClipDrawingTrack()
    private var clicks: [ClickEvent] = []
    private var cursor: [CursorSample] = []
    private var lastFrameTime: Double = -1
    private var lastFrame: ClipCompositor.Frame?
    private var thumbnail: CGImage?
    private var finished = false
    private var timer: DispatchSourceTimer?
    private var lastTickReport: Double = -1
    private var lastCameraHost: Double?
    private var cameraLostAt: Double?

    /// erstes Vorschaubild nach so vielen Sekunden (die erste halbe Sekunde ist oft noch leer)
    public static let thumbnailAt: Double = 0.8

    public var canvas: CGSize { CGSize(width: configuration.width, height: configuration.height) }

    public init(configuration: Configuration, store: ClipStore = .standard, id: UUID = UUID()) throws {
        self.id = id
        self.configuration = configuration
        self.store = store
        partialURL = try store.makePartial(id: id, profile: configuration.profile)
        writer = try ClipWriter(url: partialURL.appendingPathComponent(ClipPackage.videoName), width: configuration.width,
                                height: configuration.height, fps: configuration.fps, audio: !configuration.audio.isSilent,
                                realtime: configuration.realtime)
        compositor = ClipCompositor(width: configuration.width, height: configuration.height, pointScale: configuration.pointScale)
        compositor.mirrorCamera = configuration.mirrorCamera
        gate = ClipFrameGate(fps: configuration.fps)
        // live warten wir auf langsamere Tonquellen; offline liegt aller Ton schon vor dem Bild vor
        let latency = configuration.realtime ? 0.2 : 0
        mixer = ClipAudioMixer(latency: latency)
        var vm = ClipAudioMixer(latency: latency)
        vm.gains = [.microphone: 1, .system: 0]
        voiceMixer = vm
        cameraTrack = configuration.camera.map { ClipCameraTrack(initial: $0.clamped(in: CGSize(width: configuration.width, height: configuration.height))) }
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))
        // Manifest sofort: eine abgebrochene Aufnahme ist nach einem Absturz wieder auffindbar
        try store.writeManifest(baseManifest(state: .recording), in: partialURL)
    }

    /// auf der Session-Queue ausführen; schon auf ihr (etwa aus einem Callback) direkt, ohne Deadlock
    private func onQueue<T>(_ work: () -> T) -> T {
        DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(self) ? work() : queue.sync(execute: work)
    }

    public static func hostNow() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private func baseManifest(state: ClipState) -> ClipManifest {
        ClipManifest(id: id, duration: max(0, lastFrameTime + 1 / Double(configuration.fps)), pixelWidth: configuration.width,
                     pixelHeight: configuration.height, fps: configuration.fps, source: configuration.source, audio: configuration.audio,
                     camera: cameraTrack, drawing: drawing, markers: drawing.markers, clicks: clicks, cursor: cursor,
                     profile: configuration.profile, state: state, transcript: configuration.audio.microphone ? .pending : .none,
                     autoZoomOnClick: configuration.autoZoomOnClick, title: configuration.title)
    }

    // MARK: Eingänge (beliebiger Thread)

    public func start(atHost host: Double = ClipRecordingSession.hostNow()) {
        queue.sync { clock.start(at: host) }
    }

    public func screen(_ buffer: CVPixelBuffer) {
        let box = UncheckedBox(value: buffer)
        queue.async { self.latestScreen = box.value }
    }

    public func camera(_ buffer: CVPixelBuffer, host: Double = ClipRecordingSession.hostNow()) {
        let box = UncheckedBox(value: buffer)
        queue.async {
            guard self.cameraLostAt == nil else { return }
            self.latestCamera = box.value
            self.lastCameraHost = host
        }
    }

    /// Kamera ist weg (abgezogen, Zugriff entzogen, Gerät hängt): ab jetzt ohne Kamera weiter, kein eingefrorenes Bild.
    /// Bildschirm und Ton laufen unverändert; ein Nur-Kamera-Clip zeigt die ruhige Obsidian-Fläche.
    public func cameraLost(host: Double = ClipRecordingSession.hostNow()) {
        queue.async { self.markCameraLost(at: self.clock.time(forHost: host) ?? 0) }
    }

    public var isCameraLost: Bool { queue.sync { cameraLostAt != nil } }

    private func markCameraLost(at t: Double) {
        guard cameraTrack != nil, cameraLostAt == nil, !finished else { return }
        cameraLostAt = t
        latestCamera = nil
        cameraTrack?.end(at: t)
        cameraLostHandler?(t)
    }

    /// Ton (48 kHz, Stereo, Float32 interleaved) mit Host-Zeit des ersten Samples
    public func audio(_ source: ClipAudioMixer.Source, samples: [Float], host: Double) {
        queue.async {
            guard !self.finished, let origin = self.clock.origin else { return }
            if source == .microphone, !self.configuration.audio.microphone { return }
            if source == .system, !self.configuration.audio.systemAudio { return }
            self.mixer.push(source, samples: samples, at: host - origin)
            if source == .microphone { self.voiceMixer.push(.microphone, samples: samples, at: host - origin) }
        }
    }

    public func setCameraLayout(_ layout: CameraBoxLayout, animated: Bool, host: Double = ClipRecordingSession.hostNow()) {
        queue.async {
            guard self.cameraTrack != nil else { return }
            let t = self.clock.time(forHost: host) ?? 0
            self.cameraTrack?.set(layout.clamped(in: self.canvas), at: t, animated: animated)
        }
    }

    public var cameraLayout: CameraBoxLayout? { queue.sync { cameraTrack?.current } }

    public func setMarks(_ marks: [ClipMark], host: Double = ClipRecordingSession.hostNow()) {
        queue.async {
            let t = self.clock.time(forHost: host) ?? 0
            self.drawing.record(marks, at: t)
        }
    }

    public func click(at point: CGPoint, button: ClickEvent.Button = .left, host: Double = ClipRecordingSession.hostNow()) {
        queue.async {
            guard let t = self.clock.time(forHost: host) else { return }
            self.clicks.append(ClickEvent(time: t, point: point, button: button))
        }
    }

    public func cursor(at point: CGPoint, host: Double = ClipRecordingSession.hostNow()) {
        queue.async {
            guard let t = self.clock.time(forHost: host) else { return }
            if let last = self.cursor.last, t - last.time < 1.0 / 60 || last.point == point { return }
            self.cursor.append(CursorSample(time: t, point: point))
        }
    }

    // MARK: Takt

    /// Ein Ausgabebild zur Host-Zeit `host` (live vom Timer, im Test direkt aufgerufen)
    public func tick(host: Double) {
        queue.sync { renderTick(host: host) }
    }

    public func startTicker() {
        queue.sync {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = 1 / Double(configuration.fps)
            t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.renderTick(host: ClipRecordingSession.hostNow()) }
            timer = t
            t.resume()
        }
    }

    private func renderTick(host: Double) {
        guard !finished, let t = clock.time(forHost: host) else { return }
        checkCameraStall(host: host, t: t)
        guard let index = gate.admit(t) else { return }
        let ft = gate.time(ofFrame: index)
        let frame = ClipCompositor.Frame(
            screen: configuration.source.includesScreen ? latestScreen : nil,
            camera: cameraTrack == nil || cameraLostAt != nil ? nil : latestCamera,
            cameraState: cameraTrack?.state(at: ft, canvas: canvas),
            marks: drawing.marks(at: ft))
        // Ton zuerst: der Writer verschachtelt Spuren und nimmt sonst kein weiteres Bild an
        pumpAudio(upTo: t, flush: false)
        if let out = writer.makePixelBuffer() {
            compositor.render(frame, into: out)
            writer.appendVideo(out, at: ft)
        }
        lastFrameTime = ft
        lastFrame = frame
        if thumbnail == nil, ft >= Self.thumbnailAt { thumbnail = compositor.thumbnail(frame) }
        if let onTick, ft - lastTickReport >= 0.25 {
            lastTickReport = ft
            onTick(Tick(time: ft, videoFrames: writer.videoFrames, droppedFrames: writer.droppedVideoFrames + gate.dropped,
                        lateAudioFrames: mixer.lateFramesDropped))
        }
    }

    /// Kein neues Kamerabild seit `cameraStallTimeout`: Kamera gilt als weg (statt eines eingefrorenen Gesichts im Video)
    private func checkCameraStall(host: Double, t: Double) {
        guard let timeout = configuration.cameraStallTimeout, cameraTrack != nil, cameraLostAt == nil,
              let origin = clock.origin else { return }
        let last = max(lastCameraHost ?? origin, origin)
        // ab jetzt ohne Kamera: bis hierher stand das letzte Bild im Video, das Manifest sagt die Wahrheit
        if host - last > timeout { markCameraLost(at: t) }
    }

    private func pumpAudio(upTo t: Double, flush: Bool) {
        guard writer.hasAudio else { return }
        let mixed = flush ? mixer.flush(upTo: t) : mixer.pull(upTo: t)
        if !mixed.samples.isEmpty { writer.appendAudio(mixed.samples, startFrame: mixed.startFrame) }
        guard configuration.audio.microphone else { return }
        let v = flush ? voiceMixer.flush(upTo: t) : voiceMixer.pull(upTo: t)
        voiceTail += v.samples
        let usable = (voiceTail.count / (ClipAudioMixer.channels * 3)) * ClipAudioMixer.channels * 3
        guard usable > 0 else { return }
        voice += ClipAudioMixer.voice16k(fromStereo48k: Array(voiceTail[0..<usable]))
        voiceTail.removeFirst(usable)
    }

    // MARK: Ende

    /// Aufnahme abschließen: Ton bis zum letzten Bild, Datei schließen, Sprachspur, Vorschaubild, Manifest, atomar sichtbar.
    /// `interruption` (Fenster zu, Display weg, macOS stoppt): derselbe saubere Abschluss, der Clip landet als Teilaufnahme
    /// mit lesbarem Grund im Verlauf. Stopp vor dem ersten Bild (Doppelklick, < 1 Bild): genau ein Bild bei 0, nie eine
    /// leere Spur, die `AVAssetWriter` nicht schließen kann.
    /// Schlägt selbst das Ersatzbild fehl (kein Puffer, `append` = false): `FinishError.noFrames`, keine 0-Bild-MP4.
    public func finish(interruption: ClipInterruption? = nil) async throws -> ClipPackage {
        let end: Double? = queue.sync {
            timer?.cancel()
            timer = nil
            finished = true
            if writer.videoFrames == 0 { renderFirstFrameForEmptyClip() }
            guard writer.videoFrames > 0 else { return nil }
            let end = max(0, lastFrameTime + 1 / Double(configuration.fps))
            pumpAudio(upTo: end, flush: true)
            if thumbnail == nil, let lastFrame { thumbnail = compositor.thumbnail(lastFrame) }
            return end
        }
        guard let end else {
            writer.cancel()
            try? store.writeManifest(baseManifest(state: .partial(reason: FinishError.noFrames.description)), in: partialURL)
            throw FinishError.noFrames
        }
        do {
            try await writer.finish(endTime: end)
        } catch {
            try? store.writeManifest(baseManifest(state: .partial(reason: "\(error)")), in: partialURL)
            throw error
        }
        let manifest: ClipManifest = queue.sync {
            if configuration.audio.microphone, !voice.isEmpty {
                _ = try? WavWriter.write(samples: voice, to: partialURL.appendingPathComponent(ClipPackage.voiceName))
            }
            if let thumbnail { ClipThumbnail.writeJPEG(thumbnail, to: partialURL.appendingPathComponent(ClipPackage.thumbnailName)) }
            var m = baseManifest(state: interruption.map { .partial(reason: $0.reason) } ?? .ready)
            m.duration = end
            m.trim = ClipTrim(duration: end)
            if voice.isEmpty { m.transcript = .none }
            return m
        }
        return try store.finalize(partial: partialURL, manifest: manifest)
    }

    /// Ein einziges Bild bei t = 0 aus dem, was da ist (letzter Bildschirm, Kamera, Zeichnung; sonst Obsidian)
    private func renderFirstFrameForEmptyClip() {
        let visible = cameraTrack != nil && cameraLostAt == nil
        let frame = ClipCompositor.Frame(
            screen: configuration.source.includesScreen ? latestScreen : nil,
            camera: visible ? latestCamera : nil,
            cameraState: cameraTrack?.state(at: 0, canvas: canvas),
            marks: drawing.marks(at: 0))
        guard !failFallbackFrameForTesting, let out = writer.makePixelBuffer() else { return }
        compositor.render(frame, into: out)
        if writer.appendVideo(out, at: 0) {
            lastFrameTime = 0
            lastFrame = frame
        }
    }

    /// Abbrechen: nichts bleibt liegen
    public func cancel() {
        queue.sync {
            timer?.cancel()
            timer = nil
            finished = true
            writer.cancel()
        }
        try? FileManager.default.removeItem(at: partialURL)
    }
}

public enum ClipThumbnail {
    /// JPEG im Speicher (Poster für den Share-Link)
    public static func jpegData(_ image: CGImage, quality: Double = 0.82) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) && data.length > 0 ? data as Data : nil
    }

    @discardableResult
    public static func writeJPEG(_ image: CGImage, to url: URL, quality: Double = 0.82) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    public static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}
