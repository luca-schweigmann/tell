import Foundation
import TellCore

/// Audio-Wahrheit (D-008, Reliability P0 #1): Die Pille zeigt „Aufnahme läuft“ erst, wenn echtes PCM ankommt, und sagt
/// es nach spätestens ~2,3 s, wenn keine Frames kommen oder nur digitale Stille. Reine Zustandsmaschine mit externer,
/// monotoner Uhr (testbar mit virtueller Zeit). Die Prüfung (`tick`) läuft auf dem Main-Actor, nie im Audio-Callback.
struct AudioWatchdog: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Taste gedrückt, noch kein hörbarer Block: Signet ruht (keine Farbe, kein Schuss)
        case waiting
        /// echtes Signal angekommen: Signet lebt
        case live
        /// keine Frames (Gerät liefert nichts, Tap eingefroren)
        case noSignal
        /// Frames kommen, aber nur digitale Nullen / unter −80 dBFS (Hardware-Mute, Gain 0, toter Eingang)
        case silent

        var isFault: Bool { self == .noSignal || self == .silent }

        /// orange Zeile in der Pille
        var message: String? {
            switch self {
            case .noSignal: return "Kein Signal vom Mikrofon"
            case .silent: return "Mikrofon stumm"
            case .waiting, .live: return nil
            }
        }
    }

    /// 2 s ohne Frames = Ausfall (Bluetooth-Kaltstart braucht bis ~1 s, das ist kein Fehler)
    static let noSignalAfter: Double = 2.0
    /// 1,2 s nur digitale Stille. Raumrauschen liegt bei ~−46 dB, Nachdenken bei gehaltener Taste warnt also nie.
    static let silentAfter: Double = 1.2
    /// nach einer Störung 0,5 s gültiges Signal, dann normal
    static let recoverAfter: Double = 0.5
    /// Prüftakt (Main-Actor-Timer); schlimmster Fall bis zur Anzeige: Schwelle + Takt < 2,5 s
    static let tickInterval: Double = 0.25
    /// −80 dBFS als Int16-Betrag (32768 · 10^(−80/20) ≈ 3,3)
    static let silentPeak: Int16 = 3

    private(set) var state: State = .waiting
    private(set) var started: Double = 0
    private(set) var lastFrame: Double?
    private var silentSince: Double?
    private var soundSince: Double?
    /// irgendwann in dieser Aufnahme gestört (für die lokalen Traces `mic_fault`)
    private(set) var sawFault = false

    init(start t: Double = 0) { started = t }

    /// Ein Audio-Block mit seinem Spitzenwert (Int16-Betrag). Gibt true zurück, wenn sich der Zustand geändert hat.
    @discardableResult
    mutating func frame(at t: Double, peak: Int16) -> Bool {
        let before = state
        lastFrame = t
        if peak <= Self.silentPeak {
            soundSince = nil
            if silentSince == nil { silentSince = t }
        } else {
            silentSince = nil
            if soundSince == nil { soundSince = t }
            if state == .waiting { state = .live }   // erster echter PCM-Block: Signet wird lebendig
            else if state.isFault, let s = soundSince, t - s >= Self.recoverAfter { state = .live }
        }
        return state != before
    }

    /// Zeit vergeht ohne neuen Block. Gibt true zurück, wenn sich der Zustand geändert hat.
    @discardableResult
    mutating func tick(at t: Double) -> Bool {
        let before = state
        let sinceFrame = t - (lastFrame ?? started)
        if sinceFrame >= Self.noSignalAfter {
            state = .noSignal
            soundSince = nil
        } else if let s = silentSince, t - s >= Self.silentAfter {
            state = .silent
        }
        if state.isFault { sawFault = true }
        return state != before
    }

    /// Spitzenwert eines Blocks (für den Audio-Thread: eine Schleife, keine Allokation)
    static func peak(_ samples: [Int16]) -> Int16 {
        var m: Int32 = 0
        for s in samples { let a = abs(Int32(s)); if a > m { m = a } }
        return Int16(min(m, Int32(Int16.max)))
    }
}
