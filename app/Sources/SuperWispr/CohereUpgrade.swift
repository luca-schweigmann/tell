import Foundation

/// Welche Erkennung arbeitet
enum ASREngine: String, CaseIterable, Identifiable, Sendable {
    case parakeet, cohereNano
    var id: String { rawValue }
    var title: String {
        switch self {
        case .parakeet: return "Parakeet"
        case .cohereNano: return "Cohere 2.0 Nano"
        }
    }
    static let defaultsKey = "asrEngine"
}

enum CohereBackend: String, Sendable {
    case metal, coreML
    /// Name in `tell status` und in `LocalSTT.Output.engine`
    var statusName: String { self == .metal ? "cohere-nano-metal" : "cohere-nano-coreml" }
}

/// Nur der App-Start darf die Migration verbuchen. CLI, Vorschau und Bench lesen
/// nur. Der Schlüssel für eine manuelle Wahl bleibt vollständig in Nutzerhand.
struct CohereUpgrade: Equatable, Sendable {
    let loadParakeetFirst: Bool
    let download: Bool

    private static let key = "asr.cohereDefault.v1"

    static func usesDefault(_ defaults: UserDefaults, supported: Bool) -> Bool {
        supported && defaults.object(forKey: ASREngine.defaultsKey) == nil && defaults.string(forKey: key) != nil
    }

    /// Ein Angebot pro kompatiblem Backend, auch nach einem macOS-Upgrade.
    /// Bei Abbruch oder offline bleibt „Laden und verwenden“ für den manuellen Versuch.
    static func begin(_ defaults: UserDefaults, supported: Bool, metal4: Bool,
                      metalInstalled: Bool, coreMLInstalled: Bool, parakeetInstalled: Bool) -> CohereUpgrade? {
        guard supported, defaults.object(forKey: ASREngine.defaultsKey) == nil else { return nil }
        let target: CohereBackend = metal4 ? .metal : .coreML
        guard defaults.string(forKey: key) != target.rawValue else { return nil }
        defaults.set(target.rawValue, forKey: key)
        // Ohne lokales Modell übernimmt der bestehende Erststart mit Fortschrittsanzeige.
        let installed = metal4 ? metalInstalled : coreMLInstalled
        return CohereUpgrade(loadParakeetFirst: parakeetInstalled,
                             download: !installed && (parakeetInstalled || coreMLInstalled))
    }

    static var supported: Bool {
        #if arch(arm64) && os(macOS)
        if #available(macOS 14, *) { return true }
        #endif
        return false
    }
}
