import CoreGraphics
import Foundation
import TellCore

/// Was ein Clip aufnimmt. Rechtecke in Displaypunkten, Ursprung oben links am jeweiligen Display.
public enum ClipSource: Codable, Sendable, Equatable {
    case display(displayID: UInt32)
    case window(windowID: UInt32, title: String, bundleID: String?)
    case region(displayID: UInt32, rect: CGRect)
    case cameraOnly

    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        case display, window, region, camera
        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .display: "Bildschirm"
            case .window: "Fenster"
            case .region: "Bereich"
            case .camera: "Nur Kamera"
            }
        }

        public var systemImage: String {
            switch self {
            case .display: "display"
            case .window: "macwindow"
            case .region: "rectangle.dashed"
            case .camera: "person.crop.square"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .display: .display
        case .window: .window
        case .region: .region
        case .cameraOnly: .camera
        }
    }

    public var includesScreen: Bool { kind != .camera }
}

/// Tonquellen. Systemton kommt aus demselben ScreenCaptureKit-Stream wie das Bild (eine Uhr, kein zweiter Tap).
public struct ClipAudio: Codable, Sendable, Equatable {
    public var microphone: Bool
    public var systemAudio: Bool
    public init(microphone: Bool = true, systemAudio: Bool = false) {
        self.microphone = microphone
        self.systemAudio = systemAudio
    }
    public var isSilent: Bool { !microphone && !systemAudio }
}

/// Lebenszyklus eines Clip-Pakets: erst nach sauberem Abschluss spielbar.
public enum ClipState: Codable, Sendable, Equatable {
    case recording
    case ready
    /// Aufnahme brach ab (Platte voll, Ruhezustand, Gerät weg): Datei soweit vorhanden, Grund lesbar
    case partial(reason: String)
}

public enum ClipTranscriptState: String, Codable, Sendable, Equatable {
    /// kein Mikrofon, nichts zu erkennen
    case none
    /// Sprachspur liegt bereit, lokale Erkennung läuft nachgelagert
    case pending
    case ready
    /// kein lokales Modell da: der Clip bleibt voll nutzbar
    case unavailable
}

/// Manifest eines Clip-Pakets (`manifest.json`). `allowCloudUpload` wird nie gelesen, immer aus dem Profil berechnet:
/// ein geändertes Manifest kann einen POINT-/Kunden-Clip nicht entsperren.
public struct ClipManifest: Codable, Sendable, Equatable, Identifiable {
    public static let currentSchema = 1

    public var schema: Int
    public var id: UUID
    public var createdAt: Date
    public var duration: Double
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var fps: Int
    public var source: ClipSource
    public var audio: ClipAudio
    public var camera: ClipCameraTrack?
    public var drawing: ClipDrawingTrack
    public var trim: ClipTrim
    public var markers: [FrameMarker]
    public var clicks: [ClickEvent]
    public var cursor: [CursorSample]
    public var profile: MeetingPrivacyProfile
    public var state: ClipState
    public var transcript: ClipTranscriptState
    /// Export-Schalter: Kamerafahrt auf Mausklicks beim Teilen (das Original bleibt unverändert)
    public var autoZoomOnClick: Bool
    /// Export-Look beim Teilen (Studio-Fläche, Schatten, Cursor-Halo, Klick-Ringe); `.original` = unverändert
    public var studioStyle: ClipStudioStyle
    public var title: String?

    public var allowCloudUpload: Bool { ClipSharePolicy(profile: profile).allowCloudUpload }
    public var policy: ClipSharePolicy { ClipSharePolicy(profile: profile) }
    public var isPlayable: Bool { state == .ready || (state != .recording && duration > 0) }

    public init(id: UUID = UUID(), createdAt: Date = Date(), duration: Double = 0, pixelWidth: Int, pixelHeight: Int, fps: Int = 30,
                source: ClipSource, audio: ClipAudio, camera: ClipCameraTrack? = nil, drawing: ClipDrawingTrack = ClipDrawingTrack(),
                markers: [FrameMarker] = [], clicks: [ClickEvent] = [], cursor: [CursorSample] = [],
                profile: MeetingPrivacyProfile, state: ClipState = .recording, transcript: ClipTranscriptState = .none,
                autoZoomOnClick: Bool = false, studioStyle: ClipStudioStyle = .original, title: String? = nil) {
        self.schema = Self.currentSchema
        self.id = id
        self.createdAt = createdAt
        self.duration = duration
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fps = fps
        self.source = source
        self.audio = audio
        self.camera = camera
        self.drawing = drawing
        self.trim = ClipTrim(duration: duration)
        self.markers = markers
        self.clicks = clicks
        self.cursor = cursor
        self.profile = profile
        self.state = state
        self.transcript = transcript
        self.autoZoomOnClick = autoZoomOnClick
        self.studioStyle = studioStyle
        self.title = title
    }

    private enum CodingKeys: String, CodingKey {
        case schema, id, createdAt, duration, pixelWidth, pixelHeight, fps, source, audio, camera, drawing, trim, markers, clicks
        case cursor, profile, state, transcript, autoZoomOnClick, studioStyle, title, allowCloudUpload
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        duration = try c.decode(Double.self, forKey: .duration)
        pixelWidth = try c.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try c.decode(Int.self, forKey: .pixelHeight)
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 30
        source = try c.decode(ClipSource.self, forKey: .source)
        audio = try c.decode(ClipAudio.self, forKey: .audio)
        camera = try c.decodeIfPresent(ClipCameraTrack.self, forKey: .camera)
        drawing = try c.decodeIfPresent(ClipDrawingTrack.self, forKey: .drawing) ?? ClipDrawingTrack()
        trim = try c.decode(ClipTrim.self, forKey: .trim)
        markers = try c.decodeIfPresent([FrameMarker].self, forKey: .markers) ?? []
        clicks = try c.decodeIfPresent([ClickEvent].self, forKey: .clicks) ?? []
        cursor = try c.decodeIfPresent([CursorSample].self, forKey: .cursor) ?? []
        profile = try c.decode(MeetingPrivacyProfile.self, forKey: .profile)
        state = try c.decode(ClipState.self, forKey: .state)
        transcript = try c.decodeIfPresent(ClipTranscriptState.self, forKey: .transcript) ?? .none
        autoZoomOnClick = try c.decodeIfPresent(Bool.self, forKey: .autoZoomOnClick) ?? false
        // unbekannter Look (neuere Version) fällt auf das Original zurück, statt das Manifest unlesbar zu machen
        studioStyle = (try? c.decodeIfPresent(ClipStudioStyle.self, forKey: .studioStyle)) ?? .original
        title = try c.decodeIfPresent(String.self, forKey: .title)
        // `allowCloudUpload` steht nur zur Information für Leser (MCP, Ben) im JSON und wird bewusst ignoriert
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(id, forKey: .id)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(duration, forKey: .duration)
        try c.encode(pixelWidth, forKey: .pixelWidth)
        try c.encode(pixelHeight, forKey: .pixelHeight)
        try c.encode(fps, forKey: .fps)
        try c.encode(source, forKey: .source)
        try c.encode(audio, forKey: .audio)
        try c.encodeIfPresent(camera, forKey: .camera)
        try c.encode(drawing, forKey: .drawing)
        try c.encode(trim, forKey: .trim)
        try c.encode(markers, forKey: .markers)
        try c.encode(clicks, forKey: .clicks)
        try c.encode(cursor, forKey: .cursor)
        try c.encode(profile, forKey: .profile)
        try c.encode(state, forKey: .state)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(autoZoomOnClick, forKey: .autoZoomOnClick)
        try c.encode(studioStyle, forKey: .studioStyle)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(allowCloudUpload, forKey: .allowCloudUpload)
    }

    /// Titel im Verlauf: eigener Titel, sonst Quelle
    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        switch source {
        case .window(_, let title, _) where !title.isEmpty: return title
        default: return source.kind == .camera ? "Kamera-Clip" : "Bildschirm-Clip"
        }
    }

    /// `1:24` bzw. `12:03` (Länge des getrimmten Ausschnitts)
    public static func durationText(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}
