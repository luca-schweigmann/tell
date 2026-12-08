import Foundation

/// Reine Zustandsmaschine fuer Hold-to-talk, Doppeltipp-Lock und Esc-Abbruch.
/// Zeitstempel kommen von aussen (Sekunden), damit sie testbar ist.
struct HotkeyStateMachine {
    enum Input: Equatable {
        case down(TimeInterval)
        case up(TimeInterval)
        case escape(TimeInterval)
        case otherKey(TimeInterval)
    }

    enum Output: Equatable {
        case start     // Aufnahme starten
        case stop      // Aufnahme beenden und verarbeiten
        case discard   // zu kurz: Aufnahme verwerfen, nichts einfuegen
        case lock      // Doppeltipp: Aufnahme laeuft freihaendig weiter
        case cancel    // Esc oder Fremdtaste: verwerfen
    }

    enum State: Equatable {
        case idle
        case holding(since: TimeInterval)
        case locked
        case waitRelease   // ignoriert alles bis zum naechsten Loslassen
    }

    static let minimumPress: TimeInterval = 0.2
    static let doubleTapWindow: TimeInterval = 0.4
    static let otherKeyCancelWindow: TimeInterval = 0.5

    private(set) var state: State = .idle
    private var lastShortTapUp: TimeInterval?

    mutating func process(_ input: Input) -> Output? {
        switch (state, input) {
        case (.idle, .down(let t)):
            state = .holding(since: t)
            return .start

        case (.holding(let since), .up(let t)):
            if t - since >= Self.minimumPress {
                state = .idle
                lastShortTapUp = nil
                return .stop
            }
            // kurzer Tipp
            if let last = lastShortTapUp, since - last <= Self.doubleTapWindow {
                state = .locked
                lastShortTapUp = nil
                return .lock
            }
            state = .idle
            lastShortTapUp = t
            return .discard

        case (.locked, .down):
            state = .waitRelease
            return .stop

        case (.holding, .escape):
            state = .waitRelease   // Taste ist noch gedrueckt
            lastShortTapUp = nil
            return .cancel

        case (.locked, .escape):
            state = .idle          // im Lock ist die Taste bereits losgelassen
            lastShortTapUp = nil
            return .cancel

        case (.holding(let since), .otherKey(let t)):
            // Option+Taste (Sonderzeichen): nur kurz nach dem Druck als Versehen werten
            if t - since < Self.otherKeyCancelWindow {
                state = .waitRelease
                lastShortTapUp = nil
                return .cancel
            }
            return nil

        case (.waitRelease, .up):
            state = .idle
            return nil

        default:
            return nil
        }
    }
}
