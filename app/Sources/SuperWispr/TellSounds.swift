import Foundation
import TellCore

/// Material der Bestätigungstöne (E34): Studio (Standard), Keramik, Holz. Gespeichert als `studio|ceramic|timber`.
enum SoundTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case studio, ceramic, timber
    var id: String { rawValue }
    var title: String {
        switch self {
        case .studio: return "Studio"
        case .ceramic: return "Keramik"
        case .timber: return "Holz"
        }
    }
    var engineTheme: TellTheme {
        switch self {
        case .studio: return .studio
        case .ceramic: return .ceramic
        case .timber: return .timber
        }
    }
}

/// Bestätigungstöne im laufenden Tell. Die `TellSoundEngine` (nur Audio-Ausgang, kein Input-Tap: AirPods bleiben im
/// Stereo-Profil) entsteht erst beim ersten Ton und nur, wenn `AppController` den GUI-Betrieb freigibt. Selftest, CLI
/// und Offscreen-Renders öffnen deshalb nie die Audio-Hardware. Fehler (kein Ausgabegerät) bleiben still.
@MainActor
final class TellSounds {
    static let shared = TellSounds()

    /// erst im laufenden GUI-Betrieb an (AppController nach dem Start)
    var live = false
    private var engine: TellSoundEngine?
    private var failedAt: Date?
    /// Prüfungen hören hier mit: Dann entsteht keine Engine und nichts klingt.
    var listener: ((TellSound, TellTheme) -> Void)?

    /// Welcher Ton nach einem erfolgreichen Einfügen kommt: Umschreiben, Modell-Politur oder das leise Häkchen.
    nonisolated static func afterPaste(rewrite: Bool, polishTier: LocalPolisher.Tier?) -> TellSound {
        if rewrite { return .rewriteDone }
        if polishTier == .appleIntelligence { return .polishDone }
        return .pasteTick
    }

    func play(_ sound: TellSound, settings: Settings) {
        guard live, settings.soundEffects else { return }
        if let listener { return listener(sound, settings.soundTheme.engineTheme) }
        guard let engine = engine(for: settings.soundTheme) else { return }
        engine.play(sound)
    }

    /// Sofort stoppen (Ruhezustand, Bildschirm aus, Sitzung inaktiv). Die Engine stoppt ohnehin 1,5 s nach dem letzten
    /// Ton von selbst; der nächste Ton startet sie wieder.
    func stop() { engine?.stop() }

    /// Vorschau beim Umschalten des Klangs (einmal `.recordStart`)
    func preview(_ theme: SoundTheme, settings: Settings) {
        guard live, settings.soundEffects else { return }
        if let listener { return listener(.recordStart, theme.engineTheme) }
        guard let engine = engine(for: theme) else { return }
        engine.play(.recordStart)
    }

    private func engine(for theme: SoundTheme) -> TellSoundEngine? {
        if let engine {
            if engine.theme != theme.engineTheme { engine.setTheme(theme.engineTheme) }
            return engine
        }
        // nach einem Fehler höchstens alle 30 s neu versuchen (z. B. kein Ausgabegerät beim Start)
        if let failedAt, Date().timeIntervalSince(failedAt) < 30 { return nil }
        do {
            engine = try TellSoundEngine(theme: theme.engineTheme)
            failedAt = nil
        } catch {
            failedAt = Date()
            NSLog("Tell: Bestätigungstöne nicht verfügbar (%@)", error.localizedDescription)
        }
        return engine
    }
}
