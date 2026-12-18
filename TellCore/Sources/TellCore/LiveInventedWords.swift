import Foundation

/// `InventedWords` für die Live-Vorschau. Vorläufige Ergebnisse haben weder Wortzeiten noch Konfidenz, nur das Ende des
/// bisher gehörten Tons. Ein Wort, das schon dasteht, bevor irgendetwas zu hören war, kann niemand gesagt haben: es bleibt
/// verborgen, auch wenn der echte Satz dahinter beginnt. Jedes Ergebnis prüft das mit dem inzwischen gehörten Ton neu. Kommt
/// das erste Wort erst mit hörbarem Ton, bleibt es stehen, bis das erste endgültige Ergebnis Wortzeiten mitbringt.
public struct LiveInventedWords: Sendable {
    /// So viel vom Anfang der Aufnahme bleibt zum Prüfen im Speicher (bei 48 kHz unter 0,6 MB).
    static let keptSeconds = 6.0

    private let sampleRate: Double
    private let quietAfter: Double
    private var audio = Data()
    /// Das erste Wort und wie weit der Ton reichte, als es erschien.
    private var invented: (word: String, end: Double)?
    /// Das erste Wort kam mit hörbarem Ton.
    private var isAudible = false
    private var isDecided = false

    /// `quietAfter` wie bei `InventedWords.leading`.
    public init(sampleRate: Double, quietAfter: Double) {
        self.sampleRate = sampleRate
        self.quietAfter = quietAfter
    }

    public mutating func append(_ pcm16: Data) {
        guard !isDecided, Double(audio.count / 2) < Self.keptSeconds * sampleRate else { return }
        audio.append(pcm16)
    }

    /// `text` ohne das erfundene erste Wort. `end`: bis dahin (s) reicht der Ton hinter diesem Ergebnis. `words`: die
    /// Wortzeiten eines endgültigen Ergebnisses; mit ihm ist die Prüfung vorbei.
    public mutating func shown(_ text: String, end: Double, words: [InventedWords.Word]? = nil) -> String {
        guard !isDecided, words != nil || !isAudible else { return text }
        let pieces = text.split(whereSeparator: \.isWhitespace)
        guard let first = pieces.first.map(Self.letters), !first.isEmpty else { return text }
        defer {
            if words != nil {
                isDecided = true
                audio = Data()
            }
        }
        guard let heard = InventedWords.Audibility(pcm16: audio, sampleRate: sampleRate) else { return text }
        if let words {
            let checked = words.prefix { $0.end <= heardSeconds }
            let leading = InventedWords.leading(Array(checked), quietAfter: quietAfter, in: heard)
            if leading > 0 { return words.dropFirst(leading).map(\.text).joined() }
        } else if isQuiet(until: end, in: heard) {
            invented = (first, end)
            return ""
        }
        if let invented, invented.word == first, isQuiet(until: invented.end, in: heard) {
            return pieces.dropFirst().joined(separator: " ")
        }
        isAudible = true
        return text
    }

    /// Mit dem Spielraum, um den Ergebnisse dem letzten Tonblock vorausgehen.
    private var heardSeconds: Double { Double(audio.count / 2) / sampleRate + 0.1 }

    private func isQuiet(until end: Double, in heard: InventedWords.Audibility) -> Bool {
        end > 0 && end <= heardSeconds && heard.isQuiet(from: 0, to: end + quietAfter)
    }

    private static func letters(_ word: Substring) -> String { word.lowercased().filter(\.isLetter) }
}
