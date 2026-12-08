import AppKit
import SwiftUI
import TellCore
import TellMeetings
import Vision

/// Tell 5.0 (T6, T9, T10, T11): Sidebar mit genau 3 Einträgen, Einstellungen als 4 Reiter im ⌘,-Fenster,
/// ⌘K als reine Trefferliste (< 150 ms auf 1.000 Diktaten), dichter Verlauf ohne Punktketten und Latenz,
/// Wörter ohne Technikwörter und ohne doppelte Begriffe.
/// Headless: Ansichten werden offscreen gezeichnet (nie gezeigt) und über den Bedienungshilfen-Baum gelesen,
/// also das, was VoiceOver und Nutzer sehen, nicht der Quelltext.
@MainActor
enum Tell50SelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        let surfaces = await SurfaceProbe.capture()
        if surfaces.isEmpty {
            report("Tell 5 Oberfläche: Offscreen-Abzug (--render-settings <datei>.json) liefert Bedienungshilfen-Bäume", false, "leer")
        }
        sidebar(report, surfaces)
        settingsWindow(report, surfaces)
        commandSearch(report, surfaces)
        history(report, surfaces)
        words(report, surfaces)
        routes(report)
    }

    // MARK: Oberfläche offscreen lesen

    struct Node: Codable {
        var role: String
        var text: String
    }

    /// Ansicht offscreen zeichnen und alle Bedienungshilfen-Knoten (Rolle, Titel/Label/Wert) einsammeln
    static func surface<V: View>(_ view: V, size: CGSize = SettingsRenderer.windowSize, dark: Bool = false) -> [Node] {
        // wie `SettingsRenderer.snapshot`: Layout auf 2× (Retina), sonst rundet ein 1×-Monitor am Render-Mac Zeilen anders
        // und die Texterkennung liest einzelne Zeilen nur halb („enden & Tastenkürz“)
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.displayScale, 2))
        let win = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                                 styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = host
        defer { win.close() }
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }
        // SwiftUI legt die Knoten erst auf Anfrage an: einmal fragen, Lauf drehen lassen, dann lesen
        _ = host.accessibilityChildren()
        for _ in 0..<2 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)); _ = host.accessibilityChildren() }
        var out: [Node] = []
        var seen = Set<ObjectIdentifier>()
        /// Getter der Bedienungshilfen (NSView, NSAccessibilityElement und SwiftUIs eigene Knoten) per Selektor
        func get(_ o: NSObject, _ key: String) -> Any? {
            o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil
        }
        func walk(_ any: Any, depth: Int) {
            guard depth < 40, let o = any as? NSObject, seen.insert(ObjectIdentifier(o)).inserted else { return }
            let role = (get(o, "accessibilityRole") as? String) ?? ""
            var parts = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"]
                .compactMap { get(o, $0) as? String }.filter { !$0.isEmpty }
            // ältere Attribut-API (so liest VoiceOver Symbol-Knöpfe und Menüs)
            if parts.isEmpty, o.responds(to: NSSelectorFromString("accessibilityAttributeValue:")) {
                parts = [NSAccessibility.Attribute.description, .title].compactMap {
                    o.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: $0.rawValue)?.takeUnretainedValue() as? String
                }.filter { !$0.isEmpty }
            }
            out.append(Node(role: role, text: parts.joined(separator: " | ")))
            var kids = (get(o, "accessibilityChildren") as? [Any]) ?? []
            if kids.isEmpty, o.responds(to: NSSelectorFromString("accessibilityAttributeValue:")) {
                kids = (o.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: NSAccessibility.Attribute.children.rawValue)?
                    .takeUnretainedValue() as? [Any]) ?? []
            }
            for c in kids { walk(c, depth: depth + 1) }
        }
        walk(host, depth: 0)
        // sichtbarer Text: Bild in 2× wie auf Retina, lokal erkannt (Vision, ohne Netz)
        if let png = SettingsRenderer.png(of: win.contentView?.superview ?? host) {
            out += ocr(png).map { Node(role: "OCR", text: $0) }
        }
        return out
    }

    /// Zeilen, die im Bild stehen (Vision, genau, ohne Sprachkorrektur)
    static func ocr(_ png: Data) -> [String] {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["de-DE", "en-US"]
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: img).perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    /// nur der sichtbare Text (Texterkennung)
    static func seen(_ nodes: [Node]) -> [String] { nodes.filter { $0.role == "OCR" }.map(\.text) }

    static func texts(_ nodes: [Node]) -> [String] { nodes.map(\.text).filter { !$0.isEmpty } }

    /// Texterkennung liest das SF-Symbol vor einem Sidebar-Label mit (je nach Mac/GPU „Q Suchen“, „• Verlauf“,
    /// „{ Einstellungen“). Genau ein Vorsatz aus höchstens 2 Zeichen wird abgelöst, wenn danach das Label steht; ein
    /// alleinstehendes Symbol („28“, „88“) ist kein Eintrag. Alles andere bleibt unverändert.
    static func label(_ line: String, among titles: [String]) -> String? {
        if titles.contains(line) { return line }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].count <= 2, !titles.contains(parts[0]), titles.contains(parts[1]) else { return nil }
        return parts[1]
    }

    /// OCR-tolerantes Enthalten: Kleinschreibung und typische Verwechslungen (q/g, l/I/1/|, o/0) gleichgezogen
    static func ocrContains(_ line: String, _ needle: String) -> Bool {
        func fold(_ s: String) -> String {
            String(s.lowercased().map { c -> Character in
                switch c {
                case "q": return "g"
                case "i", "1", "|", "!": return "l"
                case "0": return "o"
                default: return c
                }
            })
        }
        return fold(line).contains(fold(needle))
    }

    // MARK: T6 Sidebar

    private static func sidebar(_ report: (String, Bool, String) -> Void, _ surfaces: [String: [Node]]) {
        let lines = seen(surfaces["sidebar"] ?? [])
        let titles = MainSection.allCases.map(\.title)
        let entries = lines.compactMap { label($0, among: titles) }
        let old = ["Allgemein", "App-Shots", "Aufnahme & Pille", "Sprache & KI", "Datenschutz", "Wörterbuch"].filter { o in lines.contains { $0.contains(o) } }
        report("Tell 5 Sidebar: genau 3 Einträge (Verlauf, Meetings, Wörter), Suchen und Einstellungen, keine Einstellungs-Gruppe",
               MainSection.allCases.count == 3 && entries == ["Verlauf", "Meetings", "Wörter"]
               && lines.contains { $0.contains("Suchen") } && lines.contains { $0.contains("Einstellungen") } && old.isEmpty,
               "sichtbar \(lines) · alt \(old)")
        // echte Texterkennung von mamac (M1 Pro): Symbol-Vorsätze ändern nichts an genau 3 Einträgen; doppelte oder
        // fremde Zeilen fallen weiter auf
        let mamac = ["Tell", "Q Suchen", "• Verlauf", "28", "Meetings", "Wörter", "{ Einstellungen"]
        let strict = [["• Verlauf", "Meetings", "Wörter", "• Wörter"], ["Verlauf", "Meetings"], ["Allgemein Verlauf", "Meetings", "Wörter"]]
            .map { $0.compactMap { label($0, among: titles) } }
        report("Tell 5 Sidebar: Symbol-Vorsatz der Texterkennung („• Verlauf“, „Q Suchen“, „28“) robust, Struktur weiter streng",
               mamac.compactMap { label($0, among: titles) } == ["Verlauf", "Meetings", "Wörter"]
               && strict[0].count == 4 && strict[1].count == 2 && strict[2] == ["Meetings", "Wörter"]
               && ocrContains("gehört als: graph gl", "gehört als: graph ql") && !ocrContains("gehört als: graph", "gehört als: graph ql"),
               "\(strict)")
    }

    // MARK: T6 Einstellungsfenster

    private static func settingsWindow(_ report: (String, Bool, String) -> Void, _ surfaces: [String: [Node]]) {
        let toolbar = texts(surfaces["settings-toolbar"] ?? [])
        // jeder Reiter zeigt seine Einstellungen direkt (1 Klick auf den Reiter = höchstens 2 Schritte ab ⌘,)
        var reach: [String: [String]] = [:]
        for tab in SettingsTab.allCases { reach[tab.title] = texts(surfaces["settings-\(tab.rawValue)"] ?? []) }
        let expect: [String: [String]] = [
            "Allgemein": ["Diktieren", "Senden & Tastenkürzel", "Eingang", "Beim Anmelden starten", "In Menüleiste zeigen",
                          "Bestätigungstöne", "Problem oder Idee melden"],
            "Aufnahme & Pille": ["Position", "Clips & Meetings"],
            "Sprache": ["Politur", "Seitenkontext nutzen", "Still aus Korrekturen lernen"],
            "Datenschutz & Geräte": ["Diktat-Schutz", "Direkt einfügen", "Zwischenablage wiederherstellen", "Geräte-Sync", "Agent & API", "Berechtigungen",
                                     "Problem oder Idee melden"],
        ]
        let missing = expect.flatMap { tab, labels in
            // Texterkennung verliert mitunter Umlaute („Gerate-Sync“): Vergleich ohne Akzente, Wortlaut sonst streng
            labels.filter { l in !(reach[tab] ?? []).contains { $0.range(of: l, options: .diacriticInsensitive) != nil } }
                .map { l in "\(tab): \(l)" }
        }
        let speech = reach["Sprache"] ?? []
        let jargon = speech.filter { $0.localizedCaseInsensitiveContains("Parakeet") }
        // öffentliche Oberfläche ohne internen Werkzeugnamen und ohne Zustands-Vorsatz „Aus:“
        let branding = reach.values.flatMap { $0 }.filter { $0.contains("T3 Code") || $0.hasPrefix("Aus:") || $0.contains("0 MB extra") }
        report("Tell 5 Einstellungsfenster: 4 Toolbar-Reiter mit Symbol (Allgemein, Aufnahme & Pille, Sprache, Datenschutz & Geräte) + Melden-Knopf, 0 Parakeet-Jargon, 0 T3-Code-Branding",
               toolbar == SettingsTab.allCases.map { "\($0.title) | Symbol" } + ["\(SettingsToolbar.feedbackLabel) | Symbol"]
               && missing.isEmpty && jargon.isEmpty && branding.isEmpty,
               "Reiter \(toolbar) · fehlt \(missing) · Jargon \(jargon) · Branding \(branding)")

        // Agent & API: genau eine Zeile, Menü mit den Agents, Hook kommt an, 0 Token, Ports, Pfade, 0 iCloud-Pflicht
        let state = SettingsRenderer.sampleState()
        var connected: [String] = []
        state.onConnectAgent = { connected.append($0) }
        for a in AgentAPIRow.agents { state.onConnectAgent(a) }
        let privacy = reach["Datenschutz & Geräte"] ?? []
        let agentRows = seen(surfaces["settings-privacy"] ?? []).filter { $0.contains("Agent & API") }.count
        let leaks = privacy.filter { t in ["Token", "Port", "localhost", "127.0.0.1", "/Users/", "~/", "http", "iCloud"].contains { t.contains($0) } }
        report("Tell 5 Agent & API: eine Zeile im Datenschutz-&-Geräte-Reiter, Unterzeile als Text, Verbinden-Menü mit 5 Agents, Hook ruft an, keine Token, Ports, Pfade oder iCloud-Wording",
               AgentAPIRow.agents == ["Claude Code", "Codex", "Hermes", "Cursor", "Antigravity"] && connected == AgentAPIRow.agents
               && agentRows == 1 && privacy.contains { $0.contains("Nicht verbunden") } && privacy.contains { $0.contains("Agent verbinden") || $0.contains("Verbinden") }
               && leaks.isEmpty,
               "Zeilen \(agentRows) · Hook \(connected.count) · Lecks \(leaks)")

        // D-017 (U4 + U5): 1-Schloss-Datenschutz-Sprache, kein Generation AI in Public-Pickern, Vermilion-Disziplin, xmark statt trash, kein 2. Meetings-Suchfeld
        let publicTitles = MeetingPrivacyProfile.publicCases.map(\.unifiedTitle)
        let u5OK = MeetingPrivacyProfile.publicCases == [.privat, .kunde]
            && publicTitles == ["Standard", "Lokal (Kunde)"]
            && MeetingPrivacyProfile.point.unifiedTitle == "Lokal" && MeetingPrivacyProfile.point.compactBadgeTitle == "Lokal"
            && MeetingPrivacyProfile.publicCases(including: .point) == [.privat, .kunde, .point]
            && MeetingPrivacyProfile.publicCases(including: .genai) == [.privat, .kunde]
            && MeetingPrivacyProfile.genai.unifiedTitle == "Standard"
            && !MeetingPrivacyProfile.allCases.map(\.unifiedTitle).contains { $0.localizedCaseInsensitiveContains("Generation AI") }
            && MeetingPrivacyProfile.point.isLocalOnly && MeetingPrivacyProfile.kunde.isLocalOnly
            && !MeetingPrivacyProfile.privat.isLocalOnly && !MeetingPrivacyProfile.genai.isLocalOnly
            && HistoryFilter.allCases.map(\.title) == ["Alle", "Diktate", "Clips"]
        var sourceOK = true
        if let dir = Tell40SelfTest.sourceDirectory {
            let clipViews = (try? String(contentsOf: dir.appendingPathComponent("ClipViews.swift"), encoding: .utf8)) ?? ""
            let meetingsViews = (try? String(contentsOf: dir.appendingPathComponent("MeetingsViews.swift"), encoding: .utf8)) ?? ""
            sourceOK = !clipViews.contains("DS.vermilion") && !clipViews.contains("\"trash\"") && !meetingsViews.contains("TellSearchField")
        }
        report("D-017 (U4 + U5): 1-Schloss-Sprache (Standard vs. Lokal, 0 Generation AI), Verlauf-Filter, 0 Vermilion/trash in ClipViews, kein zweites Suchfeld in Meetings",
               u5OK && sourceOK,
               "Profile \(publicTitles) · sourceOK=\(sourceOK)")
    }

    // MARK: T9 ⌘K

    /// 1.000 synthetische Diktate über 50 Tage, 20 Meetings, 60 Wörter, 12 Snippets
    static func syntheticCorpus(count: Int = 1_000) -> (history: [HistoryItem], meetings: [Meeting], words: [WordEntry], snippets: [Snippet]) {
        let apps = ["com.apple.mail", "net.whatsapp.WhatsApp", "com.apple.Notes", "com.t3tools.t3code", "com.apple.Safari"]
        let phrases = ["Bitte schick mir die Zahlen bis Freitag", "Wir treffen uns morgen um neun im Studio",
                       "Bau die Funktion so um, dass sie den Webhook prüft", "Das Angebot für Kunde Nord steht",
                       "Kannst du das Budget für die Fotos freigeben", "Notiz für den Newsletter mit drei Tipps",
                       "Ruf mich an, wenn du wieder im Büro bist", "Die Rechnung ist raus, danke für die Geduld"]
        let now = Date().timeIntervalSince1970
        let history = (0..<count).map { i in
            HistoryItem(id: count - i, ts: now - Double(i) * 4_200, app: apps[i % apps.count], mode: "default", raw: nil,
                        text: "\(phrases[i % phrases.count]) (\(i)). Danach geht es mit Punkt \(i % 17) weiter, ganz normal diktiert.")
        }
        let owner = SyntheticMeeting.owner
        let meetings = (0..<20).map { i -> Meeting in
            var m = Meeting(id: "syn\(i)", title: i % 4 == 0 ? "Budget Runde \(i)" : "Jour fixe \(i)",
                            startedAt: Date().addingTimeInterval(Double(-i) * 86_400), endedAt: Date().addingTimeInterval(Double(-i) * 86_400 + 1_800),
                            profile: i % 3 == 0 ? .point : .privat, consent: .memoryOnly, owner: owner, attendees: [owner])
            m.notes = [MeetingNote(id: "n\(i)", text: "Offene Punkte zum Budget \(i)", typedAtOffset: 30)]
            return m
        }
        let glossary = LocalGlossaryData(terms: (0..<60).map { "Begriff\($0)" } + ["Budgetrahmen"], aliases: ["budget rahmen": "Budgetrahmen"])
        let snippets = (0..<12).map { i in
            Snippet(id: "s\(i)", trigger: i == 3 ? "Budget-Freigabe" : "Auslöser \(i)", text: "Text \(i) mit Budget", rev: 1, device: "test", updated: now)
        }
        return (history, meetings, WordList.entries(glossary), snippets)
    }

    private static func commandSearch(_ report: (String, Bool, String) -> Void, _ surfaces: [String: [Node]]) {
        let c = syntheticCorpus()
        // erste Treffer: Index bauen (beim Öffnen) + erste Suche, beides zusammen gemessen
        let t0 = CFAbsoluteTimeGetCurrent()
        let index = CommandSearchIndex(history: c.history, meetings: c.meetings, words: c.words, snippets: c.snippets,
                                       appName: { $0?.split(separator: ".").last.map(String.init) })
        let hits = index.search("budget")
        let firstMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        // jeder weitere Tastendruck
        let t1 = CFAbsoluteTimeGetCurrent()
        for q in ["b", "bu", "bud", "budg", "budge", "budget", "budget fotos"] { _ = index.search(q) }
        let keyMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000 / 7
        let groups = Set(hits.map(\.group))
        report("Tell 5 ⌘K: erste Treffer für 1.000 Diktate unter 150 ms (Index + Suche), jeder Tastendruck schneller, Treffer aus Verlauf, Meetings und Wörtern",
               firstMs < 150 && keyMs < 50 && groups == Set(CommandHit.Group.allCases) && hits.count <= 15,
               String(format: "erste %.1f ms · je Taste %.2f ms · %d Treffer in %d Gruppen", firstMs, keyMs, hits.count, groups.count))

        // nur wörtliche Ausschnitte: jeder Treffer steht so in seiner Quelle (keine generierten Antworten)
        let sources = c.history.compactMap(\.text) + c.words.map(\.term) + c.snippets.flatMap { [$0.trigger, $0.text] }
            + c.meetings.flatMap { [$0.title] + $0.notes.map(\.text) }
        let invented = hits.filter { h in
            let core = h.text.replacingOccurrences(of: "… ", with: "").replacingOccurrences(of: " …", with: "")
            return !sources.contains { $0.contains(core) }
        }
        let bold = hits.allSatisfy { h in
            guard let m = h.match else { return false }
            let a = Array(h.text)
            return m.upperBound <= a.count && MeetingSearch.fold(String(a[m])) == "budget"
        }
        let multi = index.search("budget fotos").allSatisfy { MeetingSearch.fold($0.text).contains("fotos") || $0.group != .history }
        report("Tell 5 ⌘K: jeder Treffer ist ein wörtlicher Ausschnitt mit fettem Suchwort, mehrere Wörter müssen alle passen, leere Suche zeigt nichts",
               invented.isEmpty && bold && multi && index.search("").isEmpty && index.search("   ").isEmpty
               && index.search("xyzunbekannt").isEmpty,
               invented.isEmpty ? "\(hits.count) Treffer wörtlich" : invented.prefix(3).map(\.text).joined(separator: " | "))

        // Oberfläche: genau ein Eingabefeld (das Suchfeld), Platzhalter stimmt, keine Chat- oder Antwort-Texte
        let state = SettingsRenderer.sampleState()
        let nodes = surfaces["cmdk"] ?? []
        let fields = nodes.filter { [NSAccessibility.Role.textField.rawValue, NSAccessibility.Role.textArea.rawValue, "AXSearchField", "AXComboBox"].contains($0.role) }
        let all = texts(nodes)
        let banned = ["Frag Tell", "Frage", "Antwort", "Chat", "Senden", "Generier", "Zusammenfassung", "KI sagt", "Assistent"]
        let chatty = all.filter { t in banned.contains { t.localizedCaseInsensitiveContains($0) } }
        let source = (try? String(contentsOf: (Tell40SelfTest.sourceDirectory ?? URL(fileURLWithPath: "/")).appendingPathComponent("CommandSearch.swift"), encoding: .utf8)) ?? ""
        let sourceFields = source.isEmpty ? 1 : source.components(separatedBy: "TextField(").count - 1 + source.components(separatedBy: "TextEditor").count - 1
        state.search.dismiss()
        report("Tell 5 ⌘K: genau ein Texteingabefeld (Suche), Platzhalter „\(CommandSearchModel.placeholder)“, 0 Chat-Felder, 0 Antwort-Texte, 560 pt breit",
               fields.count == 1 && sourceFields == 1 && chatty.isEmpty && CommandSearchPanel.width == 560
               && CommandSearchModel.placeholder == "Verlauf, Meetings und Wörter durchsuchen"
               && all.contains { $0.contains("Verlauf") } && all.contains { $0.contains("Meetings") } && all.contains { $0.contains("Wörter") }
               && !state.search.isPresented && !nodes.isEmpty,
               "Felder \(fields.count) (Quelltext \(sourceFields)) · verboten \(chatty) · \(all.count) Texte")

        // Sprung: Verlauf hebt hervor, Wort öffnet Wörter mit Eintrag, Snippet das Snippet-Segment
        let jump = SettingsRenderer.sampleState()
        jump.search.present()
        jump.search.query = "budget"
        let toHistory = jump.search.hits.first { if case .dictation = $0.target { return true }; return false }
        let toWord = jump.search.hits.first { if case .word = $0.target { return true }; return false }
        let toSnippet = jump.search.hits.first { if case .snippet = $0.target { return true }; return false }
        var ok = toHistory != nil && toWord != nil && toSnippet != nil
        if let h = toHistory, case .dictation(let id) = h.target {
            jump.section = .words
            jump.search.activate(h)
            ok = ok && jump.section == .history && jump.historyHighlight == id && !jump.search.isPresented
        }
        if let w = toWord, case .word(let key) = w.target {
            jump.search.present(); jump.search.activate(w)
            ok = ok && jump.section == .words && jump.wordsSegment == .dictionary && jump.wordsHighlight == key
        }
        if let s = toSnippet, case .snippet(let id) = s.target {
            jump.search.present(); jump.search.activate(s)
            ok = ok && jump.wordsSegment == .snippets && jump.wordsHighlight == id
        }
        jump.search.present(); jump.search.query = "budget"
        let first = jump.search.selection
        jump.search.move(1); let second = jump.search.selection
        jump.search.move(-5); let back = jump.search.selection
        jump.search.dismiss()
        report("Tell 5 ⌘K: Return springt zur Stelle (Verlauf hervorgehoben, Wort und Snippet im richtigen Segment), ↑↓ bewegt die Auswahl, Esc schließt",
               ok && first != nil && second != first && back == first && !jump.search.isPresented && jump.search.query.isEmpty,
               "Verlauf \(toHistory?.id ?? "-") · Wort \(toWord?.id ?? "-") · Snippet \(toSnippet?.id ?? "-")")
    }

    // MARK: T10 Verlauf

    private static func history(_ report: (String, Bool, String) -> Void, _ surfaces: [String: [Node]]) {
        let state = SettingsRenderer.sampleState()
        let items = state.previewHistory ?? []
        let nodes = surfaces["history"] ?? []
        let all = texts(nodes)
        let dotChains = all.filter { $0.contains("·") }
        let latency = all.filter { $0.range(of: #"\d+\s?ms\b"#, options: .regularExpression) != nil }
        // sichtbare Zeilen = sichtbare Uhrzeiten rechts (eine je Diktat)
        let visibleRows = seen(nodes).filter { $0.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil }.count
        let now = Date()
        let cal = Calendar.current
        let days = HistoryDay.group(items, now: now, calendar: cal)
        let titles = days.map(\.title)
        let older = HistoryDay.title(for: now.addingTimeInterval(-3 * 86_400), now: now, calendar: cal)
        report("Tell 5 Verlauf: Zeilen ohne „·“ und ohne ms, nach Tagen (Heute, Gestern, Datum), mindestens 10 Einträge im 600-pt-Fenster, ohne Karten",
               dotChains.isEmpty && latency.isEmpty && visibleRows >= 10 && titles.first == "Heute" && titles.dropFirst().first == "Gestern"
               && titles.count == 3 && older != "Heute" && older != "Gestern" && !older.isEmpty
               && HistoryRow.time(items[0]).range(of: #"^\d{1,2}:\d{2}"#, options: .regularExpression) != nil
               && all.contains("Weitere Aktionen"),
               "\(visibleRows) Zeilen sichtbar · Tage \(titles) · Punkte \(dotChains.prefix(2)) · ms \(latency.prefix(2))")

        // App-Icon: echtes Icon über die Bundle-ID (gecacht), unbekannte App ohne Icon (ruhiges Symbol)
        let mail = AppIcons.icon(for: "com.apple.mail")
        let again = AppIcons.icon(for: "com.apple.mail")
        report("Tell 5 Verlauf: echtes App-Icon je Ziel-App (zwischengespeichert), unbekannte App fällt auf ein ruhiges Symbol zurück",
               mail != nil && mail === again && AppIcons.icon(for: "de.example.gibtsnicht") == nil && AppIcons.icon(for: nil) == nil
               && !RecordingsMenu.title(.init(url: URL(fileURLWithPath: "/tmp/x.wav"), date: Date(), seconds: 12, done: true)).contains("·"),
               mail == nil ? "Mail-Icon fehlt" : "ok")
    }

    // MARK: T11 Wörter

    static let cutWords = ["Vokabel-Boosting", "Boosting", "Neural Engine", "Vokabel-Modell", "glossary.json", ".json"]

    private static func words(_ report: (String, Bool, String) -> Void, _ surfaces: [String: [Node]]) {
        // eine Liste: Begriff + „gehört als“, Korrektur-Ziele nicht doppelt (auch bei anderer Schreibweise)
        let g = LocalGlossaryData(terms: ["GraphQL", "Supabase", "PostgreSQL", "Linear"],
                                  aliases: ["graph ql": "GraphQL", "graphkuel": "Graphql", "super base": "Supabase", "versel": "Vercel"])
        let e = WordList.entries(g)
        let keys = e.map(\.id)
        let graph = e.first { $0.term == "GraphQL" }
        report("Tell 5 Wörter: eine Liste ohne doppelte Begriffe, Korrekturen als „gehört als“, Ziel ohne Begriff erscheint einmal",
               Set(keys).count == keys.count && e.map(\.term) == ["GraphQL", "Linear", "PostgreSQL", "Supabase", "Vercel"]
               && graph?.heardLine == "gehört als: graph ql, graphkuel" && graph?.isTerm == true
               && e.first { $0.term == "Vercel" }?.isTerm == false && e.first { $0.term == "Linear" }?.heardLine == nil,
               e.map { "\($0.term)[\($0.heard.count)]" }.joined(separator: " "))

        // Oberfläche: Wörterbuch und Snippets, hell und dunkel, ohne Cut-Wörter, ohne Chips, jeder Begriff einmal
        var problems: [String] = []
        for segment in WordsSegment.allCases {
            for dark in [false, true] {
                let state = SettingsRenderer.sampleState()
                let name = "words-\(segment.rawValue)-\(dark ? "dark" : "light")"
                let all = texts(surfaces[name] ?? [])
                if all.isEmpty { problems.append("\(name) leer") }
                let cut = all.filter { t in cutWords.contains { t.localizedCaseInsensitiveContains($0) } }
                if !cut.isEmpty { problems.append("\(segment.rawValue): \(cut.prefix(2))") }
                if segment == .dictionary {
                    let terms = WordList.entries(state.localGlossary).map(\.term)
                    let lines = seen(surfaces[name] ?? [])
                    let counts = terms.map { t in lines.filter { $0 == t }.count }
                    let doubled = zip(terms, counts).filter { $0.1 > 1 }.map(\.0)
                    let missing = zip(terms, counts).filter { $0.1 == 0 }.map(\.0)
                    if !doubled.isEmpty { problems.append("doppelt \(doubled)") }
                    if !missing.isEmpty { problems.append("fehlt \(missing)") }
                    // „graph ql“ liest die Texterkennung je nach Mac auch als „graph gl“: Verwechslungen gleichziehen
                    let heard = WordList.entries(state.localGlossary).compactMap(\.heardLine)
                    let missingHeard = heard.filter { h in !all.contains { Self.ocrContains($0, h) } }
                    if heard.isEmpty || !missingHeard.isEmpty { problems.append("gehört als fehlt \(missingHeard)") }
                } else if !all.contains(where: { $0.contains("Kalender-Link") }) {
                    problems.append("Snippet fehlt")
                }
            }
        }
        let source = (try? String(contentsOf: (Tell40SelfTest.sourceDirectory ?? URL(fileURLWithPath: "/")).appendingPathComponent("WordsPane.swift"), encoding: .utf8)) ?? ""
        let chips = source.contains("RemovableChip") || source.contains("FlowLayout")
        report("Tell 5 Wörter: Seite ohne „Vokabel-Boosting“, „Neural Engine“, „Vokabel-Modell“ und „.json“, 0 Chips, Segment Wörterbuch | Snippets",
               problems.isEmpty && !chips && WordsSegment.allCases.map(\.title) == ["Wörterbuch", "Snippets"],
               problems.isEmpty ? "sauber" : problems.joined(separator: " | "))
    }

    // MARK: Alte Ziele und Deep-Links

    private static func routes(_ report: (String, Bool, String) -> Void) {
        let state = SettingsRenderer.sampleState()
        var opened = 0
        state.onOpenSettings = { opened += 1 }
        state.section = .history
        state.mainSection = .general          // alter Aufrufer (Meetings: Mikrofon wählen)
        let general = opened == 1 && state.settingsTab == .general && state.section == .history
        state.mainSection = .dictionary
        let dict = state.section == .words
        state.mainSection = .meetings
        let meetings = state.section == .meetings
        state.settingsTab = .speech
        state.open(.settings)                 // ⌘,: letzter Reiter bleibt
        let last = opened == 2 && state.settingsTab == .speech
        let paths = ["verlauf": MainRoute.history, "meetings": .meetings, "woerter": .words, "einstellungen": .settings,
                     "einstellungen/datenschutz": .privacy, "settings/general": .general, "wörterbuch": .words]
        let parsed = paths.allSatisfy { MainRoute(path: $0.key) == $0.value } && MainRoute(path: "quatsch") == nil
        report("Tell 5 Ziele: alte Namen leiten um (.general öffnet das Einstellungsfenster, .dictionary die Wörter), ⌘, merkt den Reiter, tell://-Pfade",
               general && dict && meetings && last && parsed,
               "general=\(general) dict=\(dict) meetings=\(meetings) last=\(last) paths=\(parsed)")
    }
}

/// Offscreen-Abzug der Tell-5-Oberflächen als Bedienungshilfen-Bäume. Läuft im eigenen Prozess auf dem echten
/// Main-Thread (`--render-settings <datei>.json`), weil der Selftest über `dispatchMain()` keine Fenster bauen darf.
/// Fenster werden nie gezeigt (weit außerhalb jedes Bildschirms, `.prohibited`).
@MainActor
enum SurfaceProbe {
    /// Im Render-Prozess: alle Oberflächen einsammeln und als JSON schreiben
    static func dump(to url: URL) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        typealias S = Tell50SelfTest
        var out: [String: [S.Node]] = [:]
        out["sidebar"] = S.surface(MainSidebar(state: SettingsRenderer.sampleState()), size: CGSize(width: DS.sidebarWidth, height: 600))
        let tabsState = SettingsRenderer.sampleState()
        let toolbar = SettingsToolbar(state: tabsState)
        out["settings-toolbar"] = toolbar.toolbarDefaultItemIdentifiers(toolbar.toolbar).compactMap { id in
            toolbar.toolbar(toolbar.toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: false)
        }.map { S.Node(role: "AXToolbarItem", text: "\($0.label) | \($0.image == nil ? "ohne Symbol" : "Symbol")") }
            + [toolbar.feedbackButton].map { S.Node(role: "AXButton", text: "\($0.toolTip ?? "") | \($0.image == nil ? "ohne Symbol" : "Symbol")") }
        for tab in SettingsTab.allCases {
            let st = SettingsRenderer.sampleState()
            st.settingsTab = tab
            // ganzer Reiter samt Scrollbereich (SwiftUI meldet nur gezeichnete Zeilen), Breite wie das echte Fenster
            out["settings-\(tab.rawValue)"] = S.surface(SettingsRootView(state: st, settings: st.settings),
                                                       size: CGSize(width: SettingsWindowController.size.width, height: 1_600))
        }
        let search = SettingsRenderer.sampleState()
        SettingsRenderer.searchSetup(query: "budget")(search)
        out["cmdk"] = S.surface(CommandSearchPanel(model: search.search), size: CGSize(width: 600, height: 520), dark: true)
        let history = SettingsRenderer.sampleState()
        out["history"] = S.surface(HistoryPane(state: history, settings: history.settings), size: CGSize(width: 620, height: 600))
        for segment in WordsSegment.allCases {
            for dark in [false, true] {
                let st = SettingsRenderer.sampleState()
                st.wordsSegment = segment
                st.ctcModelAvailable = false
                st.ctcDownloadProgress = 0.4
                out["words-\(segment.rawValue)-\(dark ? "dark" : "light")"] =
                    S.surface(WordsPane(state: st, settings: st.settings), size: CGSize(width: 620, height: 900), dark: dark)
            }
        }
        guard let data = try? JSONEncoder().encode(out), (try? data.write(to: url)) != nil else { return 1 }
        print("OK \(url.path) (\(out.count) Oberflächen)")
        return 0
    }

    /// Im Selftest: eigenes Binary als Unterprozess starten und den Abzug lesen (leer = ging nicht)
    static func capture(timeout: TimeInterval = 90) async -> [String: [Tell50SelfTest.Node]] {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell5-surface-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--render-settings", out.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done: Bool = await withCheckedContinuation { cont in
            let once = OnceFlag()
            p.terminationHandler = { _ in if once.take() { cont.resume(returning: true) } }
            do { try p.run() } catch { if once.take() { cont.resume(returning: false) }; return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { p.terminate() }
                if once.take() { cont.resume(returning: false) }
            }
        }
        guard done, p.terminationStatus == 0, let data = try? Data(contentsOf: out) else { return [:] }
        return (try? JSONDecoder().decode([String: [Tell50SelfTest.Node]].self, from: data)) ?? [:]
    }

    /// Fortsetzung genau einmal fortsetzen (Ende oder Frist, was zuerst kommt)
    final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
    }
}
