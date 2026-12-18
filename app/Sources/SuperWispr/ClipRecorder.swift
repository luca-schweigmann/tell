import AVFoundation
import CoreMedia
import ScreenCaptureKit
import TellClips
import TellCore

/// Wandelt beliebige PCM-Puffer (Mikrofon 44,1/48 kHz mono, Systemton 48 kHz stereo non-interleaved) in das eine Format
/// des Mixers: 48 kHz, Stereo, Float32 interleaved. Ein Konverter je Quelle, neu gebaut, wenn das Gerät wechselt.
final class ClipPCMConverter: @unchecked Sendable {
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(ClipAudioMixer.sampleRate),
                                       channels: AVAudioChannelCount(ClipAudioMixer.channels), interleaved: true)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    func convert(_ sb: CMSampleBuffer) -> [Float]? {
        guard let desc = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              let inFormat = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return nil }
        inBuf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: inBuf.mutableAudioBufferList) == noErr
        else { return nil }
        if converter == nil || inputFormat != inFormat {
            converter = AVAudioConverter(from: inFormat, to: output)
            inputFormat = inFormat
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(frames) * output.sampleRate / inFormat.sampleRate + 64)
        let (parts, error) = converter.convertAll(OneShotInput(inBuf), capacity: capacity)
        guard error == nil else { return nil }
        return parts.flatMap { part in
            part.floatChannelData.map { Array(UnsafeBufferPointer(start: $0[0], count: Int(part.frameLength) * ClipAudioMixer.channels)) } ?? []
        }
    }
}

/// Empfänger aller Puffer (ScreenCaptureKit-Queue, Kamera-Queue, Mikrofon-Queue). Hält nur die Session (threadsicher).
final class ClipCaptureSink: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session: ClipRecordingSession
    let startsOnCamera: Bool
    private let lock = NSLock()
    private var started = false
    private let micConverter = ClipPCMConverter()
    private let systemConverter = ClipPCMConverter()
    /// Aufnahme bricht ab (Fenster geschlossen, Display weg, macOS stoppt): Grund an den Main-Actor
    var onStop: (@Sendable (ClipInterruption) -> Void)?
    var onStarted: (@Sendable () -> Void)?

    init(session: ClipRecordingSession, startsOnCamera: Bool) {
        self.session = session
        self.startsOnCamera = startsOnCamera
    }

    /// Die Zeitachse beginnt mit dem ersten echten Bild (kein schwarzer Vorlauf)
    private func startIfNeeded(at host: Double) {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        session.start(atHost: host)
        session.startTicker()
        onStarted?()
    }

    func forceStart() { startIfNeeded(at: ClipRecordingSession.hostNow()) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let pb = sb.imageBuffer else { return }
            session.screen(pb)
            if !startsOnCamera { startIfNeeded(at: sb.presentationTimeStamp.seconds) }
        case .audio:
            if let samples = systemConverter.convert(sb) {
                session.audio(.system, samples: samples, host: sb.presentationTimeStamp.seconds)
            }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStop?(ClipInterruption.from(streamError: error))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            guard let pb = sb.imageBuffer else { return }
            session.camera(pb, host: sb.presentationTimeStamp.seconds)
            if startsOnCamera { startIfNeeded(at: sb.presentationTimeStamp.seconds) }
        } else if output is AVCaptureAudioDataOutput {
            if let samples = micConverter.convert(sb) {
                session.audio(.microphone, samples: samples, host: sb.presentationTimeStamp.seconds)
            }
        }
    }
}

/// Eine echte Clip-Aufnahme: ScreenCaptureKit (Display, Fenster oder Bereich, optional Systemton, Tell selbst ausgeschlossen),
/// `AVCaptureSession` für Kamera und Mikrofon (eine Sitzung, eine Uhr), alles in eine `ClipRecordingSession`.
@MainActor
final class ClipRecorder {
    struct Plan {
        var source: ClipSource
        /// Aufnahmefläche in globalen CG-Koordinaten (für Markierungen, Klicks, Kamera-Vorschau)
        var captureRect: CGRect
        var width: Int
        var height: Int
        var pointScale: CGFloat
        var audio: ClipAudio
        var camera: CameraBoxLayout?
        var profile: MeetingPrivacyProfile
        var autoZoom: Bool
        var title: String?
    }

    enum RecorderError: Error, CustomStringConvertible {
        case noScreenPermission, sourceGone, cameraDenied
        var description: String {
            switch self {
            case .noScreenPermission: "Bildschirmaufnahme ist nicht erlaubt"
            case .sourceGone: "Fenster oder Display nicht mehr da"
            case .cameraDenied: "Kamera ist nicht erlaubt oder nicht angeschlossen"
            }
        }
    }

    /// Ohne Kamerabild so lange (s) gilt die Kamera als weg (Kabel gezogen, Zugriff entzogen, Gerät hängt)
    static let cameraStallTimeout = 2.5

    let plan: Plan
    let session: ClipRecordingSession
    private let sink: ClipCaptureSink
    private var stream: SCStream?
    private(set) var captureSession: AVCaptureSession?
    private let videoQueue = DispatchQueue(label: "tell.clips.camera", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "tell.clips.mic", qos: .userInteractive)
    private let screenQueue = DispatchQueue(label: "tell.clips.screen", qos: .userInteractive)
    private var fallbackStart: Task<Void, Never>?
    /// laufende Vorschau-Sitzung der Kamera (Bubble), falls vorhanden
    private let cameraFeed: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []
    /// Kamera fiel aus, Bildschirm und Ton laufen weiter (Main-Actor: Bubble ausblenden, ruhiger Hinweis)
    var onCameraLost: (@MainActor () -> Void)?

    init(plan: Plan, cameraFeed: AVCaptureSession?, store: ClipStore = .standard) throws {
        self.plan = plan
        self.cameraFeed = cameraFeed
        let config = ClipRecordingSession.Configuration(width: plan.width, height: plan.height, source: plan.source, audio: plan.audio,
                                                        camera: plan.camera, profile: plan.profile, pointScale: plan.pointScale,
                                                        realtime: true, autoZoomOnClick: plan.autoZoom, title: plan.title,
                                                        cameraStallTimeout: plan.camera == nil ? nil : Self.cameraStallTimeout)
        session = try ClipRecordingSession(configuration: config, store: store)
        sink = ClipCaptureSink(session: session, startsOnCamera: plan.source.kind == .camera)
    }

    var onStop: (@Sendable (ClipInterruption) -> Void)? {
        get { sink.onStop }
        set { sink.onStop = newValue }
    }

    func start() async throws {
        if plan.source.includesScreen { try await startScreen() }
        try startCaptureSession()
        watchCamera()
        // statischer Inhalt liefert evtl. kein neues Bild: spätestens nach 0,6 s läuft die Uhr trotzdem
        let sink = sink
        fallbackStart = Task.detached {
            try? await Task.sleep(for: .milliseconds(600))
            sink.forceStart()
        }
    }

    private func startScreen() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw RecorderError.noScreenPermission }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let config = SCStreamConfiguration()
        config.width = plan.width
        config.height = plan.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.queueDepth = 6
        config.capturesAudio = plan.audio.systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = ClipAudioMixer.sampleRate
        config.channelCount = ClipAudioMixer.channels
        let filter: SCContentFilter
        switch plan.source {
        case .window(let id, _, _):
            guard let w = content.windows.first(where: { $0.windowID == id }) else { throw RecorderError.sourceGone }
            filter = SCContentFilter(desktopIndependentWindow: w)
        case .display(let id):
            guard let d = content.displays.first(where: { $0.displayID == id }) else { throw RecorderError.sourceGone }
            filter = SCContentFilter(display: d, excludingApplications: me, exceptingWindows: [])
        case .region(let id, let rect):
            guard let d = content.displays.first(where: { $0.displayID == id }) else { throw RecorderError.sourceGone }
            filter = SCContentFilter(display: d, excludingApplications: me, exceptingWindows: [])
            config.sourceRect = rect
        case .cameraOnly:
            return
        }
        let s = SCStream(filter: filter, configuration: config, delegate: sink)
        try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: screenQueue)
        if plan.audio.systemAudio { try s.addStreamOutput(sink, type: .audio, sampleHandlerQueue: audioQueue) }
        try await s.startCapture()
        stream = s
    }

    /// Kamera läuft schon für die Vorschau-Bubble (`cameraFeed`): dieselbe Sitzung bekommt Bild- und Mikrofon-Ausgang,
    /// so teilen sich Kamera und Stimme eine Uhr und das Gerät wird nicht doppelt geöffnet.
    private func startCaptureSession() throws {
        let wantsCamera = plan.camera != nil
        guard wantsCamera || plan.audio.microphone else { return }
        let cs = cameraFeed ?? AVCaptureSession()
        cs.beginConfiguration()
        if wantsCamera {
            if cs.inputs.isEmpty, AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
               let cam = Self.cameraDevice(), let input = try? AVCaptureDeviceInput(device: cam), cs.canAddInput(input) {
                cs.addInput(input)
                if cs.canSetSessionPreset(.hd1280x720) { cs.sessionPreset = .hd1280x720 }
            }
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(sink, queue: videoQueue)
            if cs.canAddOutput(out) { cs.addOutput(out) }
        }
        if plan.audio.microphone, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = Self.microphoneDevice(), let input = try? AVCaptureDeviceInput(device: mic), cs.canAddInput(input) {
            cs.addInput(input)
            let out = AVCaptureAudioDataOutput()
            out.setSampleBufferDelegate(sink, queue: audioQueue)
            if cs.canAddOutput(out) { cs.addOutput(out) }
        }
        cs.commitConfiguration()
        // Kamera gewünscht, aber kein Gerät oder kein Zugriff: Nur-Kamera geht nicht, sonst ohne Kamera weiter
        if wantsCamera, !cs.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.video) == true }) {
            if plan.source.kind == .camera { throw RecorderError.cameraDenied }
            session.cameraLost()
            Task { @MainActor [weak self] in self?.onCameraLost?() }
        }
        if !cs.isRunning {
            let box = UncheckedSendableBox(cs)
            videoQueue.async { box.value.startRunning() }
        }
        captureSession = cs
    }

    static func cameraDevice() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        return devices.first { $0.deviceType == .builtInWideAngleCamera } ?? devices.first
    }

    /// Rein, testbar: Clip-Mikrospur nutzt wie Diktat und Meetings denselben `CaptureRoute`-Entscheider.
    static func microphoneChoice(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                                 avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        CaptureRoute.resolve(for: .clips, preferredUID: preferredUID, devices: devices,
                             systemDefault: systemDefault, avoidBluetooth: avoidBluetooth)
    }

    /// Reine Zuordnung der gemeinsamen Route zum AVFoundation-Gerät (testbar): gewählte UID.
    static func microphoneUID(_ choice: AudioDevices.Choice) -> String? { choice.device?.uid }

    /// Dasselbe Mikrofon wie bei Diktat und Meetings über den gemeinsamen `CaptureRoute`-Entscheider:
    /// explizit gewählt → USB/kabelgebunden → Built-in → Bluetooth nur als letzter Ausweg. Nie ungeprüft den
    /// Systemstandard öffnen, sonst schaltet ein AirPods-Standard wieder ins Telefonprofil (HFP).
    static func microphoneDevice(choice: AudioDevices.Choice = CaptureRoute.current(for: .clips)) -> AVCaptureDevice? {
        if let uid = microphoneUID(choice), let d = AVCaptureDevice(uniqueID: uid) { return d }
        if let name = choice.device?.name {
            let types: [AVCaptureDevice.DeviceType] = [.builtInMicrophone, .externalUnknown]
            let all = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices
            if let d = all.first(where: { $0.localizedName == name }) { return d }
            // Gewählte/geschützte Nicht-Blauzahn-Quelle fehlt in AVFoundation: lieber keinen falschen Bluetooth-Eingang öffnen
            if choice.device?.bluetooth == false { return nil }
        }
        if choice.device?.bluetooth == true || choice.device == nil { return AVCaptureDevice.default(for: .audio) }
        return nil
    }

    /// Kamera abgezogen oder Sitzung mit Laufzeitfehler: sofort ohne Kamera weiter (der Stall-Wächter der Session fängt
    /// alles Übrige, etwa eine hängende Kamera ohne Meldung). Die Session meldet den Ausfall genau einmal.
    private func watchCamera() {
        guard plan.camera != nil, let cs = captureSession else { return }
        session.onCameraLost = { [weak self] _ in Task { @MainActor in self?.onCameraLost?() } }
        let camera = cs.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device }.first { $0.hasMediaType(.video) }
        let session = session
        let nc = NotificationCenter.default
        if let camera {
            observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: camera, queue: nil) { _ in
                session.cameraLost()
            })
        }
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: cs, queue: nil) { _ in
            session.cameraLost()
        })
    }

    private func unwatch() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        session.onCameraLost = nil
    }

    /// `interruption`: Quelle weg oder macOS hat gestoppt; derselbe saubere Abschluss, Clip als Teilaufnahme
    func stop(interruption: ClipInterruption? = nil) async throws -> ClipPackage {
        fallbackStart?.cancel()
        unwatch()
        if let stream { try? await stream.stopCapture() }
        stream = nil
        captureSession?.stopRunning()
        captureSession = nil
        return try await session.finish(interruption: interruption)
    }

    func cancel() async {
        fallbackStart?.cancel()
        unwatch()
        if let stream { try? await stream.stopCapture() }
        stream = nil
        captureSession?.stopRunning()
        captureSession = nil
        session.cancel()
    }
}

struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
