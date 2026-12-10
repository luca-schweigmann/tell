import Foundation
import TellCore

/// Optionale Video-Aufnahme eines Meetings (nur das Call-Fenster, lokal, nie Vollbild): Namen, Frist und Fenster-Wahl.
/// Das Video liegt neben dem Audio unter `data/meetings/audio/<profil>/<id>/video.mp4` und folgt dem Audio-Ordner
/// beim nachträglichen Schützen und beim Löschen des Meetings.
public enum MeetingVideo {
    public static let fileName = "video.mp4"
    /// So lange die Aufnahme läuft; erst ein sauberer Abschluss (Index vorn) benennt in `video.mp4` um.
    public static let partialFileName = "video.part.mp4"
    public static let defaultRetentionDays = 30
    public static let width = 1920
    public static let height = 1080
    public static let fps = 24
    /// ~3,5 Mbit/s: Gesichter und Folien bleiben lesbar, eine Stunde bleibt unter 1,6 GB
    public static let bitrate = 3_500_000
}

extension Meeting {
    /// Liegt (laut Journal) ein fertiges Video zu diesem Meeting?
    public var hasVideo: Bool { videoFileName != nil }

    /// Video darf in TellClips geöffnet werden: nur mit Datei und nur in Profilen ohne Export-Sperre.
    public var canExportVideoToClips: Bool { hasVideo && profile.canExportVideoToClips }

    public func videoIsExpired(at now: Date) -> Bool {
        guard hasVideo, let e = videoExpiresAt else { return false }
        return e <= now
    }

    /// Ablauf ab `base`: die gewählte Frist (Standard 30 Tage); in Profilen, in denen Video gar nicht entstehen dürfte
    /// (POINT/Kunde, später strenger gestellt), höchstens die Audio-Frist des Profils.
    public func videoExpiry(from base: Date) -> Date {
        let days = TimeInterval(max(1, videoRetentionDays ?? MeetingVideo.defaultRetentionDays)) * 86_400
        let limit = profile.allowsMeetingVideo ? days : min(days, profile.capabilities.audioRetention)
        return base.addingTimeInterval(limit)
    }

    /// Fertiges Video eintragen: Ablauf zählt ab Ende der Aufnahme.
    public mutating func attachVideo(retentionDays: Int? = nil, finishedAt: Date) {
        videoFileName = MeetingVideo.fileName
        if let retentionDays { videoRetentionDays = retentionDays }
        videoExpiresAt = videoExpiry(from: finishedAt)
    }

    public mutating func clearVideo() {
        videoFileName = nil
        videoExpiresAt = nil
    }

    /// Nach einem Profilwechsel zu einem Profil ohne Video-Erlaubnis kürzt sich die Frist auf die Audio-Frist des Profils.
    mutating func tightenVideoExpiry(now: Date) {
        guard hasVideo, !profile.allowsMeetingVideo else { return }
        let capped = videoExpiry(from: endedAt ?? now)
        videoExpiresAt = min(videoExpiresAt ?? capped, capped)
    }
}

/// Ein sichtbares Fenster, das ScreenCaptureKit liefert (die App füllt es aus `SCWindow`; hier reine Daten).
public struct CallWindowCandidate: Sendable, Equatable, Identifiable {
    public var windowID: UInt32
    public var bundleID: String
    public var appName: String
    public var title: String
    public var width: Double
    public var height: Double
    public var isOnScreen: Bool
    public var id: UInt32 { windowID }

    public init(windowID: UInt32, bundleID: String, appName: String, title: String, width: Double, height: Double, isOnScreen: Bool = true) {
        self.windowID = windowID; self.bundleID = bundleID; self.appName = appName; self.title = title
        self.width = width; self.height = height; self.isOnScreen = isOnScreen
    }

    public var isCallApp: Bool { CallDetectionPolicy.callApps[bundleID] != nil }
    public var label: String { title.isEmpty ? appName : "\(appName): \(title)" }
}

/// Welches Fenster ein Meeting-Video filmt. Hart: nie das ganze Display. Ohne eindeutiges Call-Fenster muss ein
/// Mensch aus der Liste wählen; ohne Auswahl entsteht kein Video (das Meeting läuft trotzdem).
public enum CallWindowPolicy {
    public enum Choice: Equatable {
        case window(CallWindowCandidate)
        /// nicht eindeutig: Call-Fenster zuerst, danach andere echte Fenster
        case choose([CallWindowCandidate])
        case none
    }

    public static let minimumSide = 240.0
    /// Titel-Hinweise auf ein laufendes Gespräch (Browser-Tab, Zoom-Meetingfenster)
    static let titleHints = ["meet", "zoom meeting", "teams", "facetime", "call", "huddle", "webex"]

    public static func eligible(_ all: [CallWindowCandidate]) -> [CallWindowCandidate] {
        all.filter { $0.isOnScreen && $0.width >= minimumSide && $0.height >= minimumSide && !$0.bundleID.isEmpty }
    }

    public static func pick(from all: [CallWindowCandidate], preferredBundleID: String?, excluding selfBundleID: String? = nil) -> Choice {
        let usable = eligible(all).filter { $0.bundleID != selfBundleID }
        var calls = usable.filter(\.isCallApp)
        if let b = preferredBundleID, !b.isEmpty, calls.contains(where: { $0.bundleID == b }) { calls = calls.filter { $0.bundleID == b } }
        if calls.count == 1 { return .window(calls[0]) }
        let hinted = calls.filter { w in titleHints.contains { w.title.lowercased().contains($0) } }
        if hinted.count == 1 { return .window(hinted[0]) }
        let others = usable.filter { !$0.isCallApp && !$0.title.isEmpty }
        let list = calls + others
        return list.isEmpty ? .none : .choose(list)
    }
}
