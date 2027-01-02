import Foundation
import TellCore

/// Eine Zeile im Verlauf (`DictationHistory`, `<home>/data/history.db`). Decodable für feste Render-Beispieldaten.
struct HistoryItem: Decodable, Sendable, Identifiable, Equatable {
    var id: Int
    var ts: Double?
    var app: String?
    var mode: String?
    var raw: String?
    var text: String?
    var corrected: String?
    var stt_ms: Double?
    var polish_ms: Double?
    var recording: String?
    var sourceFile: String?
    var audioURL: URL?

    enum CodingKeys: String, CodingKey { case id, ts, app, mode, raw, text, corrected, stt_ms, polish_ms }

    init(id: Int, ts: Double?, app: String?, mode: String?, raw: String?, text: String?, corrected: String? = nil,
         stt_ms: Double? = nil, polish_ms: Double? = nil) {
        self.id = id; self.ts = ts; self.app = app; self.mode = mode; self.raw = raw; self.text = text
        self.corrected = corrected; self.stt_ms = stt_ms; self.polish_ms = polish_ms
    }

    init(_ r: DictationHistory.Row) {
        self.init(id: r.id, ts: r.ts, app: r.app, mode: r.mode, raw: r.raw, text: r.text, corrected: r.corrected,
                  stt_ms: r.sttMs, polish_ms: r.polishMs)
        recording = r.recording
        sourceFile = r.sourceFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        if let d = try? c.decode(Double.self, forKey: .ts) { ts = d }
        else if let s = try? c.decode(String.self, forKey: .ts) {
            ts = Double(s) ?? ISO8601DateFormatter().date(from: s)?.timeIntervalSince1970
        }
        app = try? c.decode(String.self, forKey: .app)
        mode = try? c.decode(String.self, forKey: .mode)
        raw = try? c.decode(String.self, forKey: .raw)
        text = try? c.decode(String.self, forKey: .text)
        corrected = try? c.decode(String.self, forKey: .corrected)
        stt_ms = try? c.decode(Double.self, forKey: .stt_ms)
        polish_ms = try? c.decode(Double.self, forKey: .polish_ms)
    }

    /// Text, wie ihn Verlauf und Suche zeigen. Mitten im Satz eingefügte Diktate sind für ihr Ziel klein und mit Leerzeichen
    /// davor gespeichert (`ContextText.adapt`); für sich allein beginnt ein Eintrag groß. Befehle und Adressen bleiben.
    var displayText: String {
        if let corrected { return corrected.trimmingCharacters(in: .whitespacesAndNewlines) }
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode != Mode.code.rawValue, !ModeTable.isTerminal(app) else { return t }
        let first = t.drop(while: \.isWhitespace).prefix { !$0.isWhitespace }
        let word = first.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?…"))
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter && $0.isLowercase }) else { return t }
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    var latencyMs: Double? {
        if stt_ms == nil && polish_ms == nil { return nil }
        return (stt_ms ?? 0) + (polish_ms ?? 0)
    }
}
