import Foundation

/// Warum eine Aufnahme ohne Stopp-Klick endete. Der Clip wird trotzdem sauber abgeschlossen und landet als
/// Teilaufnahme im Verlauf; `notice` ist der ruhige Satz für die Pille, `reason` steht im Manifest.
public enum ClipInterruption: Sendable, Equatable {
    /// Fenster geschlossen, Display getrennt, Quelle nicht mehr da
    case sourceGone
    /// macOS oder die Menüleiste („Teilen beenden“) hat die Aufnahme beendet
    case stoppedBySystem
    /// Nur-Kamera-Clip: die Kamera ist weg
    case cameraGone
    /// alles andere (Text der Systemmeldung, nur für das Manifest)
    case other(String)

    public var reason: String {
        switch self {
        case .sourceGone: "Fenster geschlossen oder Bildschirm getrennt"
        case .stoppedBySystem: "Aufnahme von macOS beendet"
        case .cameraGone: "Kamera getrennt"
        case .other(let detail): detail.isEmpty ? "Aufnahme unterbrochen" : "Aufnahme unterbrochen: \(detail)"
        }
    }

    public var notice: String {
        let saved = "Clip bis hierhin im Verlauf gesichert."
        switch self {
        case .sourceGone: return "Aufnahmequelle ist weg. \(saved)"
        case .stoppedBySystem: return "macOS hat die Aufnahme beendet. \(saved)"
        case .cameraGone: return "Kamera getrennt. \(saved)"
        case .other: return "Aufnahme unterbrochen. \(saved)"
        }
    }

    /// Satz, wenn nur die Kamera ausfällt und Bildschirm samt Ton weiterlaufen
    public static let cameraDroppedNotice = "Kamera getrennt. Aufnahme läuft ohne Kamera weiter."

    /// ScreenCaptureKit-Fehler (`SCStreamErrorDomain`) ohne ScreenCaptureKit-Import zuordnen
    public static let streamErrorDomain = "com.apple.ScreenCaptureKit.SCStreamErrorDomain"

    public static func from(streamError error: Error) -> ClipInterruption {
        let ns = error as NSError
        guard ns.domain == streamErrorDomain else { return .other(ns.localizedDescription) }
        switch ns.code {
        // userStopped, systemStoppedStream
        case -3817, -3821: return .stoppedBySystem
        // noCaptureSource, noWindowList, noDisplayList, removingStream, connectionInvalid/-Interrupted
        case -3815, -3813, -3814, -3816, -3804, -3805: return .sourceGone
        default: return .other(ns.localizedDescription)
        }
    }
}
