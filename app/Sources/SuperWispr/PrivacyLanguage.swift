import SwiftUI
import TellCore

/// Einheitliche Datenschutz-Sprache über ganz Tell (D-017 / U5):
/// Ein Schloss (`lock.fill`): `Standard` vs. `Lokal` (mit frei benennbaren Etiketten wie `Kunde`).
/// Gespeicherte Alt-Profile (`point`, `kunde`, `privat`, `genai`) bleiben 100 % abwärtskompatibel;
/// `point` und `kunde` bleiben im Kern (`TellCore`) weiterhin hart ohne Netz gesperrt. Das Alt-Profil `point` erscheint
/// in keinem öffentlichen Picker und heißt in der Oberfläche schlicht `Lokal`.
/// `Generation AI` erscheint nirgends in öffentlichen Profil-Pickern, Menüs oder Badges.
enum PrivacyMode: String, CaseIterable, Identifiable, Hashable {
    case standard
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .local: "Lokal"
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
        case .standard: "Lokal auf diesem Mac; Teilen, Sync und Agent auf Wunsch."
        case .local: "Bleibt streng auf diesem Mac. Kein Teilen, kein Sync, kein Agent."
        }
    }
}

extension MeetingPrivacyProfile {
    /// Alle im öffentlichen UI wählbaren Profile (kein `Generation AI`!)
    static let publicCases: [MeetingPrivacyProfile] = [.privat, .kunde]

    /// Wählbare Profile plus ein schon gesetztes Alt-Profil (`point`, als `Lokal`), damit ein Picker nie ins Leere zeigt.
    /// Neu wählbar bleibt es nicht: wer davon wegwechselt, sieht es nicht mehr.
    static func publicCases(including current: MeetingPrivacyProfile) -> [MeetingPrivacyProfile] {
        let c = current.publicNormalized
        return publicCases.contains(c) ? publicCases : publicCases + [c]
    }

    /// Streng lokal (leere Host-Allowlist): `point` und `kunde`
    var isLocalOnly: Bool { capabilities.networkAllowlist.isEmpty }

    /// Einheitliche Stufe für das 1-Schloss-Modell (`Standard` vs. `Lokal`)
    var privacyMode: PrivacyMode { isLocalOnly ? .local : .standard }

    /// Optionales Etikett unter `Lokal` (`Kunde`), sonst nil
    var localLabel: String? {
        switch self {
        case .kunde: "Kunde"
        case .point, .privat, .genai: nil
        }
    }

    /// Einheitlicher Titel in Menüs und Pickern: `Standard`, `Lokal`, `Lokal (Kunde)`.
    /// Alt-Einträge mit `.genai` zeigen ruhig `Standard`, mit `.point` schlicht `Lokal`.
    var unifiedTitle: String {
        guard isLocalOnly else { return PrivacyMode.standard.title }
        return localLabel.map { "\(PrivacyMode.local.title) (\($0))" } ?? PrivacyMode.local.title
    }

    /// Kompakter Titel für enge Pillen/Leisten (`Standard`, `Lokal`, `Kunde`)
    var compactBadgeTitle: String {
        localLabel ?? privacyMode.title
    }

    /// Einheitliche Erklärung unter dem Schloss
    var lockSummary: String {
        isLocalOnly ? "Bleibt auf diesem Mac, kein Teilen oder Sync" : "Lokal, Teilen und Sync auf Wunsch"
    }

    /// Sanitiert alte oder interne Profile für öffentliche Defaults (`genai` → `.privat`)
    var publicNormalized: MeetingPrivacyProfile {
        self == .genai ? .privat : self
    }
}
