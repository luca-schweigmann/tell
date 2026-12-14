import SwiftUI

/// Was VoiceOver an der Pille hört: ein Element mit einem Satz je Zustand und benannten Aktionen.
/// Die sichtbaren Teile (Zeichen, Chip, Tastenkappe, Knöpfe) bleiben stumm, sonst kommt dieselbe Aussage doppelt
/// („Tell ist bereit, Gelernt …“) und Knöpfe, die erst beim Überfahren erscheinen, sind nicht erreichbar.
struct PillSpeech: Equatable {
    enum Action: Equatable { case cancel, undo, perform, recover, closeRescue, nextTarget, toggleShot }

    var label: String
    var actions: [(name: String, kind: Action)] = []

    static func == (a: PillSpeech, b: PillSpeech) -> Bool {
        a.label == b.label && a.actions.map(\.name) == b.actions.map(\.name)
            && a.actions.map(\.kind) == b.actions.map(\.kind)
    }

    /// Ausgang eines Diktats, einmal angesagt: Die Pille hat nie den Fokus, VoiceOver läse sie sonst nicht vor.
    static func announcement(_ phase: HUDPhase) -> String? {
        switch phase {
        case .done, .sent, .sentT3, .clipboard: of(phase).label
        case .rescued: "Gerettet. \(of(phase).label)"
        default: nil
        }
    }

    static func of(_ phase: HUDPhase, badge: ContextBadge = .none, elapsed: TimeInterval = 0, t3Hint: String? = nil,
                   audio: AudioWatchdog.State = .live) -> PillSpeech {
        func joined(_ parts: String?...) -> String { parts.compactMap { $0 }.joined(separator: ", ") }
        func shot(_ on: Bool) -> String? { on ? "mit Bildschirmfoto" : nil }
        let listening = audio.message ?? (audio == .live ? "Tell hört zu" : "Mikrofon startet")
        let cancel = (name: "Aufnahme abbrechen", kind: Action.cancel)
        let time = elapsed >= 5 ? HUDPill.timer(elapsed) : nil
        switch phase {
        case .hidden: return PillSpeech(label: "Tell")
        case .recording(_, let locked):
            return PillSpeech(label: joined(listening, locked ? "Daueraufnahme" : nil, badge == .selection ? "Umschreiben" : nil, time),
                              actions: [cancel])
        case .recordingT3(let target, let armed, let permMissing):
            let chip = AppShotChipMode.parse(target)
            let goal = switch chip.mode {
            case .plain: "Ziel \(chip.text)"
            case .draw: "Zeichnen, \(chip.text)"
            case .free: "Frei bedienen, \(chip.text)"
            }
            let photo = permMissing ? "Bildschirmaufnahme nicht erlaubt, Text geht ohne Bild"
                : (armed ? "mit Bildschirmfoto" : "ohne Bildschirmfoto")
            // Der kurze Hinweis sagt bei fehlender Freigabe dasselbe wie die Kamera
            return PillSpeech(label: joined(listening, goal, photo, permMissing ? nil : t3Hint, time),
                              actions: [cancel, (chip.mode == .plain ? "Nächster Ziel-Chat" : "Zeichnen oder bedienen", .nextTarget),
                                        (armed ? "Bildschirmfoto weglassen" : "Bildschirmfoto anhängen", .toggleShot)])
        case .sendingT3(let target, let inComposer):
            return PillSpeech(label: "Tell wandelt um, \(inComposer ? "dann in" : "dann an") \(target)")
        case .sentT3(let target, let armed, let inComposer):
            return PillSpeech(label: joined(inComposer ? "Eingefügt in \(target)" : "Gesendet an \(target)", shot(armed)))
        case .copiedAppShot(let armed):
            return PillSpeech(label: joined("App-Shot kopiert", shot(armed), "mit Befehl V einfügen"))
        case .processing(_, let duration):
            return PillSpeech(label: joined(badge == .selection ? "Tell schreibt um" : "Tell wandelt um", duration))
        case .working(let text), .message(let text), .info(let text):
            return PillSpeech(label: text)
        case .done: return PillSpeech(label: "Eingefügt")
        case .sent: return PillSpeech(label: "Eingefügt und gesendet")
        case .clipboard: return PillSpeech(label: "In Zwischenablage")
        case .preview: return PillSpeech(label: "Vorschau der Pille, zum Andocken ziehen")
        case .learned(let text): return PillSpeech(label: text, actions: [("Rückgängig", .undo)])
        case .decided(let text, let action), .confirm(let text, let action):
            return PillSpeech(label: text, actions: [(action, .perform)])
        case .rescued(let reason, _, let privateUntil):
            return PillSpeech(label: reason.spoken(privateUntil: privateUntil),
                              actions: [(reason.actionTitle, .recover), (reason.closeTitle, .closeRescue)])
        }
    }
}

extension RescueReason {
    /// Zweiter Knopf der Pille
    var closeTitle: String { mayAlreadyBeInserted ? "Steht schon da" : "Schließen" }

    /// Zeile der Pille als Satz. Der Grund kommt nur dazu, wenn er nicht schon in der Zeile steht.
    func spoken(privateUntil: String?) -> String {
        let line = message(privateUntil: privateUntil)
        switch self {
        case .appSwitched, .focusChanged, .sendUnconfirmed: return line
        case .notDelivered where privateUntil == nil: return detail
        default: return "\(line.trimmingCharacters(in: CharacterSet(charactersIn: "."))). \(detail)"
        }
    }
}
