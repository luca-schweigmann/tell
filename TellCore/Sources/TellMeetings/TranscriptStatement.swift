/// Die Extraktion ordnet nur eindeutige Aussagen zu. Verneinungen und Kontraste bleiben im Wortlaut.
struct TranscriptStatement {
    let text: String
    let kind: EvidencedClaim.Kind

    private static let decisionCues = [
        "beschlossen", "entschieden", "vereinbart", "festgelegt", "machen wir", "einigen uns",
        "geeinigt", "abgemacht", "wir nehmen", "agreed", "decided"
    ]
    private static let commitmentCues = [
        "ich schicke", "ich schick", "schicke ich", "ich mache", "mache ich", "ich kümmere",
        "kümmere mich", "ich melde mich", "melde mich", "ich schreibe", "ich bereite", "bereite ich",
        "ich organisiere", "ich buche", "ich frage", "frage ich", "ich kläre", "kläre ich", "ich prüfe",
        "prüfe ich", "ich übernehme", "übernehme ich", "ich besorge", "ich erstelle", "ich sende", "ich rufe",
        "i will send", "i'll send"
    ]
    private static let tentative: Set<String> = [
        "vielleicht", "eventuell", "möglicherweise", "falls", "wenn", "würde", "würden",
        "könnte", "könnten", "maybe", "might", "if"
    ]

    private static func requiresOriginal(_ word: String) -> Bool {
        NumberGuard.isNegation(word) || word == "sondern" || word == "vertagt"
    }

    static func needsOriginal(_ sentence: String) -> Bool {
        TextTools.words(sentence).contains(where: requiresOriginal)
    }

    init?(_ sentence: String) {
        let words = TextTools.words(sentence)
        guard !sentence.contains("?"), !words.allSatisfy({ ["nein", "noch", "nicht", "nichts"].contains($0) }) else { return nil }
        text = sentence
        if words.contains(where: Self.requiresOriginal) {
            kind = .fact
            return
        }
        guard Self.tentative.isDisjoint(with: words) else { return nil }
        let lower = sentence.lowercased()
        if Self.commitmentCues.contains(where: lower.contains) { kind = .todo }
        else if Self.decisionCues.contains(where: lower.contains) { kind = .decision }
        else { kind = .fact }
    }

    func claim(in segment: TranscriptSegment) -> EvidencedClaim {
        EvidencedClaim(text: text, kind: kind, evidence: [Evidence(segment: segment, quote: text)],
                       speakerId: kind == .todo ? segment.attribution.speakerId : nil)
    }
}
