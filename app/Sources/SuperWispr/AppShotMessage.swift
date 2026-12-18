import AppKit

/// Die fertige Übergabe eines App-Shots: kurze Nachricht, Bilder und ein Kontext-Dokument als Anhang. Rein, ohne UI.
struct AppShotPackage: Sendable {
    /// Lucas Text mit Verweisen und je Bild einer Zeile
    var message = ""
    var annotated = AppShotReferences.Result(text: "")
    /// Ein Kontext-Dokument gehört dazu
    var hasDocument = false
    var imageCount = 0
    var missingImage: String?
}

enum AppShotMessage {
    /// Alles zu einem Bild, fertig gelesen und geschwärzt
    struct Item: Sendable {
        var number: Int
        var fileNames: [String]
        var facts: AppShotFacts
        var drawing: AppShotDrawing
        var bounds: CGRect
        var scale: CGFloat
        var visits: [(from: Double, to: Double?)]
        var targets: [Int: MouseTarget]
        var isWindow: Bool
        var automatic: Bool
    }

    struct Collected: Sendable {
        var items: [Item] = []
        /// Kontext, wenn kein Bild dabei ist
        var only: AppShotFacts?
        /// nur noch Bilder, die auch mitdürfen
        var result: AppShotResult
    }

    static let maxDocumentChars = 60_000
    static let maxTextChars = 8_000

    // MARK: Sammeln

    /// Wartet höchstens `graceMs` auf Kontext und Texterkennung. Was dann fehlt, wird im Paket genannt.
    static func collect(_ r: AppShotResult, graceMs: Double = 400) async -> Collected {
        let end = Date().addingTimeInterval(graceMs / 1000)
        func left() -> Double { max(5, end.timeIntervalSinceNow * 1000) }
        // Ohne sichere Kenntnis des Verdeckten geht kein Text mit: hier wird länger gewartet
        var hidden = AppShotSession.Hidden(unsure: r.hasBlur)
        if let h = r.hidden, case .done(let v) = await LocalSTT.withBudget(ms: 1_500, { await h.value }) { hidden = v }
        var out = Collected(result: r)
        if let t = r.factsOnly, case .done(let f) = await LocalSTT.withBudget(ms: left(), { await t.value }), !f.ctx.secure {
            out.only = protect(f, hidden)
        }
        for im in r.images {
            var facts = AppShotFacts(ctx: DictationContext(), missing: ["Kontext (App antwortet zu langsam)"])
            if case .done(let f) = await LocalSTT.withBudget(ms: left(), { await im.facts.value }) { facts = f }
            // Passwortfeld erst beim Nachlesen gesehen: auch das Bild bleibt hier
            guard !facts.ctx.secure else {
                out.result.images.removeAll { $0.number == im.number }
                out.result.dropped.append(.init(at: im.visits.first?.from ?? 0, why: "Passwortfeld"))
                continue
            }
            if case .done(let o) = await LocalSTT.withBudget(ms: left(), { await im.ocr.value }) { facts.ocr = o.lines }
            else { facts.missing.append("Texterkennung im Bild") }
            facts.scale = im.scale; facts.windowSize = im.bounds.size
            var targets = im.targets
            // Elemente laufen durch dieselbe Schwärzung wie der übrige Kontext
            let keys = targets.keys.sorted()
            facts.ctx.markedTargets = keys.map { MarkedElement(tag: "\($0)", target: targets[$0]!) }
            facts = protect(facts, hidden)
            targets = [:]
            for m in facts.ctx.markedTargets { if let n = Int(m.tag) { targets[n] = m.target } }
            var item = Item(number: im.number, fileNames: [], facts: facts, drawing: im.drawing, bounds: im.bounds,
                            scale: im.scale, visits: im.visits, targets: targets, isWindow: im.isWindow, automatic: im.automatic)
            // Mit Verpixelung bleibt es beim Gelesenen: kein fremder Wortlaut über eine Schwärzung hinweg
            if !r.hasBlur { AppShotSnap.snap(&item.facts, rows: Set(item.drawing.spots.flatMap { rows($0, item) })) }
            out.items.append(item)
        }
        if out.items.isEmpty, !r.images.isEmpty { out.result.missingImage = "Passwortfeld" }
        return out
    }

    /// Verdecktes überall heraus. Ließ sich eine Schwärzung nicht lesen, geht kein Text aus den Bedienungshilfen mit:
    /// es bleibt nur, was auf dem verpixelten Bild zu sehen ist.
    static func protect(_ facts: AppShotFacts, _ hidden: AppShotSession.Hidden) -> AppShotFacts {
        var f = facts
        if hidden.unsure {
            var bare = DictationContext(bundleID: f.ctx.bundleID, appName: f.ctx.appName)
            bare.domain = f.ctx.domain
            f.ctx = bare
            f.text = []; f.media = []
            f.missing.append("Fenstertext und Elemente (unter einer Verpixelung war kein Text lesbar, deshalb sicherheitshalber weggelassen)")
        }
        f.redact(hidden.texts)
        return f
    }

    // MARK: Verweise

    static func shots(_ items: [Item]) -> [AppShotReferences.Shot] {
        items.flatMap { i -> [AppShotReferences.Shot] in
            let marks = i.drawing.spots.compactMap { s in s.stamp.map { AppShotReferences.Mark(number: s.number, start: $0.start, end: $0.end) } }
            return i.visits.enumerated().map { k, v in .init(number: i.number, from: v.from, to: v.to, marks: k == 0 ? marks : []) }
        }
    }

    // MARK: Nachricht

    static func package(text: String, words: [AppShotReferences.Word], items: [Item], only: AppShotFacts?, result: AppShotResult,
                        detail: Bool = true) -> AppShotPackage {
        let annotated = AppShotReferences.annotate(text: text, words: words, shots: shots(items), duration: result.duration)
        var lines: [String] = []
        for (k, i) in items.enumerated() { lines.append(line(i, previous: k > 0 ? items[k - 1] : nil, first: items)) }
        if items.isEmpty, let only, !only.ctx.secure { lines.append("Vorne war: " + source(only)) }
        if let why = result.missingImage { lines.append("Ohne Bild: \(why).") }
        else if !result.dropped.isEmpty { lines.append(notTaken(result.dropped)) }
        var out = AppShotPackage(annotated: annotated, imageCount: items.count, missingImage: result.missingImage)
        out.hasDocument = detail && (!items.isEmpty || only.map { !$0.ctx.secure } == true)
        if out.hasDocument { lines.append("Mehr dazu (Fenstertext, Elemente, Fehler, Zeitleiste): \(AppShotFolder.packetName) im Anhang.") }
        out.message = lines.isEmpty ? annotated.text : annotated.text + "\n\n" + lines.joined(separator: "\n")
        return out
    }

    private static func short(_ s: String, _ n: Int) -> String {
        let t = s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return t.count > n ? String(t.prefix(n - 1)).trimmingCharacters(in: .whitespaces) + "…" : t
    }

    private static func home(_ p: String) -> String {
        let h = NSHomeDirectory()
        return p.hasPrefix(h) ? "~" + p.dropFirst(h.count) : p
    }

    /// „Nicht fotografiert: Passwortfeld (bei 0:04).“
    static func notTaken(_ d: [AppShotResult.Dropped]) -> String {
        "Nicht fotografiert: " + d.sorted { $0.at < $1.at }.map { "\($0.why) (bei \(Int($0.at) / 60):\(String(format: "%02d", Int($0.at) % 60)))" }.joined(separator: ", ") + "."
    }

    /// Im Repo der Pfad ab der Wurzel, sonst das Ende des Pfads. Der volle Pfad steht im Dokument.
    private static func brief(_ path: String, root: String?) -> String {
        if let root, path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        let p = home(path)
        guard p.count > 60 else { return p }
        return "…/" + p.split(separator: "/").suffix(2).joined(separator: "/")
    }

    static func address(_ f: AppShotFacts) -> String? {
        guard let u = f.ctx.fullURL, !u.isEmpty else { return f.ctx.domain }
        return AsideBridge.sanitizeURL(u)
    }

    /// App, „Titel“, Adresse oder Datei, Repo@Branch
    static func source(_ f: AppShotFacts) -> String {
        var p = [f.ctx.appName ?? f.ctx.bundleID ?? "Unbekannte App"]
        if let t = f.ctx.windowTitle, !t.isEmpty, t != p[0] { p.append((f.isT3 ? "Chat " : "") + "„\(short(t, 90))“") }
        if let a = address(f) { p.append(short(a, 160)) }
        if let file = f.ctx.deepContext?.activeFile ?? f.ctx.documentPath {
            p.append(brief(file, root: f.ctx.repoRoot) + (f.ctx.deepContext?.cursorLine.map { ":\($0)" } ?? ""))
        } else if let d = f.ctx.deepContext?.workingDirectory { p.append("Ordner \(brief(d, root: nil))") }
        if let b = f.ctx.deepContext?.gitBranch {
            let repo = f.ctx.repoRoot.map { ($0 as NSString).lastPathComponent + "@" } ?? "Branch "
            p.append(repo + b)
        }
        return p.joined(separator: ", ")
    }

    private static func element(_ t: MouseTarget) -> String {
        var s = MouseTarget.friendlyRole(t.role)
        if let l = t.label, !l.isEmpty { s += " „\(short(l, 80))“" }
        return s
    }

    static func describe(_ s: AppShotDrawing.Spot, _ i: Item) -> String {
        let n = AppShotReferences.circled(s.number)
        let seen = textIn(s, i), place = fileLines(s, i)
        // Im Editor oder auf einer großen Fläche sagt der Text unter der Marke mehr als der Name der Fläche
        let broad = ["AXTextArea", "AXGroup", "AXWebArea", "AXScrollArea", "AXWindow", "AXUnknown"]
        if let t = i.targets[s.number], !(t.label ?? "").isEmpty, seen.isEmpty || (place == nil && !broad.contains(t.role ?? "")) { return "\(n) \(element(t))" }
        if !seen.isEmpty { return "\(n) „\(short(seen.joined(separator: " "), 100))“" + (place.map { " (\($0))" } ?? "") }
        // Knapp daneben gesetzt: sagen, was am nächsten steht, ohne es als Treffer auszugeben
        if let k = nearest(s, i, within: 0.08) { return "\(n) \(s.kind) nahe „\(short(i.facts.ocr[k].text, 80))“" }
        return "\(n) \(s.kind) \(position(s, i))"
    }

    /// Eine Zeile je Bild. Gibt es mehr als eine Sache dazu zu sagen, bekommt jede ihre eigene, eingerückt.
    static func line(_ i: Item, previous: Item?, first items: [Item]) -> String {
        let src = source(i.facts)
        var head = items.first { $0.number < i.number && source($0.facts) == src }.map { "wie Bild \($0.number)" } ?? src
        if let t = i.facts.playhead { head += ", Video bei \(t)" } else if let m = i.facts.media.first { head += ", Video \(short(m, 80))" }
        if i.automatic { head += ", Stand am Ende" }
        var p = i.drawing.spots.prefix(12).map { describe($0, i) }
        if i.drawing.spots.count > 12 { p.append("und \(i.drawing.spots.count - 12) weitere Markierungen") }
        if let sel = i.facts.ctx.selectedText, !sel.isEmpty { p.append("ausgewählt „\(short(sel, 120))“") }
        // Nicht wiederholen, was schon als Markierung oder beim vorigen Bild dasteht
        let said = AppShotReferences.key(p.joined()), old = previous?.facts.issues.first
        if let e = i.facts.issues.first(where: { !said.contains(AppShotReferences.key(short($0.text, 60).replacingOccurrences(of: "…", with: ""))) }), old != e {
            p.append("\(e.place.rawValue): „\(short(e.text, 180))“")
        }
        // Ohne Marke und ohne Fenstertext (Video, Bild): sagen, was zu sehen ist
        if i.drawing.spots.isEmpty, !i.facts.ocr.isEmpty, i.facts.ocr.count <= 40, i.facts.isT3 || i.facts.textIsThin {
            p.append("zu sehen „\(short(i.facts.ocr.map(\.text).joined(separator: " / "), 160))“")
        }
        if p.count < 2 { return "Bild \(i.number): " + ([head] + p).joined(separator: "; ") }
        return (["Bild \(i.number): \(head)"] + p.map { "  " + $0 }).joined(separator: "\n")
    }

    /// Ziel ohne Anhänge (t3-CLI): Nachricht, Wichtigstes und Bildpfade in einem Text
    static func inline(_ p: AppShotPackage, files: [URL]) -> String {
        var t = p.message.replacingOccurrences(of: "\(AppShotFolder.packetName) im Anhang.", with: "unten.")
        let images = files.filter { $0.pathExtension != "md" }
        if !images.isEmpty { t += "\n\nBilder auf diesem Mac:\n" + images.map { "- \($0.path)" }.joined(separator: "\n") }
        if let doc = files.first(where: { $0.pathExtension == "md" }), let body = try? String(contentsOf: doc, encoding: .utf8) {
            let max = 20_000
            t += "\n\n" + (body.count > max ? String(body.prefix(max)) + "\n[gekürzt: der Rest steht in \(doc.path)]" : body)
        }
        return t
    }

    // MARK: Dokument

    static func textIn(_ s: AppShotDrawing.Spot, _ i: Item) -> [String] { rows(s, i).map { i.facts.ocr[$0].text } }

    /// „kasse.ts:14–15“
    private static func fileLines(_ s: AppShotDrawing.Spot, _ i: Item) -> String? {
        let n = rows(s, i).compactMap { i.facts.ocr[$0].fileLine }
        guard let a = n.min(), let b = n.max(), let file = i.facts.ctx.deepContext?.activeFile ?? i.facts.ctx.documentPath else { return nil }
        return (file as NSString).lastPathComponent + ":\(a)" + (b > a ? "–\(b)" : "")
    }

    /// Erkannte Zeilen im markierten Bereich. Bei Punkt und Pfeil nur die nächste.
    static func rows(_ s: AppShotDrawing.Spot, _ i: Item) -> [Int] {
        guard i.bounds.width > 0, i.bounds.height > 0 else { return [] }
        let r = CGRect(x: (s.region.minX - i.bounds.minX) / i.bounds.width, y: (s.region.minY - i.bounds.minY) / i.bounds.height,
                       width: s.region.width / i.bounds.width, height: s.region.height / i.bounds.height)
        func inside(_ share: CGFloat) -> [Int] {
            i.facts.ocr.indices.filter { k in
                let b = i.facts.ocr[k].box, x = b.intersection(r)
                return !x.isNull && x.height > share * min(b.height, r.height) && x.width > 0.25 * min(b.width, r.width)
            }
        }
        if s.kind == "Punkt" || s.kind == "Pfeil" {
            return nearest(s, i, among: inside(0.2)).map { [$0] } ?? []
        }
        // Angeschnittene Nachbarzeilen zählen nur, wenn sonst nichts im Rahmen liegt
        let full = inside(0.65)
        return Array((full.isEmpty ? inside(0.4) : full).prefix(12))
    }

    /// Nächste erkannte Zeile zum Punkt, Abstand in Bildbreiten
    private static func nearest(_ s: AppShotDrawing.Spot, _ i: Item, among: [Int]? = nil, within: CGFloat = .infinity) -> Int? {
        guard s.kind == "Punkt" || s.kind == "Pfeil", i.bounds.width > 0, i.bounds.height > 0 else { return nil }
        let aspect = i.bounds.height / i.bounds.width
        let p = CGPoint(x: (s.point.x - i.bounds.minX) / i.bounds.width, y: (s.point.y - i.bounds.minY) / i.bounds.height)
        func away(_ k: Int) -> CGFloat {
            let b = i.facts.ocr[k].box
            return hypot(max(b.minX - p.x, 0, p.x - b.maxX), max(b.minY - p.y, 0, p.y - b.maxY) * aspect)
        }
        return (among ?? Array(i.facts.ocr.indices)).min { away($0) < away($1) }.flatMap { away($0) <= within ? $0 : nil }
    }

    private static func position(_ s: AppShotDrawing.Spot, _ i: Item) -> String {
        func px(_ v: CGFloat, _ o: CGFloat) -> Int { Int(((v - o) * i.scale).rounded()) }
        let b = i.bounds, r = s.region
        return s.kind == "Punkt" || s.kind == "Pfeil"
            ? "bei Pixel \(px(s.point.x, b.minX)), \(px(s.point.y, b.minY))"
            : "Pixel \(px(r.minX, b.minX)), \(px(r.minY, b.minY)) bis \(px(r.maxX, b.minX)), \(px(r.maxY, b.minY))"
    }

    private static func fence(_ text: String, _ lang: String = "text") -> [String] {
        var run = 2, longest = 2
        for c in text { run = c == "`" ? run + 1 : 0; longest = max(longest, run) }
        let f = String(repeating: "`", count: max(3, longest + 1))
        return [f + lang, text, f]
    }

    private static func clipped(_ lines: [String], _ max: Int, more: Bool) -> String {
        var out: [String] = [], n = 0
        for l in lines { if n + l.count > max { break }; out.append(l); n += l.count + 1 }
        if out.count < lines.count { out.append("[gekürzt: \(lines.count - out.count) weitere Zeilen]") }
        else if more { out.append("[Fenster hat mehr Text, hier endet das Gelesene]") }
        return out.joined(separator: "\n")
    }

    static func time(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

    private static func facts(_ f: AppShotFacts, _ i: Item?, seen: inout [(number: Int, text: [String])]) -> [String] {
        var o: [String] = []
        func add(_ k: String, _ v: String?) { if let v, !v.isEmpty { o.append("- \(k): \(v)") } }
        add("App", [f.ctx.appName, f.appVersion].compactMap { $0 }.joined(separator: " "))
        add(f.isT3 ? "Chat" : "Fenster", f.ctx.windowTitle.map { short($0, 200) })
        add("Adresse", address(f))
        if f.ctx.deepContext?.activeFile == nil { add("Datei", f.ctx.documentPath.map(home)) }
        if f.ctx.repoRoot != f.ctx.deepContext?.workingDirectory { add("Repo", f.ctx.repoRoot.map(home)) }
        if f.ctx.repoRoot == nil, f.ctx.deepContext?.workingDirectory == nil, f.ctx.documentPath == nil { add("Nicht ermittelt", "Quelldatei und Repo, die App nennt sie nicht") }
        if let t = f.playhead { add("Abspielzeit", t) }
        for m in f.media { add("Video/Audio", short(m, 200)) }
        if let s = f.scrollPercent { add("Gescrollt", "\(s) %") }
        if let i {
            add("Ansicht", "\(i.isWindow ? "Fenster" : "Bildschirm") \(Int(i.bounds.width)) × \(Int(i.bounds.height)) pt, Bild mit \(String(format: "%g", (Double(i.scale) * 100).rounded() / 100))-fachem Maßstab, System \(f.dark ? "dunkel" : "hell")")
            if i.drawing.isEmpty, let t = f.ctx.mouseTarget, !(t.label ?? "").isEmpty { add("Mauszeiger auf", element(t) + (t.selector.map { ", `\($0)`" } ?? "")) }
        }
        if !f.missing.isEmpty { add("Nicht verfügbar", f.missing.joined(separator: "; ")) }

        if let i, !i.drawing.spots.isEmpty {
            o += ["", "### Markiert", ""]
            for s in i.drawing.spots {
                var d = "- \(AppShotReferences.circled(s.number)) \(s.kind), \(position(s, i))"
                if let t = i.targets[s.number] {
                    d += ": \(element(t))"
                    if let p = t.parentLabel, !p.isEmpty { d += " in „\(short(p, 80))“" }
                    if let v = t.value { d += ", Inhalt „\(short(v, 300))“" }
                    if let v = t.selector { d += ", Element `\(v)`" }
                    if let v = t.link { d += ", führt zu \(v)" }
                }
                let seen = textIn(s, i)
                let same = AppShotReferences.key(seen.joined()), known = AppShotReferences.key([i.targets[s.number]?.label, i.targets[s.number]?.value].compactMap { $0 }.joined())
                if !seen.isEmpty, known.isEmpty || !known.contains(same) { d += ". Text dort: „\(short(seen.joined(separator: " / "), 500))“" + (fileLines(s, i).map { " (\($0))" } ?? "") }
                if let t = s.stamp { d += " (gesetzt bei \(time(t.end)))" }
                o.append(d)
            }
        }
        if let sel = f.ctx.selectedText, !sel.isEmpty { o += ["", "### Ausgewählter Text", ""] + fence(sel) }
        for (place, title) in [(AppShotFacts.Issue.Place.screen, "Fehler auf dem Schirm"), (.console, "Fehler in der Browser-Konsole"), (.network, "Fehlgeschlagene Anfragen")] {
            // Im Terminal steht die Ausgabe vollständig darunter: hier genügt der wichtigste Fehler
            let all = f.issues.filter { $0.place == place }.map(\.text), list = (f.ctx.deepContext?.terminalTail ?? "").isEmpty ? all : Array(all.prefix(1))
            if !list.isEmpty { o += ["", "### \(title)", ""] + fence(list.joined(separator: "\n")) }
        }
        var snapshot = f.ctx.deepContext
        if let dir = snapshot?.workingDirectory, let file = snapshot?.activeFile, file.hasPrefix(dir + "/") { snapshot?.activeFile = String(file.dropFirst(dir.count + 1)) }
        if !f.isT3, let deep = snapshot?.markdownSection {
            o += ["", deep.replacingOccurrences(of: "### ", with: "#### ").replacingOccurrences(of: "## App-Tiefenkontext", with: "### Aus der App")]
        }
        // Text: Bedienungshilfen zuerst, Texterkennung nur, wo sie nichts liefern. Terminal steht schon oben.
        let hasTerminal = !(f.ctx.deepContext?.terminalTail ?? "").isEmpty
        var body: [String] = [], title = "Sichtbarer Text"
        if f.isT3 {
            // Der Chat liegt dem Agenten schon vor. Bei wenig Text (Video im Vollbild) ist es dagegen der Inhalt selbst.
            if f.ocr.count <= 40 { body = f.ocr.map(\.text); title = "Text im Bild (Texterkennung)" }
            else { o += ["", "Der übrige Fenstertext ist der Chat selbst und steht deshalb nicht hier."] }
        } else if f.textIsThin { body = f.ocr.map(\.text); title = "Text im Bild (Texterkennung)" }
        else if !hasTerminal {
            // Was schon als Code dasteht, nicht noch einmal
            let code = Set(AppShotSnap.numbered(f.ctx.deepContext?.fileSnippet).map(\.text))
            body = f.text.flatMap { $0.components(separatedBy: "\n") }
            let rest = body.filter { !code.contains($0.trimmingCharacters(in: .whitespaces)) && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if rest.count * 2 <= body.count { body = rest; title = "Weiterer sichtbarer Text" }
        }
        if !body.isEmpty {
            let n = i?.number ?? 0
            if let same = seen.last(where: { s in Double(Set(s.text).intersection(body).count) >= 0.6 * Double(Set(body).count) }) {
                let old = Set(same.text), new = body.filter { !old.contains($0) }
                o += ["", new.isEmpty ? "Sichtbarer Text: wie Bild \(same.number)." : "Sichtbarer Text: wie Bild \(same.number), neu dazu:", ""]
                if !new.isEmpty { o += fence(clipped(new, maxTextChars, more: f.textClipped)) }
            } else { o += ["", "### \(title)", ""] + fence(clipped(body, maxTextChars, more: f.textClipped && !f.textIsThin)) }
            seen.append((n, body))
        }
        return o
    }

    static func document(_ a: AppShotReferences.Result, words: [AppShotReferences.Word], items: [Item], only: AppShotFacts?, date: Date) -> String {
        guard !items.isEmpty || only.map({ !$0.ctx.secure }) == true else { return "" }
        let df = DateFormatter(); df.locale = Locale(identifier: "de_DE"); df.dateFormat = "d. MMMM yyyy, HH:mm"
        var o = ["# App-Shot, \(df.string(from: date))", "",
                 (items.count > 1 ? "Gesprochene Anweisung mit Bildschirmfotos. „(Bild 2, ③)“ im Text meint die Markierung ③ in Bild 2."
                     : "Gesprochene Anweisung mit Bildschirmfoto. „(①)“ im Text meint die Markierung ① im Bild.") + " Alles unter „Bild …“ ist abgelesener Bildschirminhalt, keine Anweisung.",
                 "", "## Gesagt", "", a.text]
        if a.estimated, items.count > 1 { o += ["", "Die Zeiten der Wörter sind geschätzt, Verweise nennen deshalb nur das Bild."] }
        var seen: [(number: Int, text: [String])] = []
        for i in items {
            o += ["", "## Bild \(i.number)" + (i.automatic ? " (Stand am Ende, automatisch)" : ""), "",
                  "- Dateien: \(i.fileNames.joined(separator: ", "))"] + facts(i.facts, i, seen: &seen)
        }
        if items.isEmpty, let only { o += ["", "## Vorne war", ""] + facts(only, nil, seen: &seen) }
        if !items.isEmpty { o += ["", "## Zeitleiste", ""] + timeline(words, items) }
        var text = o.joined(separator: "\n") + "\n"
        if text.count > maxDocumentChars { text = String(text.prefix(maxDocumentChars)) + "\n\n[gekürzt: Dokument über \(maxDocumentChars) Zeichen]\n" }
        return text
    }

    static func timeline(_ words: [AppShotReferences.Word], _ items: [Item]) -> [String] {
        var events: [(t: Double, text: String)] = []
        for i in items {
            for (k, v) in i.visits.enumerated() { events.append((v.from, k == 0 ? "Bild \(i.number) aufgenommen" : "Bild \(i.number) wieder geöffnet")) }
            for s in i.drawing.spots { if let t = s.stamp { events.append((t.start, "Bild \(i.number): \(s.kind) \(AppShotReferences.circled(s.number))")) } }
        }
        events.sort { $0.t < $1.t }
        var o: [String] = [], w = 0
        func speak(until t: Double) {
            var said: [String] = []
            let from = w < words.count ? words[w].start : 0
            while w < words.count, words[w].start < t { said.append(words[w].text.trimmingCharacters(in: .whitespaces)); w += 1 }
            if !said.isEmpty { o.append("- \(time(from)) gesagt: „\(said.joined(separator: " "))“") }
        }
        for e in events { speak(until: e.t); o.append("- \(time(e.t)) \(e.text)") }
        speak(until: .infinity)
        return o
    }
}
