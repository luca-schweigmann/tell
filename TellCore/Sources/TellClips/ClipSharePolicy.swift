import Foundation
import TellCore

/// Ein Profilentscheid für jeden Weg, auf dem ein Clip oder etwas daraus (Transkript, Vorschaubild, Frame) Tell verlässt.
/// POINT und Kunde: ab Sekunde 1 offline. Kein Upload, auch nicht ins eigene R2, iCloud oder ein eigenes S3,
/// kein Freigabemenü, keine MCP-Ausgabe, kein Composer-Paste. Erlaubt bleibt nur das Abspielen und der Finder.
public struct ClipSharePolicy: Sendable, Equatable {
    public let profile: MeetingPrivacyProfile

    public init(profile: MeetingPrivacyProfile) { self.profile = profile }

    public enum Destination: Sendable, Equatable, CaseIterable {
        /// im eigenen Verlauf abspielen und trimmen
        case localPlayback
        /// Paket im Finder zeigen (bleibt auf diesem Mac)
        case revealInFinder
        /// macOS-Freigabemenü (AirDrop, Mail, Nachrichten …): kann das Gerät verlassen
        case shareSheet
        /// eigener Share-Link (BYO R2/Worker, eigenes S3)
        case cloudLink
        /// iCloud-Drive-Freigabe
        case iCloudDrive
        /// Frame + Zitat in den Composer des letzten Coding-Agents (Ziel kann ein Cloud-Agent sein)
        case agentComposer
        /// Ausgabe über den lokalen MCP-Server (dahinter kann ein Cloud-Agent hängen)
        case mcp
    }

    /// Offline-Profile haben eine leere Host-Allowlist: dieselbe Quelle wie bei Meetings.
    public var isOfflineOnly: Bool { profile.capabilities.networkAllowlist.isEmpty }

    public var allowCloudUpload: Bool { !isOfflineOnly }

    public func allows(_ destination: Destination) -> Bool {
        switch destination {
        case .localPlayback, .revealInFinder: true
        case .shareSheet, .cloudLink, .iCloudDrive, .agentComposer, .mcp: !isOfflineOnly
        }
    }

    /// Einzige Stelle, an der eine Upload-Erlaubnis entsteht (nur HTTPS). `nil` = kein Request, egal was der Aufrufer will.
    public func uploadPermit(to url: URL) -> ClipUploadPermit? {
        guard allowCloudUpload, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return ClipUploadPermit(profile: profile, host: host)
    }

    /// Satz für die Oberfläche, wenn ein Weg gesperrt ist
    public var lockReason: String? {
        guard isOfflineOnly else { return nil }
        return profile == .kunde ? "Lokal (Kunde) bleibt auf diesem Mac." : "Lokal bleibt auf diesem Mac."
    }
}

/// Beleg für genau einen Upload-Host. Nur `ClipSharePolicy.uploadPermit(to:)` kann ihn bauen.
public struct ClipUploadPermit: Sendable, Equatable {
    public let profile: MeetingPrivacyProfile
    public let host: String
    fileprivate init(profile: MeetingPrivacyProfile, host: String) {
        self.profile = profile
        self.host = host
    }
}
