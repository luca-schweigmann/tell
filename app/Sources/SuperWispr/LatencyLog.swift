import Foundation
import TellCore

/// Lokale Traces pro Diktat (`~/Library/Logs/SuperWispr/latency.jsonl`, 0600; Tests und Dev-Builds: `<TellHome>/logs`):
/// Zahlen und Flags, nie Diktat- oder Bildschirmtext, nie Passwortfelder. Für den Vorher/Nachher-Beweis im Alltag.
enum LatencyLog {
    static let url = TellHome.isShipped
        ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SuperWispr/latency.jsonl")
        : TellHome.url.appendingPathComponent("logs/latency.jsonl")

    struct Trace: Encodable, Equatable {
        var ts = Int(Date().timeIntervalSince1970)
        /// Audiolänge (s, auf 0,1 gerundet)
        var audio_s: Double
        var after_keyup_ms: Int
        var stt_ms: Int
        var polish_ms: Int?
        var mode: String
        var raw: Bool
        var context: Bool
        /// `ane` oder `fallback`
        var stt: String
        var streaming: Bool
        var stream_chunks: Int
        var stream_tail_ms: Int?
        /// Name des aktiven Mikrofons
        var mic: String?
        /// Anzahl Kontextbegriffe (nicht die Begriffe selbst)
        var context_terms: Int
        /// Anzahl eingerasteter Begriffe (TermSnapper)
        var snapped: Int?
        /// Phasen ab echtem Loslassen (Tap-Thread), ms: Main-Thread erreicht, Audio gestoppt, Erkennung Start/Ende,
        /// Politur fertig, eingefügt. `after_keyup_ms` zählt ab demselben Zeitpunkt.
        var tap_main_ms: Int? = nil
        var audio_stop_ms: Int? = nil
        var stt_start_ms: Int? = nil
        var stt_done_ms: Int? = nil
        var polish_done_ms: Int? = nil
        var inserted_ms: Int? = nil
        /// Vor-Erkennung: Treffer (Text stand beim Loslassen schon fest), Läufe während der Aufnahme
        var spec_hit: Bool? = nil
        var spec_runs: Int? = nil
        /// tatsächlicher Nachlauf (0 = stilles Ende, gespart)
        var tail_ms: Int? = nil
        /// Streaming-Turbo: Rest schon in der Sprechpause erkannt / Rest am festen Schnitt (Sprechende + 250 ms)
        var stream_prepared: Bool? = nil
        var stream_silence_cut: Bool? = nil
        /// Kontext-Chamäleon: gewählte Form (`chat`, `mail`, `singleLine` …) und ob sie den Text geändert hat
        var form: String? = nil
        var form_changed: Bool? = nil
        /// Anzahl ersetzter Voice-Snippets (nie Auslöser oder Text)
        var snippet: Int? = nil
        /// Audio-Wahrheit: während der Aufnahme kein Signal oder digitale Stille
        var mic_fault: Bool? = nil

        static func round1(_ s: Double) -> Double { (s * 10).rounded() / 10 }

        mutating func apply(_ c: PhaseClock) {
            tap_main_ms = c.ms(.main); audio_stop_ms = c.ms(.audioStop); stt_start_ms = c.ms(.sttStart)
            stt_done_ms = c.ms(.sttDone); polish_done_ms = c.ms(.polishDone); inserted_ms = c.ms(.inserted)
        }
    }

    static func line(_ t: Trace) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(t)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func append(_ t: Trace) { write(line(t) + "\n") }

    /// Kaltstart des Mikrofons: Tastendruck -> erster Puffer
    static func coldStart(ms: Double) {
        write("{\"ts\":\(Int(Date().timeIntervalSince1970)),\"mic_cold_start_ms\":\(Int(ms.rounded()))}\n")
    }

    /// Mikrofon lieferte ungleich große Blöcke: Anzahl, Wechsel, kleinster und größter (Frames), Anschluss. Kein Ton, kein Gerätename.
    static func unevenBlocks(_ b: AudioCapture.BlockSizes) { write(line(b, ts: Int(Date().timeIntervalSince1970)) + "\n") }
    static func line(_ b: AudioCapture.BlockSizes, ts: Int) -> String {
        "{\"ts\":\(ts),\"mic_blocks\":\(b.count),\"changes\":\(b.changes),\"min\":\(b.smallest),\"max\":\(b.largest),\"mic\":\"\(b.transport.rawValue)\"}"
    }

    /// Datei anlegen (0600), falls sie fehlt – z. B. für „Traces öffnen“.
    @discardableResult
    static func ensureFile(at u: URL = url) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: u.path) {
            guard fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
        } else if (try? fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) != 0o600 {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
        }
        return true
    }

    static func write(_ line: String, to u: URL = url) {
        guard ensureFile(at: u), let h = try? FileHandle(forWritingTo: u) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
    }
}

/// Monotone Zeitpunkte eines Diktats ab dem echten Loslassen (Zeitstempel aus dem Tap-Thread, `systemUptime`).
/// Hebel 1: Erst wenn jede Stufe einzeln gemessen ist, ist jede gesparte Millisekunde belegt.
final class PhaseClock: @unchecked Sendable {
    enum Phase: String, CaseIterable, Sendable { case main, audioStop, sttStart, sttDone, polishDone, sent, inserted }

    let keyUp: TimeInterval
    private let lock = NSLock()
    private var marks: [Phase: TimeInterval] = [:]

    init(keyUp: TimeInterval = ProcessInfo.processInfo.systemUptime) { self.keyUp = keyUp }

    /// Erster Zeitpunkt je Phase zählt (Rückfallwege markieren nicht doppelt)
    func mark(_ p: Phase, at t: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { if marks[p] == nil { marks[p] = t } }
    }

    func ms(_ p: Phase) -> Int? {
        lock.withLock { marks[p].map { Int((($0 - keyUp) * 1000).rounded()) } }
    }

    /// Ungerundet, nur für Messwerkzeuge
    func exactMs(_ p: Phase) -> Double? { lock.withLock { marks[p].map { ($0 - keyUp) * 1000 } } }

    var elapsedMs: Int { Int(((ProcessInfo.processInfo.systemUptime - keyUp) * 1000).rounded()) }
    /// Loslassen als `Date` (für Wege, die noch mit `Date` rechnen)
    var keyUpDate: Date { Date().addingTimeInterval(keyUp - ProcessInfo.processInfo.systemUptime) }
}
