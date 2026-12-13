import SwiftUI
import TellCore

/// Eine öffentliche Schutzstufe für alle Profile ohne Netzfreigabe.
enum PrivacyMode: String, CaseIterable, Identifiable, Hashable {
    case standard
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .local: "Nur auf diesem Gerät"
        }
    }

    var symbol: String {
        switch self {
        case .standard: "lock.open"
        case .local: "lock.fill"
        }
    }

    /// Kurze Erklärung in einem Satz, ohne Technik-Jargon
    var detail: String {
        switch self {
        case .standard: "Lokale Erkennung. Verschlüsselter Sync und Agent-Zugriff sind getrennt wählbar."
        case .local: "Kein Sync. Agents sehen nur ausdrücklich freigegebene Ausschnitte."
        }
    }
}

extension MeetingPrivacyProfile {
    static let publicCases: [MeetingPrivacyProfile] = [.privat, .kunde]

    /// Bestehende strengere Profile behalten ihren gespeicherten Wert und ihre Aufbewahrungsfrist.
    static func publicCases(including current: MeetingPrivacyProfile) -> [MeetingPrivacyProfile] {
        [.privat, current.isLocalOnly ? current : .kunde]
    }

    var isLocalOnly: Bool { capabilities.networkAllowlist.isEmpty }
    var privacyMode: PrivacyMode { isLocalOnly ? .local : .standard }
    var unifiedTitle: String { privacyMode.title }
    var compactBadgeTitle: String { isLocalOnly ? "Lokal" : "Standard" }
    var lockSummary: String { privacyMode.detail }

    var publicNormalized: MeetingPrivacyProfile { self == .genai ? .privat : self }
}
