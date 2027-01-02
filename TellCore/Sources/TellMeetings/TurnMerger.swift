import Foundation

/// Führt Mikrofon- und Systemspur auf einer Zeitachse zusammen und markiert vermutetes Lautsprecher-Echo.
/// Regel (Astra-Review): Textgleichheit allein löscht nie eine Äußerung. Ein Mikrofon-Segment wird nur als Echo *markiert*,
/// wenn es zeitlich überwiegend mit einem System-Segment überlappt, fast denselben Wortlaut hat und lang genug ist, dass
/// zwei Menschen es nicht zufällig gleichzeitig sagen (ein gleichzeitiges „ja“ beider bleibt zwei Äußerungen).
public enum TurnMerger {
    public struct Config: Sendable {
        /// Anteil des Mikrofon-Segments, der zeitlich im System-Segment liegen muss
        public var minTimeOverlap = 0.5
        /// Wort-Jaccard ab dem Wortlaut als gleich gilt
        public var minSimilarity = 0.75
        /// Mindestlänge in Wörtern, unter der nie Echo angenommen wird
        public var minWords = 4
        /// Echo kommt nach dem Original: Mikrofon darf höchstens so viel früher beginnen (s)
        public var maxLead = 0.3
        public init() {}
    }

    public static func merge(_ segments: [TranscriptSegment], config: Config = Config()) -> [TranscriptSegment] {
        var out = segments.sorted { $0.t0 == $1.t0 ? $0.id < $1.id : $0.t0 < $1.t0 }
        let system = out.filter { if case .system = $0.source { true } else { false } }
        for i in out.indices where out[i].source == .microphone || out[i].source == .room {
            let mic = out[i]
            guard TextTools.words(mic.text).count >= config.minWords, !mic.isSuspectedEcho else { continue }
            let dur = max(0.001, mic.t1 - mic.t0)
            let match = system.first { sys in
                let ov = min(mic.t1, sys.t1) - max(mic.t0, sys.t0)
                return ov / dur >= config.minTimeOverlap
                    && mic.t0 >= sys.t0 - config.maxLead
                    && TextTools.jaccard(mic.text, sys.text) >= config.minSimilarity
                    && NumberGuard.hasNegation(mic.text) == NumberGuard.hasNegation(sys.text)
                    && NumberGuard.quantities(mic.text).map(\.raw) == NumberGuard.quantities(sys.text).map(\.raw)
            }
            if let match { out[i].flags.append(.suspectedEcho(of: match.id)) }
        }
        return out
    }

    /// Segmente, die in Synthese und Suche zählen (Echo bleibt im Transkript sichtbar, aber nicht doppelt in der Synthese).
    public static func effective(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.filter { !$0.isSuspectedEcho }
    }
}
