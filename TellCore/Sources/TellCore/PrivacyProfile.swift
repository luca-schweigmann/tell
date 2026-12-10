import Foundation

/// Privacy-Profil eines Meetings als Typ, nicht als Schalter: Es bestimmt, welche Netz-Ziele überhaupt erreichbar sind,
/// wie lange Audio liegen darf und wohin exportiert wird. `point` und `kunde` haben eine leere Host-Allowlist; für sie ist
/// ein `CloudPermit` nicht konstruierbar (siehe `cloudPermit(for:)`), also kann kein Cloud-Client für sie entstehen.
public enum MeetingPrivacyProfile: String, Codable, Sendable, CaseIterable {
    case point
    case kunde
    case privat
    case genai

    /// Je höher, desto strenger. Ein Profilwechsel darf nur strenger werden (nie POINT → offener).
    public var strictness: Int {
        switch self {
        case .point: 4
        case .kunde: 3
        case .privat: 2
        case .genai: 1
        }
    }

    public func canChange(to other: MeetingPrivacyProfile) -> Bool { other.strictness >= strictness }

    /// Granola-Ordnername, damit Bens Ingestion dieselben vier Ordner sieht wie heute.
    /// Der Kunden-Ordner heißt neutral „Kunde“; lokal überschreibbar mit `TELL_KUNDE_FOLDER`.
    public var folderName: String {
        switch self {
        // Alt-Profil: Ordnername aus dem gespeicherten Rohwert (abwärtskompatibel mit bestehenden Exporten)
        case .point: rawValue.uppercased()
        case .kunde: Self.kundeFolderOverride ?? "Kunde"
        case .privat: "Personal"
        case .genai: "Generation AI"
        }
    }

    static var kundeFolderOverride: String? {
        guard let v = ProcessInfo.processInfo.environment["TELL_KUNDE_FOLDER"]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        return v
    }

    public var capabilities: ProfileCapabilities {
        switch self {
        case .point:
            ProfileCapabilities(networkAllowlist: [], cloudLLM: .never, studioTranscript: true, studioAudio: false,
                                cloudEmbeddings: false, audioRetention: 2 * 3600)
        case .kunde:
            ProfileCapabilities(networkAllowlist: [], cloudLLM: .never, studioTranscript: true, studioAudio: false,
                                cloudEmbeddings: false, audioRetention: 24 * 3600)
        case .privat:
            ProfileCapabilities(networkAllowlist: ["api.anthropic.com", "generativelanguage.googleapis.com"],
                                cloudLLM: .perMeetingClick, studioTranscript: true, studioAudio: true,
                                cloudEmbeddings: false, audioRetention: 24 * 3600)
        case .genai:
            ProfileCapabilities(networkAllowlist: ["api.anthropic.com", "generativelanguage.googleapis.com"],
                                cloudLLM: .allowed, studioTranscript: true, studioAudio: true,
                                cloudEmbeddings: true, audioRetention: 7 * 24 * 3600)
        }
    }

    /// Meeting-Video (Bild des Call-Fensters) darf nur in Profilen mit Netz-Allowlist entstehen und in Clips wandern.
    /// Fail-closed: abgeleitet aus der leeren Host-Allowlist, nicht aus einer Namensliste. Jedes künftige Profil ohne
    /// Allowlist ist damit automatisch gesperrt. POINT und Kunde: kein Video-Export, kein Teilen, keine neue Aufnahme.
    public var canExportVideoToClips: Bool { !capabilities.networkAllowlist.isEmpty }
    public var allowsMeetingVideo: Bool { canExportVideoToClips }

    /// Einzige Stelle, an der eine Cloud-Erlaubnis entsteht. `nil` heißt: kein Netzaufruf, egal was der Aufrufer will.
    /// `userClicked` ist die ausdrückliche Freigabe pro Meeting (nur `privat` braucht sie).
    public func cloudPermit(for url: URL, userClicked: Bool = false) -> CloudPermit? {
        let caps = capabilities
        guard let host = url.host?.lowercased(), url.scheme == "https", caps.networkAllowlist.contains(host) else { return nil }
        switch caps.cloudLLM {
        case .never: return nil
        case .perMeetingClick: return userClicked ? CloudPermit(profile: self, host: host) : nil
        case .allowed: return CloudPermit(profile: self, host: host)
        }
    }
}

public enum CloudLLMRule: String, Codable, Sendable {
    case never, perMeetingClick, allowed
}

/// Was ein Profil entlang des ganzen Datenwegs darf (Astra-Review 29.11.: Allowlist allein deckt Spool, Studio, Embeddings
/// und Ingestion nicht ab). `studio*` meint Lucas eigenen Mac Studio über Tailscale, kein Dritter.
public struct ProfileCapabilities: Sendable, Equatable {
    public let networkAllowlist: Set<String>
    public let cloudLLM: CloudLLMRule
    /// Transkript (kein Audio) darf zum eigenen Mac Studio für schwere lokale Modelle
    public let studioTranscript: Bool
    /// Audiosegmente dürfen zum eigenen Mac Studio (Diarization)
    public let studioAudio: Bool
    /// Embeddings über einen Cloud-Anbieter (z. B. für GBrain)
    public let cloudEmbeddings: Bool
    /// Höchstdauer, die Audio bei `consentAudio` liegen darf, in Sekunden
    public let audioRetention: TimeInterval
}

/// Beleg, dass ein Netzaufruf erlaubt ist. Nur `MeetingPrivacyProfile.cloudPermit(for:)` kann ihn bauen; jeder Cloud-Client
/// muss einen im Initialisierer verlangen.
public struct CloudPermit: Sendable, Equatable {
    public let profile: MeetingPrivacyProfile
    public let host: String
    fileprivate init(profile: MeetingPrivacyProfile, host: String) { self.profile = profile; self.host = host }
}
