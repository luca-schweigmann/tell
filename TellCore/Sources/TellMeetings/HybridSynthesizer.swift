import Foundation
import TellCore

/// Erzeugt aus Notiz + Belegsegmenten Aussagen mit Belegen. Implementierungen: Apples On-Device-Modell
/// (`FoundationModelsEnricher`, Standard), deterministisch (`ExtractiveEnricher`, Rückfall), weitere lokale Modelle über
/// `FoundationModelsEnricher.Generate`. Der Synthesizer prüft jede Aussage selbst, egal wer sie erzeugt.
public protocol NoteEnricher: Sendable {
    var name: String { get }
    /// nil = rein lokal, sonst der Endpunkt, der eine `CloudPermit` braucht
    var endpoint: URL? { get }
    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim]
}

/// Lokal und deterministisch: liefert die wörtlichen Sätze aus den Belegsegmenten, die zur Notiz passen, als Kandidaten.
/// Der Synthesizer prüft jede Zeile mit `NumberGuard` und verdichtete Zeilen zusätzlich mit `NoteStyle`.
public struct ExtractiveEnricher: NoteEnricher {
    public let name = "extractive-v1"
    public let endpoint: URL? = nil
    /// Grenze für Vorschläge zur Verdichtung. Wörtliche Korrekturen bleiben auch danach erhalten.
    public var maxPerNote = 3
    public init() {}

    public func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        let noteWords = TextTools.contentWords(note.text)
        if noteWords.isEmpty {
            return HybridSynthesizer.sources(for: note.text, in: evidence, segments: meeting.segments).compactMap {
                guard TranscriptStatement($0.quote) != nil else { return nil }
                return EvidencedClaim(text: $0.quote, kind: .fact, evidence: [$0])
            }
        }
        var out: [EvidencedClaim] = []
        for seg in evidence {
            for s in TextTools.sentences(seg.text) where TextTools.overlap(noteWords, TextTools.contentWords(s)) > 0 {
                guard out.count < maxPerNote || TranscriptStatement.needsOriginal(s),
                      let statement = TranscriptStatement(s) else { continue }
                out.append(statement.claim(in: seg))
            }
        }
        return out
    }
}

public struct RejectedClaim: Codable, Sendable, Hashable {
    public var claim: EvidencedClaim
    public var reasons: [String]
}

public struct EnrichedBullet: Codable, Sendable {
    public var noteId: String
    /// Lucas Wortlaut, unverändert
    public var original: String
    public var typedAtOffset: Double
    public var scope: NoteAnchoring.Scope
    public var claims: [EvidencedClaim]
    /// Belege für Zahlen in Lucas eigener Zeile (gleicher Wert und gleiche Einheit im verankerten Transkript)
    public var sources: [Evidence]? = nil
}

public struct GapTopic: Codable, Sendable, Hashable {
    public var t0: Double
    public var t1: Double
    public var segmentIds: [String]
    public var keywords: [String]
    public var excerpt: Evidence
    /// verdichtete Zeile zum Auszug (nil = ließ sich nicht sicher verdichten, dann nur Stichworte)
    public var line: String? = nil
}

public struct MeetingSummary: Codable, Sendable {
    public var bullets: [EnrichedBullet]
    public var gaps: [GapTopic]
    public var todos: [EvidencedClaim]
    public var unsure: [RejectedClaim]
    public var enricher: String
    /// Weitere Entscheidungen und bei leerem Notizblatt der Überblick, jeweils mit Originalstelle.
    public var overview: [EvidencedClaim] = []
    /// Nach einer Zeitüberschreitung ist die Extraktion sofort lesbar. Beim nächsten Öffnen erneut versuchen.
    public internal(set) var provisional: Bool?
    public var guardVersion = "numberguard-claim-binding-v1"
}

public struct HybridSynthesizer: Sendable {
    public enum Failure: Error, Equatable {
        /// Enricher will ins Netz, das Profil erlaubt es nicht (für `point`/`kunde` immer)
        case networkNotPermitted(host: String, profile: MeetingPrivacyProfile)
    }

    public let enricher: any NoteEnricher
    public let permit: CloudPermit?
    public var window = NoteAnchoring.Window()

    public init(enricher: any NoteEnricher = FoundationModelsEnricher(), permit: CloudPermit? = nil) {
        self.enricher = enricher; self.permit = permit
    }

    /// Ein Budget für alle Stichpunkte und Abschnitte einer interaktiven Zusammenfassung.
    public init(interactive enricher: any NoteEnricher, budget: Duration = .seconds(8)) {
        if var model = enricher as? FoundationModelsEnricher {
            model.deadline = .now + budget
            self.init(enricher: model)
        } else {
            self.init(enricher: enricher)
        }
    }

    static let noteTodoPrefixes = ["todo", "to-do", "to do", "[ ]", "→", "->", "aufgabe:"]

    static func isDecision(_ s: String) -> Bool { TranscriptStatement(s)?.kind == .decision }
    static func isCommitment(_ s: String) -> Bool { TranscriptStatement(s)?.kind == .todo }

    public func synthesize(_ meeting: Meeting) async throws -> MeetingSummary {
        if let url = enricher.endpoint {
            let host = url.host?.lowercased() ?? url.absoluteString
            guard let permit, permit.profile == meeting.profile, permit.host == host,
                  meeting.profile.cloudPermit(for: url, userClicked: true) != nil else {
                throw Failure.networkNotPermitted(host: host, profile: meeting.profile)
            }
        }
        let segments = TurnMerger.merge(meeting.segments)
        let effective = TurnMerger.effective(segments)
        let anchors = NoteAnchoring.anchor(notes: meeting.notes, segments: segments, window: window)
        var bullets: [EnrichedBullet] = []
        var unsure: [RejectedClaim] = []
        var usedSegments = Set<String>()
        var claimedSegments = Set<String>()
        var provisional = false

        for (note, anchor) in zip(meeting.notes, anchors) {
            try Task.checkCancellation()
            let evidence = anchor.segmentIds.compactMap { id in effective.first { $0.id == id } }
            let raw: [EvidencedClaim]
            if evidence.isEmpty { raw = [] }
            else if let model = enricher as? FoundationModelsEnricher {
                raw = try await model.enrich(note: note, evidence: evidence, meeting: meeting, provisional: &provisional)
            } else {
                raw = try await enricher.enrich(note: note, evidence: evidence, meeting: meeting)
            }
            var kept: [EvidencedClaim] = []
            func consider(_ c: EvidencedClaim) {
                switch refine(c, note: note.text, segments: segments, notes: meeting.notes) {
                case .keep(let k):
                    if !kept.contains(where: { $0.text == k.text }) { kept.append(k) }
                    k.evidence.forEach { claimedSegments.insert($0.segmentId) }
                case .redundant:
                    c.evidence.forEach { claimedSegments.insert($0.segmentId) }
                case .reject(let r):
                    unsure.append(r)
                }
            }
            raw.forEach(consider)
            // Ein verworfener Modellvorschlag darf die Originalstelle nicht verdecken.
            if let model = enricher as? FoundationModelsEnricher, model.generate != nil,
               evidence.contains(where: { TranscriptStatement.needsOriginal($0.text) }) {
                let covered = Set(kept.flatMap(\.evidence))
                let originals = try await model.fallback.enrich(note: note, evidence: evidence, meeting: meeting)
                for c in originals where TranscriptStatement.needsOriginal(c.text) && covered.isDisjoint(with: c.evidence) {
                    consider(c)
                }
            }
            anchor.windowSegmentIds.forEach { usedSegments.insert($0) }
            anchor.segmentIds.forEach { usedSegments.insert($0) }
            let sources = Self.sources(for: note.text, in: evidence, segments: segments)
            bullets.append(EnrichedBullet(noteId: note.id, original: note.text, typedAtOffset: note.typedAtOffset,
                                          scope: anchor.scope, claims: kept, sources: sources.isEmpty ? nil : sources))
        }

        // To-dos: nur aus Lucas Notizen oder einer Zusage im Transkript, nie erfunden
        var todos: [EvidencedClaim] = []
        for note in meeting.notes {
            let l = note.text.lowercased().trimmingCharacters(in: .whitespaces)
            if Self.noteTodoPrefixes.contains(where: { l.hasPrefix($0) }) {
                todos.append(EvidencedClaim(text: note.text, kind: .todo, origin: .userNote(noteId: note.id), evidence: []))
            }
        }
        for seg in effective {
            for sentence in TextTools.sentences(seg.text) {
                guard let statement = TranscriptStatement(sentence), statement.kind == .todo else { continue }
                let c = statement.claim(in: seg)
                switch refine(c, note: "", segments: segments, notes: meeting.notes) {
                case .keep(let k): todos.append(k)
                case .redundant: break
                case .reject(let r): unsure.append(r)
                }
            }
        }

        let gaps = Self.gaps(effective.filter { !usedSegments.contains($0.id) && !claimedSegments.contains($0.id) }, all: segments)
        // dieselbe Aussage kann als Notiz-Ergänzung und als Zusage durchfallen: einmal zählen
        var seen = Set<String>()
        unsure = unsure.filter { seen.insert($0.claim.text + "|" + ($0.claim.evidence.first?.segmentId ?? "")).inserted }
        let overview = try Self.overview(effective, bullets: bullets, todos: todos)
        return MeetingSummary(bullets: bullets, gaps: gaps, todos: todos, unsure: unsure, enricher: enricher.name,
                              overview: overview, provisional: provisional ? true : nil)
    }

    /// Entscheidungen aus dem ganzen Gespräch, auch außerhalb der Notizfenster. Ohne Stichpunkte
    /// zusätzlich je 90 Sekunden ein belegter Satz. Keine weitere Modellrunde.
    private static func overview(_ segments: [TranscriptSegment], bullets: [EnrichedBullet],
                                 todos: [EvidencedClaim]) throws -> [EvidencedClaim] {
        let shown = (bullets.flatMap(\.claims) + todos).flatMap(\.evidence)
        var sections = Set<Double>()
        var lines: [EvidencedClaim] = []
        for seg in segments {
            try Task.checkCancellation()
            let section = (seg.t0 / 90).rounded(.down)
            for sentence in TextTools.sentences(seg.text) {
                guard let statement = TranscriptStatement(sentence), statement.kind != .todo else { continue }
                let decision = statement.kind == .decision
                let sample = bullets.isEmpty && sections.count < 12 && !sections.contains(section)
                    && TextTools.contentWords(sentence).count >= 3
                let repeated = decision ? nil : lines.firstIndex {
                    $0.text == sentence && $0.evidence.first?.speakerId == seg.attribution.speakerId
                }
                guard decision || sample || repeated != nil,
                      !shown.contains(where: { $0.segmentId == seg.id && sentence.contains($0.quote) }) else { continue }
                let c = statement.claim(in: seg)
                guard NumberGuard.verify(c, segments: segments).isEmpty else { continue }
                if let index = repeated {
                    if lines[index].evidence.last != c.evidence.first { lines[index].evidence += c.evidence }
                    continue
                }
                lines.append(c)
                if !decision { sections.insert(section) }
            }
        }
        return lines
    }

    enum Refined { case keep(EvidencedClaim), redundant, reject(RejectedClaim) }

    /// Verdichtete Zeilen müssen NoteStyle bestehen. Bei Korrekturen bleibt der Wortlaut am Beleg.
    func refine(_ c: EvidencedClaim, note: String, segments: [TranscriptSegment], notes: [MeetingNote]) -> Refined {
        func checked(_ claim: EvidencedClaim) -> Refined {
            let violations = NumberGuard.verify(claim, segments: segments, notes: notes)
            return violations.isEmpty ? .keep(claim) : .reject(RejectedClaim(claim: claim, reasons: violations.map(\.description)))
        }
        if case .userNote = c.origin { return checked(c) }
        if let quote = c.evidence.first?.quote, TranscriptStatement.needsOriginal(quote) {
            return checked(c)
        }
        if NoteStyle.issues(c.text, kind: c.kind, segments: segments).isEmpty {
            if !note.isEmpty, NoteCondenser.isCovered(c.text, by: note) { return .redundant }
            return checked(c)
        }
        guard let candidates = NoteCondenser.candidates(c.text, kind: c.kind, note: note) else { return .redundant }
        var reasons = ["nicht sicher verdichtet"]
        for t in candidates {
            var k = c
            k.text = t
            let v = NumberGuard.verify(k, segments: segments, notes: notes)
            let style = NoteStyle.issues(t, kind: k.kind, segments: segments)
            if v.isEmpty && style.isEmpty { return .keep(k) }
            reasons = v.map(\.description) + style.map(\.description)
        }
        return .reject(RejectedClaim(claim: c, reasons: reasons))
    }

    /// Belege für Zahlen in Lucas Zeile: Satz aus dem verankerten Transkript mit gleichem Wert (und gleicher Einheit,
    /// wenn beide eine haben). Lucas Zahl bleibt Nutzerquelle; der Beleg zeigt nur, wer sie wann gesagt hat.
    static func sources(for note: String, in evidence: [TranscriptSegment], segments: [TranscriptSegment]) -> [Evidence] {
        var out: [Evidence] = []
        for q in NumberGuard.quantities(note) {
            search: for seg in evidence {
                for s in TextTools.sentences(seg.text) {
                    if NumberGuard.quantities(s).contains(where: { $0.value == q.value && (q.unit == nil || $0.unit == nil || $0.unit == q.unit) }) {
                        let e = Evidence(segment: seg, quote: s)
                        guard NumberGuard.verify(EvidencedClaim(text: s, kind: .fact, evidence: [e]), segments: segments).isEmpty else { continue }
                        if !out.contains(e) { out.append(e) }
                        break search
                    }
                }
            }
        }
        return out
    }

    /// Zusammenhängende, nicht notierte Transkriptteile (Abstand ≤ 90 s) als Themen mit wörtlichem Auszug.
    static func gaps(_ segs: [TranscriptSegment], all: [TranscriptSegment] = [], minWords: Int = 6) -> [GapTopic] {
        let relevant = segs.filter { TextTools.contentWords($0.text).count >= minWords }.sorted { $0.t0 < $1.t0 }
        var groups: [[TranscriptSegment]] = []
        for s in relevant {
            if let last = groups.last?.last, s.t0 - last.t1 <= 90 { groups[groups.count - 1].append(s) } else { groups.append([s]) }
        }
        return groups.map { g in
            var freq: [String: Int] = [:]
            for s in g { for w in TextTools.contentWords(s.text) where w.count >= 4 { freq[w, default: 0] += 1 } }
            let kw = freq.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(3).map(\.key)
            let first = g[0]
            let sentence = TextTools.sentences(first.text).first ?? first.text
            // verdichtete Zeile: erster Satz der Gruppe, der Verdichtung, Stil und NumberGuard besteht
            var line: String?, excerpt = Evidence(segment: first, quote: sentence)
            search: for seg in g {
                for s in TextTools.sentences(seg.text) {
                    guard TranscriptStatement(s) != nil, !TranscriptStatement.needsOriginal(s) else { continue }
                    for t in NoteCondenser.candidates(s, kind: .fact, note: "") ?? [] {
                        let claim = EvidencedClaim(text: t, kind: .fact, evidence: [Evidence(segment: seg, quote: s)])
                        if NumberGuard.verify(claim, segments: all.isEmpty ? segs : all).isEmpty,
                           NoteStyle.issues(t, kind: .fact, segments: all.isEmpty ? segs : all).isEmpty {
                            line = t; excerpt = claim.evidence[0]; break search
                        }
                    }
                }
            }
            return GapTopic(t0: first.t0, t1: g.last!.t1, segmentIds: g.map(\.id), keywords: kw, excerpt: excerpt, line: line)
        }
    }
}

/// Sprechender Titel (Vault-Regel: nie „New note“ oder reine Uhrzeit-Platzhalter wie „Meeting 07:50 Uhr“).
public enum MeetingTitle {
    static let placeholders: Set<String> = ["", "new note", "neue notiz", "untitled", "meeting", "notiz", "gespräch"]

    /// Erkennt leere oder generische Zeitstempel-Titel („Meeting 07:50 Uhr“, „Meeting 7.50 Uhr“, „Gespräch 14:20“).
    public static func isPlaceholder(_ title: String) -> Bool {
        let trimmed = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if placeholders.contains(trimmed) { return true }
        return trimmed.range(
            of: #"^(meeting|gespräch|notiz|aufnahme)\s+\d{1,2}[:.]\d{2}(\s*uhr)?$"#,
            options: .regularExpression
        ) != nil
    }

    public static func make(current: String, calendarTitle: String?, attendees: [Attendee], owner: Attendee,
                            segments: [TranscriptSegment]) -> String {
        if !isPlaceholder(current) { return current }
        if let c = calendarTitle?.trimmingCharacters(in: .whitespaces), !isPlaceholder(c) { return c }
        let others = attendees.filter { $0.name != owner.name }.map(\.name)
        var freq: [String: Int] = [:]
        for s in segments { for w in TextTools.contentWords(s.text) where w.count >= 5 { freq[w, default: 0] += 1 } }
        let topic = freq.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(2).map { $0.key.capitalized }
        switch (others.isEmpty, topic.isEmpty) {
        case (false, false): return "\(others.joined(separator: ", ")): \(topic.joined(separator: " & "))"
        case (false, true): return "Gespräch mit \(others.joined(separator: ", "))"
        case (true, false): return topic.joined(separator: " & ")
        case (true, true): return "Gespräch"
        }
    }
}

// MARK: - Verdichtete Notizen (T5)

/// Regeln für jede ergänzte Zeile, egal welcher Enricher sie erzeugt hat: höchstens 14 Wörter, sachliche Form ohne
/// „ich“/„wir“/„du“, Entscheidung zuerst (`Beschluss: …`), kein Zitat. Zitat heißt: Token-Jaccard mit einem
/// Transkriptsegment oder einem seiner Sätze über 60 % (wie die Echo-Erkennung, Wortmengen ohne Groß/klein).
public enum NoteStyle {
    public static let maxWords = 14
    public static let maxOverlap = 0.6
    public static let decisionPrefix = "Beschluss:"

    /// Ich-, Wir- und Du-Form (das Gegenüber spricht nie in der ersten Person in Lucas Notizen)
    public static let personal: Set<String> = [
        "ich", "mich", "mir", "mein", "meine", "meinen", "meinem", "meiner", "meines",
        "wir", "uns", "unser", "unsere", "unseren", "unserem", "unserer", "unseres",
        "du", "dich", "dir", "dein", "deine", "deinen", "deinem", "deiner", "deines", "euch", "euer", "eure", "euren", "eurem", "eurer",
    ]

    public enum Issue: Sendable, Equatable, CustomStringConvertible {
        case tooLong(Int)
        case personal(String)
        case copied(segment: String, overlap: Double)
        case decisionNotFirst

        public var description: String {
            switch self {
            case .tooLong(let n): "\(n) Wörter (höchstens \(NoteStyle.maxWords))"
            case .personal(let w): "Ich-Form („\(w)“)"
            case .copied(let s, let o): "zu wörtlich aus \(s) (\(Int((o * 100).rounded())) %)"
            case .decisionNotFirst: "Beschluss steht nicht vorn"
            }
        }
    }

    /// Wörter wie gelesen: „1.500 €“ ist ein Wort, ein einzelnes „€“ keins
    public static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: \.isWhitespace).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
    }

    /// Höchste Token-Überlappung (Jaccard) der Zeile mit dem Segment oder einem seiner Sätze
    public static func overlap(_ line: String, with segment: String) -> Double {
        ([segment] + TextTools.sentences(segment)).map { TextTools.jaccard(line, $0) }.max() ?? 0
    }

    public static func issues(_ text: String, kind: EvidencedClaim.Kind, segments: [TranscriptSegment]) -> [Issue] {
        var out: [Issue] = []
        let n = wordCount(text)
        if n > maxWords { out.append(.tooLong(n)) }
        if let p = TextTools.words(text).first(where: personal.contains) { out.append(.personal(p)) }
        if kind == .decision, !text.hasPrefix(decisionPrefix) { out.append(.decisionNotFirst) }
        for s in segments {
            let o = overlap(text, with: s.text)
            if o > maxOverlap { out.append(.copied(segment: s.id, overlap: o)); break }
        }
        return out
    }
}

/// Deterministischer Verdichter (kein Modell, kein Netz): streicht Füllwörter, Artikel, Pronomen und Hilfsverben,
/// setzt `€`, `%` und `je`, stellt Beschlüsse nach vorn und macht aus Zusagen offene Punkte. Was er nicht sicher
/// umformen kann (unbekanntes Verb in der Ich-Form), gibt er nicht zurück. Rückgabe: Kandidaten, beste zuerst;
/// `nil` = die Zeile sagt nichts, was Lucas Notiz nicht schon sagt; leer = nicht sicher verdichtbar.
enum NoteCondenser {
    static let fillers: Set<String> = ["übrigens", "also", "ja", "halt", "eben", "mal", "genau", "okay", "ok", "äh", "ähm", "hm",
                                       "naja", "so", "dann", "eigentlich", "quasi", "sozusagen", "irgendwie", "schon", "doch",
                                       "wohl", "ganz", "einfach", "ursprünglich", "nämlich", "jedenfalls", "erstmal", "aber",
                                       "noch", "hallo", "super", "prima", "klar", "dass", "ehrlich"]
    static let articles: Set<String> = ["der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "eines"]
    static let pronouns: Set<String> = ["ich", "wir", "du", "ihr", "sie", "er", "es", "man", "mich", "mir", "dich", "dir", "uns",
                                        "euch", "ihm", "ihnen"]
    static let firstPerson: Set<String> = ["ich", "wir"]
    static let possessives: Set<String> = ["mein", "meine", "meinen", "meinem", "meiner", "meines", "unser", "unsere", "unseren",
                                           "unserem", "unserer", "unseres", "dein", "deine", "deinen", "deinem", "deiner", "deines",
                                           "euer", "eure", "euren", "eurem", "eurer"]
    static let auxiliaries: Set<String> = ["bin", "bist", "ist", "sind", "seid", "sein", "war", "waren", "warst", "hatte", "hatten",
                                           "hattest", "habe", "haben", "hast", "hat", "habt", "wird", "werden", "wirst", "werdet",
                                           "wurde", "wurden", "würde", "würden", "kann", "können", "kannst", "könnte", "könnten",
                                           "muss", "müssen", "musst", "müsste", "müssten", "soll", "sollen", "sollte", "sollten",
                                           "darf", "dürfen", "will", "wollen", "willst", "wollte", "wollten", "möchte", "möchten",
                                           "möchtest", "mag"]
    static let planWords: Set<String> = ["will", "wollen", "willst", "wollte", "wollten", "möchte", "möchten", "möchtest"]
    static let needWords: Set<String> = ["muss", "müssen", "musst", "müsste", "müssten"]
    static let hedges: Set<String> = ["glaube", "denke", "finde", "schätze", "meine", "sag", "sage"]
    /// Wörter neben „ich“/„wir“, die kein finites Verb sind
    static let functionWords: Set<String> = ["im", "in", "am", "an", "auf", "aus", "bei", "mit", "nach", "von", "vor", "zu", "zum",
                                             "zur", "für", "über", "um", "bis", "ab", "seit", "ohne", "gegen", "durch", "dann", "auch",
                                             "noch", "schon", "heute", "morgen", "jetzt", "gerade", "eigentlich", "ursprünglich",
                                             "wieder", "nicht", "nur", "gern", "gerne", "so", "da", "hier", "mal", "ja", "also",
                                             "übrigens", "vielleicht", "und", "oder", "aber", "uns", "dir", "mich", "mir", "dich"]
    static let decisionWords: Set<String> = ["beschlossen", "entschieden", "vereinbart", "festgelegt", "geeinigt", "abgemacht"]
    static let planCues = ["geplant", "ursprünglich", "eigentlich", "vorher", "zuerst", "angedacht", "vorgeschlagen", "überlegt"]
    /// Partizipien ohne eigene Aussage neben einer Zahl („2.000 Euro eingeplant“)
    static let weakParticiples: Set<String> = ["eingeplant", "vorgesehen", "angesetzt", "veranschlagt", "besprochen", "gesagt"]
    /// in der Redundanzprüfung ohne Gewicht
    static let ignorable: Set<String> = ["heute", "thema", "geht", "evtl"]
    static let months = ["januar", "februar", "märz", "april", "mai", "juni", "juli", "august", "september", "oktober",
                         "november", "dezember"]
    static let leadPrepositions: Set<String> = ["für", "bei", "zur", "zum", "mit", "wegen"]
    /// bleiben im Kern vor der Zahl stehen, sie ändern die Aussage („höchstens 45 Minuten“, „auf 85 %“)
    static let kernelQualifiers: Set<String> = ["höchstens", "mindestens", "ungefähr", "etwa", "circa", "ca", "über", "unter",
                                                "bis", "auf", "ab", "rund", "knapp", "fast", "maximal", "minimal"]

    struct Verb { var word: String?; var atEnd: Bool; var drop: Set<String> = [] }
    /// finite Verben der ersten Person, die sich sachlich umstellen lassen
    static let firstPersonVerbs: [String: Verb] = [
        "rechnen": Verb(word: "erwartet", atEnd: true, drop: ["mit"]), "rechne": Verb(word: "erwartet", atEnd: true, drop: ["mit"]),
        "erwarten": Verb(word: "erwartet", atEnd: true), "erwarte": Verb(word: "erwartet", atEnd: true),
        "planen": Verb(word: "geplant", atEnd: true), "plane": Verb(word: "geplant", atEnd: true),
        "brauchen": Verb(word: "nötig", atEnd: true), "brauche": Verb(word: "nötig", atEnd: true),
        "starten": Verb(word: "Start", atEnd: false), "starte": Verb(word: "Start", atEnd: false),
        "beginnen": Verb(word: "Beginn", atEnd: false), "beginne": Verb(word: "Beginn", atEnd: false),
        "treffen": Verb(word: "Treffen", atEnd: false, drop: ["uns"]),
        "machen": Verb(word: nil, atEnd: true), "mache": Verb(word: nil, atEnd: true),
        "nehmen": Verb(word: nil, atEnd: true), "nehme": Verb(word: nil, atEnd: true),
        "bleiben": Verb(word: "bleibt", atEnd: false),
    ]
    /// Zusage in der Ich-Form → Infinitiv des offenen Punkts
    static let commitVerbs: [String: String] = [
        "schicke": "schicken", "schick": "schicken", "sende": "senden", "mache": "machen", "kümmere": "kümmern",
        "melde": "melden", "schreibe": "schreiben", "bereite": "vorbereiten", "organisiere": "organisieren", "buche": "buchen",
        "kläre": "klären", "prüfe": "prüfen", "frage": "fragen", "rufe": "anrufen", "übernehme": "übernehmen",
        "besorge": "besorgen", "erstelle": "erstellen", "plane": "planen",
    ]
    static let separableParticles: Set<String> = ["nach", "an", "vor", "zurück", "ab", "mit", "auf", "ein", "zu"]
    static let weekdays = ["montag", "dienstag", "mittwoch", "donnerstag", "freitag", "samstag", "sonntag"]

    // MARK: Einstieg

    static func candidates(_ text: String, kind: EvidencedClaim.Kind, note: String) -> [String]? {
        var s = TextTools.normalizedSpaces(text)
        while let l = s.last, ".!?…".contains(l) { s.removeLast() }
        s = dropLeadIn(s)
        switch kind {
        case .todo:
            return commitment(s).map { [$0] } ?? []
        case .decision:
            var out: [String] = []
            if let d = decisionWithAlternative(s) { out.append(d) }
            guard let g = generic(s, note: note, decision: true) else { return out.isEmpty ? nil : out }
            return unique(out + g)
        case .fact:
            return generic(s, note: note, decision: false)
        }
    }

    /// Steht nichts in der Zeile, was die Notiz nicht schon sagt? (Zahlen gleich, Inhaltswörter gleich oder gleicher Anfang)
    static func isCovered(_ line: String, by note: String) -> Bool {
        let nw = TextTools.contentWords(note)
        let nq = Set(NumberGuard.quantities(note).map(\.value))
        guard NumberGuard.quantities(line).allSatisfy({ nq.contains($0.value) }) else { return false }
        return TextTools.contentWords(line).filter { !ignorable.contains($0) }.allSatisfy { w in
            nw.contains { $0 == w || TextTools.commonPrefix($0, w) >= 4 }
        }
    }

    // MARK: Bausteine

    /// „Noch was zur Halle: …“ → „…“ (Einleitung ohne Zahl, höchstens 5 Wörter)
    static func dropLeadIn(_ s: String) -> String {
        guard let i = s.firstIndex(of: ":") else { return s }
        let head = s[..<i]
        guard !head.contains(where: \.isNumber), head.split(separator: " ").count <= 5 else { return s }
        return s[s.index(after: i)...].trimmingCharacters(in: .whitespaces)
    }

    static let clauseSplit = try! NSRegularExpression(pattern: #"\s*[,;:]\s+(?:(?:aber|jedoch|und dann)\s+)?|\s+(?:aber|jedoch|und dann)\s+"#, options: [.caseInsensitive])

    static func clauses(_ s: String) -> [String] {
        let ns = s as NSString
        var out: [String] = [], cursor = 0
        for m in clauseSplit.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            cursor = NSMaxRange(m.range)
        }
        out.append(ns.substring(from: cursor))
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Wörter mit Satzzeichen-Rand entfernt; „12.“ (Ordinalzahl) bleibt
    static func tokens(_ clause: String) -> [String] {
        clause.split(whereSeparator: \.isWhitespace).compactMap { raw in
            var t = String(raw)
            while let f = t.first, "„“\"'(".contains(f) { t.removeFirst() }
            while let l = t.last, "“\"')!?,;:".contains(l) { t.removeLast() }
            if t.last == ".", !(t.dropLast().allSatisfy(\.isNumber) && t.count > 1) { t.removeLast() }
            return t.isEmpty ? nil : t
        }
    }

    static func isNumberToken(_ t: String) -> Bool { t.first?.isNumber == true }
    static func isLower(_ t: String) -> Bool { t.first?.isLowercase == true }

    static func isVerbLike(_ t: String) -> Bool {
        isLower(t) && t.allSatisfy(\.isLetter) && !functionWords.contains(t) && !auxiliaries.contains(t)
            && !articles.contains(t) && !pronouns.contains(t) && !fillers.contains(t)
    }

    enum Intent { case plan, need }

    struct Compressed {
        var tokens: [String]
        var unsafe = false
        var intent: Intent?
        var hasNumber: Bool { tokens.contains(where: NoteCondenser.isNumberToken) }
        var text: String { tokens.joined(separator: " ") }
    }

    static func compress(_ clause: String, decision: Bool, keepAdjectiveArticles: Bool = true) -> Compressed {
        var toks = tokens(clause)
        let lower = toks.map { $0.lowercased() }
        let n = toks.count
        var keep = [Bool](repeating: true, count: n)
        var intent: Intent?
        var unsafe = false
        var front: [String] = [], back: [String] = []
        var removedVerb = false

        // feste Wendungen ohne Inhalt
        let phrases: [[String]] = [["es", "geht", "um"], ["geht", "es", "um"], ["schön", "dass", "es", "klappt"], ["wie", "gesagt"],
                                   ["ehrlich", "gesagt"]]
        for p in phrases where n >= p.count {
            for i in 0...(n - p.count) where Array(lower[i..<(i + p.count)]) == p { for k in i..<(i + p.count) { keep[k] = false } }
        }
        for i in 0..<n {
            let w = lower[i]
            if fillers.contains(w) || articles.contains(w) || possessives.contains(w) || pronouns.contains(w) { keep[i] = false }
            // „für die neuen Fotos“: ohne Artikel stimmt die Endung nicht mehr
            if keepAdjectiveArticles, articles.contains(w), i + 2 < n, isLower(toks[i + 1]), toks[i + 1].hasSuffix("en") || toks[i + 1].hasSuffix("e"),
               toks[i + 2].first?.isUppercase == true, !functionWords.contains(lower[i + 1]) { keep[i] = true }
            if auxiliaries.contains(w) {
                keep[i] = false
                if planWords.contains(w) { intent = .plan } else if needWords.contains(w) { intent = .need }
            }
            if decision, decisionWords.contains(w) { keep[i] = false }
            let afterNumber = i > 0 && isNumberToken(lower[i - 1])
            if w == "pro" { toks[i] = "je" }
            if (w == "euro" || w == "eur") && afterNumber { toks[i] = "€" }
            if w == "prozent" && afterNumber { toks[i] = "%" }
            if w == "vielleicht" || w == "eventuell" { toks[i] = "evtl." }
        }
        // Ich-/Wir-Form: das finite Verb daneben muss bekannt sein, sonst nicht sicher
        for i in 0..<n where firstPerson.contains(lower[i]) {
            var found = false
            for j in [i + 1, i - 1] where j >= 0 && j < n {
                let v = lower[j]
                if auxiliaries.contains(v) { found = true; break }
                if lower[i] == "ich", j == i + 1, hedges.contains(v) { keep[j] = false; found = true; break }
                if let verb = firstPersonVerbs[v] {
                    keep[j] = false
                    removedVerb = true
                    if let d = ((j + 1)..<min(n, j + 3)).first(where: { verb.drop.contains(lower[$0]) }) { keep[d] = false }
                    if let word = verb.word { if verb.atEnd { back.append(word) } else { front.append(word) } }
                    found = true
                    break
                }
            }
            if !found, [i + 1, i - 1].contains(where: { $0 >= 0 && $0 < n && keep[$0] && isVerbLike(toks[$0]) }) { unsafe = true }
        }
        // „Wir nehmen am 9. Dezember auf“: ohne das Verb hängt die Partikel allein am Ende
        if removedVerb, let last = keep.lastIndex(of: true), separableParticles.contains(lower[last]) { keep[last] = false }
        var out = front + zip(toks, keep).filter(\.1).map(\.0)
        if intent == .plan {
            if let last = out.last, isLower(last), last.hasSuffix("en"), isVerbLike(last) { out.removeLast() }
            if !back.contains("geplant") { back.append("geplant") }
        }
        out += back
        return Compressed(tokens: out, unsafe: unsafe, intent: intent)
    }

    /// Stärkere Kürzung für dichte Sätze. Stufe 1: „von/bei“ vor Zahlen weg, führende Präposition ans Ende.
    /// Stufe 2: schwaches Partizip weg. Stufe 3: Satzglieder, die Lucas Notiz schon nennt, weg (Subjekt, Präpositionsteil).
    /// Stufe 4: nur der Kern (Zeitangabe, Zahl mit Einheit, Verneinung), nur für Teilsätze mit Zahl.
    static func reduced(_ c: Compressed, level: Int, note: String) -> Compressed {
        var t = c.tokens
        let noteWords = TextTools.contentWords(note)
        func covered(_ w: String) -> Bool {
            let l = w.lowercased()
            return noteWords.contains { $0 == l || (TextTools.commonPrefix($0, l) >= 5 && min($0.count, l.count) >= 5) }
        }
        func isNoun(_ w: String) -> Bool { w.first?.isUppercase == true && !isNumberToken(w) }
        if level >= 1 {
            t = t.enumerated().filter { i, w in
                !((w.lowercased() == "von" || w.lowercased() == "bei") && i + 1 < t.count && isNumberToken(t[i + 1]))
            }.map(\.1)
            if let f = t.first, leadPrepositions.contains(f.lowercased()), t.contains(where: isNumberToken),
               let end = t.dropFirst().firstIndex(where: isNoun), end + 1 < t.count, !t[...end].contains(where: isNumberToken),
               !isNumberToken(t[end + 1]) {
                t = Array(t[(end + 1)...]) + [f.lowercased()] + Array(t[1...end])
            }
        }
        if level >= 2 { t = t.filter { !weakParticiples.contains($0.lowercased()) } }
        if level >= 3, !noteWords.isEmpty {
            var out: [String] = []
            var i = 0
            while i < t.count {
                let l = t[i].lowercased()
                // Präpositionsteil bis zum Nomen, wenn das Nomen in der Notiz steht
                if functionWords.contains(l), !isNumberToken(t[i]), let end = t[(i + 1)...].prefix(3).firstIndex(where: isNoun),
                   covered(t[end]), !t[i...end].contains(where: isNumberToken), !(end + 1 < t.count && isNumberToken(t[end + 1])) {
                    i = end + 1; continue
                }
                if i == 0, isNoun(t[i]), covered(t[i]) { i += 1; continue }
                out.append(t[i]); i += 1
            }
            if out.contains(where: { isNoun($0) || isLower($0) }) { t = out }
        }
        if level >= 4 {
            guard c.hasNumber else { return Compressed(tokens: [], unsafe: c.unsafe, intent: c.intent) }
            var out: [String] = []
            for (i, w) in t.enumerated() {
                let l = w.lowercased()
                let next = i + 1 < t.count ? t[i + 1] : ""
                let prev = i > 0 ? t[i - 1] : ""
                if isNumberToken(w) || ["€", "%", "je", "nicht", "kein", "keine"].contains(l) || (isNoun(w) && (isNumberToken(prev) || prev.lowercased() == "je"))
                    || (kernelQualifiers.contains(l) && isNumberToken(next))
                    || (functionWords.contains(l) && isNoun(next) && !covered(next) && !isNumberToken(next)) || (isNoun(w) && !covered(w) && functionWords.contains(prev.lowercased())) {
                    out.append(w)
                }
            }
            // eine nackte Zahl ohne Einheit oder Bezug sagt nichts
            t = out.contains(where: { isNoun($0) || $0 == "€" || $0 == "%" }) ? out : []
        }
        var r = c
        r.tokens = t
        return r
    }

    static func generic(_ s: String, note: String, decision: Bool) -> [String]? {
        let parts = clauses(s).map { compress($0, decision: decision) }.filter { !$0.tokens.isEmpty }
        guard !parts.isEmpty else { return nil }
        let open = parts.filter { note.isEmpty || !isCovered($0.text, by: note) }
        guard !open.isEmpty else { return nil }
        // ohne sicheren Beleg für die Zahl kein Ersatzsatz: lieber weglassen
        if open.contains(where: { $0.unsafe && $0.hasNumber }) { return [] }
        let safe = open.filter { !$0.unsafe }
        guard !safe.isEmpty else { return [] }
        var groups = [safe]
        if safe.count > 1, let first = safe.first(where: \.hasNumber) { groups.append([first]) }
        var out: [String] = []
        // Reihenfolge: alle Teilsätze Stufe 0 bis 3, dann nur der erste Teilsatz mit Zahl, zuletzt der Kern
        let schedule = groups.flatMap { g in (0...3).map { (g, $0) } } + groups.map { ($0, 4) }
        for (group, level) in schedule {
            var used = group.map { reduced($0, level: level, note: note) }.filter { !$0.tokens.isEmpty }
            // zu lang: hintere Teilsätze ohne Zahl zuerst streichen
            while used.map({ NoteStyle.wordCount($0.text) }).reduce(0, +) > NoteStyle.maxWords - (decision ? 1 : 0),
                  let i = used.lastIndex(where: { !$0.hasNumber }), used.count > 1 {
                used.remove(at: i)
            }
            var line = used.map(\.text).joined(separator: ", ")
            guard !line.isEmpty else { continue }
            if used.contains(where: { $0.intent == .need }), !decision { line = "Offen: " + line }
            line = decision ? "\(NoteStyle.decisionPrefix) \(line)" : TextTools.capitalizedFirst(line)
            out.append(line)
        }
        return unique(out)
    }

    /// „ursprünglich 15 Euro pro Stunde geplant, aber 50 Euro pro Stunde beschlossen“ → „Beschluss: 50 € je Stunde statt 15 €“
    static func decisionWithAlternative(_ s: String) -> String? {
        let parts = clauses(s)
        guard let di = parts.firstIndex(where: { HybridSynthesizer.isDecision($0) }),
              let y = NumberGuard.quantities(parts[di]).last else { return nil }
        for (i, p) in parts.enumerated() where i != di {
            let l = p.lowercased()
            guard planCues.contains(where: l.contains),
                  let alt = NumberGuard.quantities(p).first(where: { $0.value != y.value && $0.unit == y.unit }) else { continue }
            let decided = compress(parts[di], decision: true).text
            guard !decided.isEmpty else { return nil }
            return "\(NoteStyle.decisionPrefix) \(decided) statt \(format(alt, in: p))"
        }
        return nil
    }

    /// Zahl mit Einheit wie in Notizen: „50 €“, „20 %“, „12. Januar“, sonst wie gesagt („3 Termine“)
    static func format(_ q: NumberGuard.Quantity, in clause: String) -> String {
        let ns = clause as NSString
        let digits = q.raw.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." || $0 == "," }
        var num = String(digits)
        while num.last == "." || num.last == "," { num.removeLast() }
        switch q.unit {
        case "EUR": return "\(num) €"
        case "%": return "\(num) %"
        default:
            let after = ns.substring(from: min(ns.length, q.location + (num as NSString).length)).lowercased()
            if let m = months.first(where: { after.hasPrefix(". \($0)") }) { return "\(num). \(m.prefix(1).uppercased() + m.dropFirst())" }
            return q.unit == nil ? num : q.raw
        }
    }

    /// Die Frist einer eindeutigen Zusage.
    static func deadline(_ words: [String]) -> Range<Int>? {
        if let b = words.firstIndex(where: { $0.lowercased() == "bis" }), b + 1 < words.endIndex {
            var end = b + 1
            while end + 1 < words.endIndex, isLower(words[end]) || isNumberToken(words[end]) && words[end].hasSuffix("."),
                  !weekdays.contains(words[end].lowercased()), !["heute", "morgen", "übermorgen"].contains(words[end]) { end += 1 }
            return b..<(end + 1)
        }
        for i in words.indices {
            let word = words[i].lowercased()
            if ["heute", "morgen", "übermorgen"].contains(word) { return i..<(i + 1) }
            if i + 1 < words.endIndex, word == "nächste" || (word == "am" && weekdays.contains(words[i + 1].lowercased())) {
                return i..<(i + 2)
            }
        }
        return nil
    }

    /// „Ich schicke dir bis Freitag den Entwurf für den Flyer“ → „Entwurf für Flyer schicken, bis Freitag“
    static func commitment(_ s: String) -> String? {
        for clause in clauses(s) {
            let toks = tokens(clause)
            let lower = toks.map { $0.lowercased() }
            guard let subject = lower.firstIndex(of: "ich"),
                  let action = [subject + 1, subject - 1].first(where: { lower.indices.contains($0) && commitVerbs[lower[$0]] != nil }),
                  let inf = commitVerbs[lower[action]] else { continue }
            var drop = Set([subject, action])
            var due: String?
            if let range = deadline(toks) {
                due = ([lower[range.lowerBound]] + toks[range.dropFirst()]).joined(separator: " ")
                drop.formUnion(range)
                if range.lowerBound > 0, lower[range.lowerBound - 1] == "erst" { drop.insert(range.lowerBound - 1) }
            }
            for (k, w) in lower.enumerated() where articles.contains(w) || possessives.contains(w) || fillers.contains(w)
                || ["dir", "dich", "euch", "ihnen", "mich", "uns", "ihm"].contains(w) { drop.insert(k) }
            var verb = inf
            if let last = lower.last, separableParticles.contains(last), toks.count - 1 > action, !drop.contains(toks.count - 1) {
                drop.insert(toks.count - 1)
                if !inf.hasPrefix(last) { verb = last + inf }
            }
            let object = toks.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
            guard !object.isEmpty || due != nil || verb == "anrufen" else { return nil }
            if object.contains(where: { NoteStyle.personal.contains($0.lowercased()) }) { return nil }
            let task = TextTools.capitalizedFirst((object + [verb]).joined(separator: " "))
            return due.map { "\(task), \($0)" } ?? task
        }
        return nil
    }

    static func unique(_ a: [String]) -> [String] {
        var seen = Set<String>()
        return a.filter { seen.insert($0).inserted }
    }
}

// MARK: - Zahlen mit Beleg (T5) und offene Punkte

/// Eine Zahl in einer Notizzeile, die ihren Beleg öffnet (UTF-16-Bereich im Text).
public struct NumberLink: Sendable, Hashable {
    public var location: Int
    public var length: Int
    public var text: String
    public var evidence: Evidence
}

extension HybridSynthesizer {
    /// Jede Zahl im Text mit dem Beleg, der denselben Wert (und dieselbe Einheit) wörtlich enthält.
    /// Für geprüfte Aussagen findet sich so für jede Zahl ein Beleg (NumberGuard hat genau das verlangt).
    public static func numberLinks(in text: String, evidence: [Evidence]) -> [NumberLink] {
        NumberGuard.numberSpans(text).compactMap { span in
            let e = evidence.first { e in
                NumberGuard.quantities(e.quote).contains { $0.value == span.value && (span.unit == nil || $0.unit == nil || $0.unit == span.unit) }
            }
            return e.map { NumberLink(location: span.location, length: span.length, text: span.text, evidence: $0) }
        }
    }

    /// Lucas Markierung am Zeilenanfang (`todo`, `[ ]`, `→`)
    public static func isTodoNote(_ text: String) -> Bool {
        let l = text.lowercased().trimmingCharacters(in: .whitespaces)
        return noteTodoPrefixes.contains { l.hasPrefix($0) }
    }

    /// „todo Flyer-Entwurf an Sam“ → „Flyer-Entwurf an Sam“
    public static func cleanTodo(_ t: String) -> String {
        var s = t.trimmingCharacters(in: .whitespaces)
        for p in ["todo:", "todo", "to-do:", "to-do", "to do", "[ ]", "→", "->", "aufgabe:"] where s.lowercased().hasPrefix(p) {
            s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        return s.isEmpty ? t : TextTools.capitalizedFirst(s)
    }

    static let dueStarts = ["bis ", "am ", "morgen", "übermorgen", "nächste ", "heute"]

    /// „Entwurf für Flyer schicken, bis Freitag“ → („Entwurf für Flyer schicken“, „bis Freitag“)
    public static func splitDue(_ text: String) -> (task: String, due: String?) {
        guard let r = text.range(of: ", ", options: .backwards) else { return (text, nil) }
        let tail = String(text[r.upperBound...])
        guard dueStarts.contains(where: { tail.lowercased().hasPrefix($0) }) else { return (text, nil) }
        return (String(text[..<r.lowerBound]), tail)
    }
}

/// Offener Punkt im Dokument: Kästchen, Text, Besitzer, Frist, Beleg.
public struct OpenItem: Sendable, Equatable {
    public var text: String
    /// Sprecher-ID des Besitzers (`owner` = Luca), nil = unbekannt
    public var ownerId: String?
    public var due: String?
    public var evidence: Evidence?
    /// steht in Lucas Notiz an dieser Stelle (sonst eigener Abschnitt „Offene Punkte“)
    public var noteId: String?
    /// Woran „erledigt“ hängt: an Lucas Notiz, sonst am Wortlaut (ändert der sich beim Zusammenfassen, ist der Punkt wieder offen).
    public var key: String { noteId.map { "n:\($0)" } ?? "t:\(text)" }

    public init(text: String, ownerId: String? = nil, due: String? = nil, evidence: Evidence? = nil, noteId: String? = nil) {
        self.text = text; self.ownerId = ownerId; self.due = due; self.evidence = evidence; self.noteId = noteId
    }

    /// Lucas `todo`-Zeilen (mit Besitzer und Frist aus der passenden Zusage) und Zusagen, die keine Notiz haben.
    public static func make(_ s: MeetingSummary) -> [OpenItem] {
        var items: [OpenItem] = []
        var used = Set<String>()
        let commitments = s.todos.filter { $0.origin == .transcript } + s.bullets.flatMap { $0.claims.filter { $0.kind == .todo } }
        for b in s.bullets where HybridSynthesizer.isTodoNote(b.original) {
            let text = HybridSynthesizer.cleanTodo(b.original)
            let words = TextTools.contentWords(text)
            var item = OpenItem(text: text, noteId: b.noteId)
            if let c = commitments.first(where: { !used.contains($0.text) && TextTools.overlap(words, TextTools.contentWords($0.text)) > 0 }) {
                used.insert(c.text)
                item.ownerId = c.speakerId ?? c.evidence.first?.speakerId
                item.due = HybridSynthesizer.splitDue(c.text).due
                item.evidence = c.evidence.first
            }
            items.append(item)
        }
        for c in s.todos where c.origin == .transcript && !used.contains(c.text) {
            used.insert(c.text)
            let d = HybridSynthesizer.splitDue(c.text)
            items.append(OpenItem(text: d.task, ownerId: c.speakerId ?? c.evidence.first?.speakerId, due: d.due, evidence: c.evidence.first))
        }
        return items
    }
}
