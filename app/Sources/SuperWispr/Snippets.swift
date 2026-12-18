import Foundation
import TellCore
import TellSync

/// Ein Voice-Snippet: gesprochener Auslöser → fester Text (D-007). Reine Daten, sync-fähig (stabile ID, Version aus
/// logischer Uhr + Geräte-ID, Löschmarker), damit ein späterer E2EE-Abgleich Einträge ohne Verlust vereinen kann.
struct Snippet: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var trigger: String
    var text: String
    /// logische Uhr: jede Änderung zählt hoch; beim Abgleich gewinnt die höhere, Gleichstand nach `device`
    var rev: Int
    var device: String
    var updated: Double
    /// Löschmarker: bleibt in der Datei, bis alle Geräte ihn gesehen haben
    var deleted: Bool = false
}

/// Datei-Inhalt von `snippets.json`: `{"format": "tell-snippets", "version": 1, "snippets": [...]}`.
struct SnippetFile: Codable, Sendable, Equatable {
    var format = SnippetFile.formatName
    var version = 1
    var snippets: [Snippet] = []
    static let formatName = "tell-snippets"

    /// sichtbare Snippets (ohne Löschmarker), nach Auslöser sortiert
    var active: [Snippet] { snippets.filter { !$0.deleted }.sorted { $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending } }
}

/// Lokale Ablage `<home>/data/snippets.json` (0600, atomar per `rename`, prozessübergreifend gesperrt), wie `LocalGlossaryStore`.
final class SnippetStore: Sendable {
    static let shared = SnippetStore()
    static let maxSnippets = 200
    static let maxTriggerWords = 6
    static let maxTextLength = 4_000

    private let fixedURL: URL?
    let device: String

    init(url: URL? = nil, device: String = SnippetStore.localDevice) {
        fixedURL = url
        self.device = device
    }

    var url: URL { fixedURL ?? SuperWisprHome.url.appendingPathComponent("data/snippets.json") }

    /// Stabile, anonyme Geräte-ID (nur für die Konfliktauflösung beim Abgleich, nie Hardware-Kennungen)
    static var localDevice: String {
        let key = "tellSnippetDeviceID"
        if let id = UserDefaults.standard.string(forKey: key), !id.isEmpty { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func load() -> SnippetFile { read(at: url) }
    var active: [Snippet] { load().active }

    enum AddResult: Equatable { case added(Snippet), updated(Snippet), invalid(String) }

    /// Neu anlegen oder (gleicher Auslöser) Text ersetzen.
    @discardableResult
    func upsert(trigger: String, text: String, now: Date = Date()) -> AddResult {
        let t = SnippetEngine.cleanTrigger(trigger)
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = SnippetEngine.problem(trigger: t, text: body) { return .invalid(problem) }
        return mutate(or: .invalid("Ließ sich nicht speichern.")) { f, dataURL in
            let key = SnippetEngine.key(t)
            if let i = f.snippets.firstIndex(where: { SnippetEngine.key($0.trigger) == key }) {
                var s = f.snippets[i]
                s.trigger = t; s.text = body; s.rev += 1; s.device = device; s.updated = now.timeIntervalSince1970
                let wasDeleted = s.deleted
                s.deleted = false
                f.snippets[i] = s
                guard write(f, to: dataURL) else { return .invalid("Ließ sich nicht speichern.") }
                return wasDeleted ? .added(s) : .updated(s)
            }
            guard f.snippets.filter({ !$0.deleted }).count < Self.maxSnippets else { return .invalid("Höchstens \(Self.maxSnippets) Snippets.") }
            let s = Snippet(id: UUID().uuidString.lowercased(), trigger: t, text: body, rev: 1, device: device,
                            updated: now.timeIntervalSince1970)
            f.snippets.append(s)
            guard write(f, to: dataURL) else { return .invalid("Ließ sich nicht speichern.") }
            return .added(s)
        }
    }

    /// Löschen = Löschmarker setzen (Version zählt hoch). true = es gab ihn.
    @discardableResult
    func remove(id: String, now: Date = Date()) -> Bool {
        mutate(or: false) { f, dataURL in
            guard let i = f.snippets.firstIndex(where: { $0.id == id && !$0.deleted }) else { return false }
            f.snippets[i].deleted = true
            f.snippets[i].rev += 1
            f.snippets[i].device = device
            f.snippets[i].updated = now.timeIntervalSince1970
            return write(f, to: dataURL)
        }
    }

    struct MergeResult: Equatable { var added = 0; var updated = 0; var removed = 0
        var isEmpty: Bool { added == 0 && updated == 0 && removed == 0 }
    }

    /// Gewählte Datei importieren: je ID gewinnt die höhere Version, Gleichstand nach Geräte-ID. Hier Gelöschtes kommt
    /// zurück, sonst wäre die eigene Sicherung wertlos. Idempotent. Der Geräte-Sync geht über `applySynced`.
    @discardableResult
    func merge(_ other: SnippetFile) -> MergeResult {
        mutate(or: MergeResult()) { f, dataURL in
            let (merged, r) = Self.merge(f, other)
            guard !r.isEmpty else { return r }
            f = merged
            return write(f, to: dataURL) ? r : MergeResult()
        }
    }

    /// Reine Vereinigung (testbar).
    static func merge(_ mine: SnippetFile, _ other: SnippetFile) -> (SnippetFile, MergeResult) {
        var out = mine
        var r = MergeResult()
        for s in other.snippets {
            if let i = out.snippets.firstIndex(where: { $0.id == s.id }) {
                let cur = out.snippets[i]
                if cur.deleted, !s.deleted {
                    let key = SnippetEngine.key(s.trigger)
                    guard !out.snippets.contains(where: { !$0.deleted && SnippetEngine.key($0.trigger) == key }) else { continue }
                    out.snippets[i] = s
                    out.snippets[i].rev = max(s.rev, cur.rev + 1)
                    r.added += 1
                    continue
                }
                guard s.rev > cur.rev || (s.rev == cur.rev && s.device > cur.device && s != cur) else { continue }
                if s.deleted && !cur.deleted { r.removed += 1 } else if !s.deleted { r.updated += 1 }
                out.snippets[i] = s
            } else if let i = out.snippets.firstIndex(where: { !$0.deleted && !s.deleted && SnippetEngine.key($0.trigger) == SnippetEngine.key(s.trigger) }) {
                // gleicher Auslöser, andere ID (auf zwei Geräten unabhängig angelegt): neuere Änderung gewinnt, alte wird Löschmarker
                let cur = out.snippets[i]
                if s.updated > cur.updated {
                    out.snippets[i].deleted = true; out.snippets[i].rev += 1
                    out.snippets.append(s); r.updated += 1
                }
            } else {
                out.snippets.append(s)
                if !s.deleted { r.added += 1 }
            }
        }
        return (out, r)
    }

    // MARK: Geräte-Sync (TellSync)

    /// Sichtbare Snippets als Sync-Export (Versionen führt das Sync-Replikat, Löschungen werden dort Grabsteine)
    func syncExport() throws -> [SyncSnippet] {
        let dataURL = url
        return try StoreFileLock.withExclusiveLock(for: dataURL) {
            try readForSync(at: dataURL).active.map { SyncSnippet(id: $0.id, trigger: $0.trigger, text: $0.text, updated: $0.updated) }
        }
    }

    enum SyncFailure: Error { case readFailed, writeFailed }

    /// Zusammengeführten Sync-Stand übernehmen: Neues anlegen, Geändertes ersetzen, drüben Gelöschtes als Löschmarker.
    /// Gleicher Auslöser mit zwei IDs (auf zwei Geräten getrennt angelegt): die neuere bleibt. true = Datei geändert.
    @discardableResult
    func applySynced(_ received: [SyncSnippet], comparedTo baseline: [SyncSnippet], now: Date = Date()) throws -> Bool {
        let dataURL = url
        return try StoreFileLock.withExclusiveLock(for: dataURL) {
            var f = try readForSync(at: dataURL)
            let current = f.active.map { SyncSnippet(id: $0.id, trigger: $0.trigger, text: $0.text, updated: $0.updated) }
            let synced = SyncExport.applyingPeerChanges(from: baseline, to: received, onto: current, id: \.id)
            let before = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let locallyEdited = Set(current.filter { $0 != before[$0.id] }.map(\.id))
            var changed = false
            func bump(_ i: Int) {
                f.snippets[i].rev += 1; f.snippets[i].device = device; f.snippets[i].updated = now.timeIntervalSince1970
                changed = true
            }
            let ids = Set(synced.map(\.id))
            for s in synced {
                if let i = f.snippets.firstIndex(where: { $0.id == s.id }) {
                    guard f.snippets[i].deleted || f.snippets[i].trigger != s.trigger || f.snippets[i].text != s.text
                            || f.snippets[i].updated != s.updated else { continue }
                    f.snippets[i].trigger = s.trigger; f.snippets[i].text = s.text; f.snippets[i].deleted = false
                    bump(i)
                    f.snippets[i].updated = s.updated
                } else {
                    f.snippets.append(Snippet(id: s.id, trigger: s.trigger, text: s.text, rev: 1, device: device, updated: s.updated))
                    changed = true
                }
            }
            for i in f.snippets.indices where !f.snippets[i].deleted && !ids.contains(f.snippets[i].id) {
                f.snippets[i].deleted = true
                bump(i)
            }
            var byKey: [String: Int] = [:]
            for i in f.snippets.indices where !f.snippets[i].deleted {
                let k = SnippetEngine.key(f.snippets[i].trigger)
                guard let j = byKey[k] else { byKey[k] = i; continue }
                let iEdited = locallyEdited.contains(f.snippets[i].id)
                let jEdited = locallyEdited.contains(f.snippets[j].id)
                let older = iEdited != jEdited ? (iEdited ? j : i) : (f.snippets[i].updated < f.snippets[j].updated ? i : j)
                f.snippets[older].deleted = true
                bump(older)
                byKey[k] = older == i ? j : i
            }
            guard changed else { return false }
            guard write(f, to: dataURL) else { throw SyncFailure.writeFailed }
            return true
        }
    }

    // MARK: Export / Import

    static func exportData(_ f: SnippetFile) -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? e.encode(f)
    }

    /// nil = keine Snippet-Datei (fremdes JSON, Glossar, kaputt)
    static func parse(_ data: Data) -> SnippetFile? {
        guard let f = try? JSONDecoder().decode(SnippetFile.self, from: data), f.format == SnippetFile.formatName else { return nil }
        return f
    }

    // MARK: Datei

    private func mutate<Result>(or fallback: Result, _ change: (inout SnippetFile, URL) -> Result) -> Result {
        let dataURL = url
        return (try? StoreFileLock.withExclusiveLock(for: dataURL) {
            var file = read(at: dataURL)
            return change(&file, dataURL)
        }) ?? fallback
    }

    private func read(at url: URL) -> SnippetFile {
        (try? readForSync(at: url)) ?? SnippetFile()
    }

    private func readForSync(at url: URL) throws -> SnippetFile {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return SnippetFile() }
        guard let file = Self.parse(data) else { throw SyncFailure.readFailed }
        return file
    }

    private func write(_ f: SnippetFile, to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        guard let data = Self.exportData(f) else { return false }
        let tmp = dir.appendingPathComponent(".snippets-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(tmp.path, url.path) == 0 else { try? fm.removeItem(at: tmp); return false }
        chmod(url.path, 0o600)
        return true
    }
}

/// Ersetzen von Snippet-Auslösern im erkannten Text: deterministisch, ohne Modell, ohne Fuzzy-Match über Wortgrenzen.
/// Groß/klein, Satzzeichen am Rand und Bindestrich vs. Leerzeichen zählen nicht („Kalender-Link“ = „Kalender Link“ =
/// „Kalenderlink“, weil der Auslöser selbst den Bindestrich hat). Steht der Auslöser allein, wird das ganze Diktat ersetzt.
enum SnippetEngine {
    struct Hit: Equatable, Sendable {
        var trigger: String
        /// gesprochene Wörter, die ersetzt wurden (für `Wörtlich`)
        var spoken: String
        var alone: Bool
    }

    struct Expansion: Equatable, Sendable {
        var text: String
        var hits: [Hit]
        var changed: Bool { !hits.isEmpty }
    }

    /// Normalform eines Auslösers (Vergleich, Doppelte erkennen)
    static func key(_ trigger: String) -> String { tokens(trigger).map(\.word).joined(separator: " ") }

    static func cleanTrigger(_ t: String) -> String {
        t.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).subtracting(CharacterSet(charactersIn: "-")))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    /// Grund, warum ein Snippet nicht geht (nil = ok)
    static func problem(trigger: String, text: String) -> String? {
        let words = tokens(trigger)
        if words.isEmpty { return "Der Auslöser fehlt." }
        if words.count > SnippetStore.maxTriggerWords { return "Auslöser höchstens \(SnippetStore.maxTriggerWords) Wörter." }
        if text.isEmpty { return "Der Text fehlt." }
        if text.count > SnippetStore.maxTextLength { return "Text höchstens \(SnippetStore.maxTextLength) Zeichen." }
        // ein einzelnes Allerweltswort würde ständig zünden
        if words.count == 1, words[0].word.count < 4 || commonWords.contains(words[0].word) { return "Nimm ein eindeutigeres Wort." }
        return nil
    }

    private static let commonWords: Set<String> = ["aber", "auch", "dann", "dass", "doch", "eine", "einen", "einem", "einer", "hallo",
                                                   "heute", "jetzt", "mein", "meine", "nicht", "noch", "oder", "schon", "sehr", "wenn",
                                                   "wird", "danke", "bitte", "gerne", "this", "that", "with", "have"]

    /// Wort mit Lage im Text (UTF-16-Bereich von Wortanfang bis Wortende) und ob davor ein Bindestrich stand
    struct Token: Equatable { var word: String; var range: NSRange; var hyphenBefore: Bool }

    static func tokens(_ s: String) -> [Token] {
        let ns = s as NSString
        var out: [Token] = []
        var i = 0, start = -1
        var pendingHyphen = false
        func flush(_ end: Int) {
            guard start >= 0 else { return }
            let r = NSRange(location: start, length: end - start)
            out.append(Token(word: ns.substring(with: r).lowercased(), range: r, hyphenBefore: pendingHyphen))
            pendingHyphen = false
            start = -1
        }
        while i < ns.length {
            let r = ns.rangeOfComposedCharacterSequence(at: i)
            let ch = ns.substring(with: r)
            let isWord = ch.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) } || ch == "'"
            if isWord { if start < 0 { start = r.location } }
            else {
                let afterWord = start >= 0
                flush(r.location)
                // Bindestrich verbindet nur direkt zwischen zwei Wörtern („Kalender-Link“), nicht „Hallo - mein“
                pendingHyphen = (ch == "-" || ch == "‐") && afterWord
            }
            i = r.location + r.length
        }
        flush(ns.length)
        return out
    }

    /// Alle Schreibweisen eines Auslösers als Wortfolgen: Bindestrich-Gruppen getrennt oder zusammengeschrieben.
    static func variants(_ trigger: String) -> [[String]] {
        let t = tokens(trigger)
        guard !t.isEmpty else { return [] }
        // Gruppen: zusammenhängende Wörter mit Bindestrich
        var groups: [[String]] = []
        for tok in t {
            if tok.hyphenBefore, !groups.isEmpty { groups[groups.count - 1].append(tok.word) } else { groups.append([tok.word]) }
        }
        var out: [[String]] = [[]]
        for g in groups {
            if g.count == 1 { out = out.map { $0 + g }; continue }
            out = out.flatMap { [$0 + g, $0 + [g.joined()]] }
        }
        return out
    }

    /// Ersetzt jeden Auslöser (längste zuerst, nie überlappend). `fill` setzt Platzhalter wie `{datum}` ein.
    static func expand(_ text: String, snippets: [Snippet], fill: (String) -> String = { $0 }) -> Expansion {
        let live = snippets.filter { !$0.deleted }
        guard !live.isEmpty, !text.isEmpty else { return Expansion(text: text, hits: []) }
        let words = tokens(text)
        guard !words.isEmpty else { return Expansion(text: text, hits: []) }
        // (Snippet, Variante) nach Wortzahl absteigend: „mein Kalender-Link privat“ schlägt „mein Kalender-Link“
        let patterns = live.flatMap { s in variants(s.trigger).map { (s, $0) } }.sorted { $0.1.count > $1.1.count }
        var matches: [(range: NSRange, snippet: Snippet)] = []
        var used = IndexSet()
        var i = 0
        while i < words.count {
            var matched = false
            for (s, p) in patterns where i + p.count <= words.count && !used.contains(integersIn: i..<(i + p.count)) {
                // ganze Wörter: kein Treffer in „Signatur-Datei“ oder „Neu-Signatur“ (Bindestrich verbindet mit einem Wort außerhalb)
                let end = i + p.count
                let joinedOutside = (i > 0 && words[i].hyphenBefore) || (end < words.count && words[end].hyphenBefore)
                if !joinedOutside, zip(words[i..<end], p).allSatisfy({ $0.word == $1 }) {
                    let first = words[i].range, last = words[i + p.count - 1].range
                    matches.append((NSRange(location: first.location, length: last.location + last.length - first.location), s))
                    used.insert(integersIn: i..<(i + p.count))
                    i += p.count
                    matched = true
                    break
                }
            }
            if !matched { i += 1 }
        }
        guard !matches.isEmpty else { return Expansion(text: text, hits: []) }
        let ns = text as NSString
        // Allein = außer dem Auslöser nur Satzzeichen/Leerraum
        if matches.count == 1, ns.replacingCharacters(in: matches[0].range, with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty {
            let m = matches[0]
            return Expansion(text: fill(m.snippet.text),
                             hits: [Hit(trigger: m.snippet.trigger, spoken: ns.substring(with: m.range), alone: true)])
        }
        var out = text
        var hits: [Hit] = []
        for m in matches.reversed() {
            let spoken = ns.substring(with: m.range)
            out = (out as NSString).replacingCharacters(in: m.range, with: fill(m.snippet.text))
            hits.insert(Hit(trigger: m.snippet.trigger, spoken: spoken, alone: false), at: 0)
        }
        return Expansion(text: out, hits: hits)
    }

    // MARK: Platzhalter

    /// `{datum}`, `{uhrzeit}`, `{wochentag}`, `{zwischenablage}`, `{auswahl}`; Unbekanntes bleibt stehen.
    static func fillPlaceholders(_ text: String, now: Date = Date(), clipboard: () -> String? = { nil }, selection: String? = nil) -> String {
        guard text.contains("{") else { return text }
        let de = Locale(identifier: "de_DE")
        func fmt(_ f: String) -> String {
            let d = DateFormatter(); d.locale = de; d.dateFormat = f
            return d.string(from: now)
        }
        var out = text
        for key in ["{datum}", "{uhrzeit}", "{wochentag}", "{zwischenablage}", "{auswahl}"] where out.localizedCaseInsensitiveContains(key) {
            let value: String?
            switch key {
            case "{datum}": value = fmt("dd.MM.yyyy")
            case "{uhrzeit}": value = fmt("HH:mm")
            case "{wochentag}": value = fmt("EEEE")
            case "{zwischenablage}": value = clipboard()
            default: value = selection
            }
            out = out.replacingOccurrences(of: key, with: value ?? "", options: .caseInsensitive)
        }
        return out
    }

    // MARK: Anlegen per Stimme

    /// Einmal kompiliert, nicht bei jedem Diktat neu (Regex-Aufbau kostet sonst mehrere hundert µs).
    private static let saveCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:bitte\s+)?(?:speicher(?:e|n)?|sicher(?:e|n)?|merk(?:e)?\s+dir|leg(?:e)?)\s+(?:das|dies(?:es)?|den\s+text|die\s+auswahl)?\s*(?:als|unter)\s+(?:ein(?:en)?\s+)?(?:snippet|schnipsel|textbaustein|kürzel)\s*[:,]?\s+(.+?)(?:\s+an)?[.!?]*$"#,
        options: [.caseInsensitive])

    /// „Speicher das als Snippet Kalender-Link“ (bei markiertem Text) → Auslöser „Kalender-Link“. nil = kein Befehl.
    static func saveCommand(_ spoken: String) -> String? {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let re = saveCommandRegex
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
              m.numberOfRanges > 1 else { return nil }
        let name = cleanTrigger((s as NSString).substring(with: m.range(at: 1)))
        return name.isEmpty ? nil : name
    }
}
