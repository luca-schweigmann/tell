import AppKit
import Foundation
import TellCore

/// Attrappe für Stufe 1 des `LocalPolisher`: feste Antwort, Fehler oder Verzögerung; zählt Aufrufe.
final class FakePolishModel: PolishLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(task: PolishTask, prompt: String)] = []
    var calls: Int { lock.withLock { _calls.count } }
    var lastPrompt: String? { lock.withLock { _calls.last?.prompt } }
    var available = true
    var answer: (String) -> String = { $0 }
    var error: Error?
    var delayMs = 0

    var name: String { "Attrappe" }
    var isAvailable: Bool { available }

    func respond(task: PolishTask, instructions: String, prompt: String) async throws -> String {
        lock.withLock { _calls.append((task, prompt)) }
        if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
        if let error { throw error }
        let input = prompt.components(separatedBy: "\n").dropFirst().dropLast().joined(separator: "\n")
        return answer(input)
    }
}

/// Tell 4.0: lokales Glossar, Inhalts-Schutz, LocalPolisher (Stufe 0/1), Privatsphäre in der Pipeline, Einstellungen.
/// Headless: kein Fenster, kein Einfügen in echte Apps (Direct AX wird nur auf Regeln geprüft, nie ausgeführt).
@MainActor
enum Tell40SelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        glossary(report)
        contentGuard(report)
        await polisher(report)
        await privacy(report)
        await routing(report)
        settings(report)
        clipboard(report)
        ctc(report)
        interface(report)
        runDesignSystemLint(report)
        await Tell50SelfTest.run(report: report)
    }

    // MARK: Design-System-Lint (Gate C, DESIGN.md › Anti-Slop-Gesetz)

    /// UI-Dateien, die der Lint im Quelltext prüft
    static let lintedFiles = ["Permissions.swift", "MainViews.swift", "MainWindow.swift", "TriggerSettingsView.swift",
                              "MeetingsViews.swift", "MeetingNotesEditor.swift", "MeetingHintPanel.swift",
                              "HistoryList.swift", "WordsPane.swift", "CommandSearch.swift", "SettingsWindow.swift", "AgentAPIRow.swift",
                              "MeetingDocument.swift", "MeetingEvidence.swift", "MeetingDrawer.swift", "MeetingLevels.swift",
                              "EarnedInvitation.swift", "OnboardingView.swift", "DeviceSyncViews.swift"]
    static let dotMessage = "Keine dekorativen Status-Punkte (`●` / `Circle().fill`) – Zustand ist Text oder Position. (DESIGN.md › Anti-Slop-Gesetz)"
    static let sparkleMessage = "Keine generischen AI-Sparkle-Kacheln – nutze TellMark oder sachliche SF Symbols. (DESIGN.md › Anti-Slop-Gesetz)"
    /// Verbotene Muster (Regex über die ganze Datei, auch über Zeilenumbrüche hinweg)
    static var lintRules: [(pattern: String, message: String)] {
        [("●", dotMessage), (#"Circle\(\)\s*\.fill\("#, dotMessage), (#""circle\.fill""#, dotMessage),
         (#""sparkles""#, sparkleMessage)]
    }

    /// Pille und Signet (D-008): Aufnahme zeigt das Tell-Signet, nie einen roten Punkt
    static let hudFiles = ["HUD.swift", "TellMark.swift", "RenderHUD.swift", "RenderVariants.swift"]
    static let redDotMessage = "Kein roter Aufnahme-Punkt – das Tell-Signet zeigt die Aufnahme, erst ab echtem Audio. (D-008)"
    static var redDotRules: [(pattern: String, message: String)] {
        [(#"PulsingDot"#, redDotMessage), (#"Circle\(\)\s*\.fill\(\s*DS\.vermilion"#, redDotMessage)]
    }

    /// Verstöße in einem Quelltext als `datei:zeile: meldung` (rein, auch für die Negativprobe)
    static func lint(source: String, file: String, rules: [(pattern: String, message: String)]? = nil) -> [String] {
        var hits: [String] = []
        let ns = source as NSString
        for rule in rules ?? lintRules {
            guard let re = try? NSRegularExpression(pattern: rule.pattern) else { hits.append("\(file): Regel kaputt \(rule.pattern)"); continue }
            for m in re.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                let line = ns.substring(to: m.range.location).components(separatedBy: "\n").count
                hits.append("\(file):\(line): \(rule.message)")
            }
        }
        return hits
    }

    /// Ordner mit den Quellen dieses Builds (nur auf dem Entwicklungs-Mac vorhanden)
    static var sourceDirectory: URL? {
        guard let dir = SelfTestRepoRoot.sources else { return nil }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("MainViews.swift").path) ? dir : nil
    }

    static func runDesignSystemLint(_ report: (String, Bool, String) -> Void) {
        // 1) Quelltext: keine Status-Punkte, keine Sparkle-Kacheln. Die Negativprobe beweist, dass der Lint greift.
        let probe = lint(source: "HStack {\n  Circle()\n    .fill(DS.success)\n  Text(\"● Bereit\")\n  Image(systemName: \"sparkles\")\n}", file: "probe")
        let probeOK = probe.count == 3 && probe.contains { $0.hasPrefix("probe:2:") } && probe.contains { $0.hasPrefix("probe:5:") }
        if let dir = sourceDirectory {
            var hits: [String] = [], read = 0
            for name in lintedFiles {
                guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { hits.append("\(name): nicht lesbar"); continue }
                read += 1
                hits += lint(source: text, file: name)
            }
            report("Design-Lint: keine Status-Punkte (●/Circle().fill) und keine Sparkle-Kacheln in \(lintedFiles.joined(separator: ", ")) · Negativprobe greift",
                   hits.isEmpty && read == lintedFiles.count && probeOK,
                   hits.isEmpty ? "\(read) Dateien sauber, Probe \(probe.count)/3" : hits.prefix(6).joined(separator: " | "))
            // Onboarding fragt Bildschirmaufnahme nie: kein Systemdialog, keine Zeile, kein Pflicht-Recht (kommt erst beim
            // ersten App-Shot über die Pille oder in Einstellungen › App-Shots)
            let onboardingSource = ["Permissions.swift", "OnboardingView.swift"]
                .map { (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) ?? "" }.joined(separator: "\n")
            let calls = onboardingSource.components(separatedBy: "CGRequestScreenCaptureAccess(").count - 1
                + onboardingSource.components(separatedBy: "ScreenCaptureAccess.requestAndOpenSettings(").count - 1
                + onboardingSource.components(separatedBy: "CGPreflightScreenCaptureAccess(").count - 1
            let silent = calls == 0 && !onboardingSource.contains("requestScreen") && !onboardingSource.contains("OnboardingCopy.screen")
                && !onboardingSource.contains("allGranted(mic: Bool, accessibility: Bool, screen")
            report("Design-Lint: Onboarding fragt Bildschirmaufnahme nie (eine Freigabe: Bedienungshilfen; Bildschirm erst beim ersten App-Shot)",
                   !onboardingSource.isEmpty && silent, "Bildschirm-Aufrufe im Onboarding \(calls)×")
        } else {
            report("Design-Lint: Quelltext-Prüfung übersprungen (keine Quellen neben dem Build) · Negativprobe greift", probeOK, "Probe \(probe.count)/3")
        }

        // 1b) D-008: kein roter Aufnahme-Punkt in Pille und Signet (das Tell-Signet ist der einzige Aufnahme-Indikator)
        let dotProbe = lint(source: "PulsingDot()\nCircle()\n  .fill(DS.vermilion)", file: "probe", rules: redDotRules)
        if let dir = sourceDirectory {
            var hits: [String] = [], read = 0
            for name in hudFiles {
                guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { hits.append("\(name): nicht lesbar"); continue }
                read += 1
                hits += lint(source: text, file: name, rules: redDotRules)
            }
            report("Design-Lint D-008: kein roter Aufnahme-Punkt in \(hudFiles.joined(separator: ", ")) · Negativprobe greift",
                   hits.isEmpty && read == hudFiles.count && dotProbe.count == 2,
                   hits.isEmpty ? "\(read) Dateien sauber, Probe \(dotProbe.count)/2" : hits.prefix(4).joined(separator: " | "))
        } else {
            report("Design-Lint D-008: Quelltext übersprungen · Negativprobe greift", dotProbe.count == 2, "Probe \(dotProbe.count)/2")
        }

        // 2) Laufzeit: Sidebar genau 3 Bereiche (Tell 5.0, D-009), Einstellungen als 4 Reiter im ⌘,-Fenster,
        //    alte Aliase leiten um, kein Sparkle, Fenstergrößen
        let tabs = SettingsTab.allCases
        let symbols = MainSection.allCases.map(\.symbol) + tabs.map(\.symbol)
        report("Design-System: Sidebar Verlauf, Meetings, Wörter (⌘1 bis ⌘3), Einstellungen als 4 Reiter im ⌘,-Fenster, alte Aliase leiten um, kein Sparkle, Fenster 820×600 (min 720×520)",
               MainSection.allCases == [.history, .meetings, .words] && MainSection.allCases.map(\.shortcut) == [1, 2, 3]
               && !MainSection.allCases.contains { $0.isSettings }
               && tabs.map(\.title) == ["Allgemein", "Aufnahme & Pille", "Sprache", "Datenschutz & Geräte"]
               && MainSection.dictionary == .words && MainSection.learned == .words
               && MainRoute.general == .settingsTab(.general) && MainRoute.settings == .settingsTab(nil) && MainRoute.dictionary == .section(.words)
               && !symbols.contains("sparkles")
               && MainSection.words.title == "Wörter" && MainSection.words.symbol == "character.book.closed"
               && MainWindowController.size == NSSize(width: 820, height: 600) && MainWindowController.minSize == NSSize(width: 720, height: 520),
               "\(MainSection.allCases.map(\.title)) · \(tabs.map(\.title)) · \(symbols)")

        // 3) Onboarding: Pflicht sind genau Mikrofon + Bedienungshilfen, Bildschirmaufnahme bleibt optional
        report("Design-System: Onboarding in 4 Schritten, Pflicht nur Mikrofon + Bedienungshilfen (Bildschirmaufnahme optional), 560×560",
               OnboardingStep.allCases == [.welcome, .permissions, .key, .done]
               && PermissionsModel.allGranted(mic: true, accessibility: true) && !PermissionsModel.allGranted(mic: true, accessibility: false)
               && OnboardingView.size == CGSize(width: 560, height: 560),
               "\(OnboardingStep.allCases.count) Schritte, \(Int(OnboardingView.size.width))×\(Int(OnboardingView.size.height))")
    }

    // MARK: Oberfläche 4.0 (rein, ohne Fenster)

    private static func interface(_ report: (String, Bool, String) -> Void) {
        // App-Shot-Legende: genau die ersten drei Male, Zähler bleibt gespeichert
        let suite = "tell40.selftest.ui.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else { report("App-Shot-Legende: Test-Suite", false, suite); return }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        let fresh = s.appShotHintCount
        let shown = (0..<5).map { _ in s.consumeAppShotHint() }
        let again = Settings(defaults: d)
        report("App-Shot-Legende: nur bei den ersten 3 App-Shots, Zähler bleibt gespeichert, Wortlaut stimmt",
               fresh == 0 && shown == [true, true, true, false, false] && again.appShotHintCount == 3 && !again.consumeAppShotHint()
               && AppShotLegend.text == "⌘ Foto / bedienen, ⇧ Pfeil, ⌃ Rahmen, B Blur, ⌘Z zurück",
               "\(shown) · \(again.appShotHintCount) · \(AppShotLegend.text)")

        // Glossar mitnehmen: Export → Import auf einem „zweiten Mac“ ergibt dasselbe Glossar, Dazumischen ist idempotent
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell40-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = LocalGlossaryStore(url: dir.appendingPathComponent("studio/glossary.json"))
        let book = LocalGlossaryStore(url: dir.appendingPathComponent("macbook/glossary.json"))
        _ = mac.addTerm("FastAPI"); _ = mac.addTerm("Kunde Nord")
        _ = mac.setAlias(heard: "Graph QL", fixed: "GraphQL"); _ = mac.setAlias(heard: "post gres", fixed: "PostgreSQL")
        _ = book.addTerm("Linear"); _ = book.setAlias(heard: "graph ql", fixed: "Graphql")
        let exported = LocalGlossaryStore.exportData(mac.load())
        let parsed = exported.flatMap(LocalGlossaryStore.parse)
        let first = parsed.map(book.merge) ?? .init()
        let second = parsed.map(book.merge) ?? .init()
        let merged = book.load(), source = mac.load()
        let text = exported.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        report("Glossar-Export/-Import: Roundtrip ohne Verlust, Bestehendes bleibt, zweiter Import ändert nichts, Fremddatei wird abgelehnt",
               parsed == source && Set(merged.terms).isSuperset(of: source.terms) && merged.terms.contains("Linear")
               && merged.aliases["graph ql"] == "GraphQL" && merged.aliases["post gres"] == "PostgreSQL"
               && first.terms == 4 && first.aliases == 2 && second.isEmpty && !text.contains("pending")
               && LocalGlossaryStore.parse(Data("kein json".utf8)) == nil && LocalGlossaryStore.parse(Data(#"{"foo":1}"#.utf8)) == nil
               && WordsPane.importNote(first) == "Übernommen: 4 Begriffe, 2 Korrekturen." && WordsPane.importNote(second) == "Nichts Neues in der Datei.",
               "neu \(first.terms)/\(first.aliases), danach \(second.terms)/\(second.aliases) · \(merged.terms)")

        // Onboarding und Datenschutz: nur zwei Freigaben vorab.
        let onboarding = PermissionsModel.allGranted(mic: true, accessibility: true)
            && !PermissionsModel.allGranted(mic: false, accessibility: true) && !PermissionsModel.allGranted(mic: true, accessibility: false)
        let pill = OnboardingCopy.confirmation(ms: 142) == "In 142 ms geschrieben, auf deinem Mac"
            && OnboardingCopy.confirmation(ms: nil) == "Geschrieben, auf deinem Mac"
        let apps = ExcludedApps.adding(["com.Example.Vault", " ", "COM.1PASSWORD.1password", "com.example.vault"], to: Settings.defaultExcludedApps)
        let names = Settings.defaultExcludedApps.map(ExcludedApps.name(for:))
        report("Onboarding & Datenschutz: nur Mikrofon + Bedienungshilfen vorab, Bestätigung, App-Liste ohne Dopplungen",
               onboarding && pill
               && apps == Settings.defaultExcludedApps + ["com.Example.Vault"] && names == ["1Password", "Passwörter", "Bitwarden", "KeePassXC"]
               && PrivacyPane.offlineDetail(updates: true).hasSuffix("Nur die Update-Suche geht ins Netz.")
               && !PrivacyPane.offlineDetail(updates: false).contains("Update")
               && SpeechPane.appleLine(available: true, status: "bereit") == "Verfügbar"
               && SpeechPane.appleLine(available: false, status: "braucht macOS 26") == "Braucht macOS 26"
               && SpeechPane.recognitionLine(ready: true, fallback: "x") == "Bereit"
               && SpeechPane.recognitionLine(ready: false, fallback: "lädt …") == "Lädt …"
               && GeneralPane.micSubtitle(followsSystem: false, fellBack: false, active: "RØDE") == nil
               && GeneralPane.micSubtitle(followsSystem: true, fellBack: false, active: "RØDE") == "Aktiv: RØDE"
               && GeneralPane.micSubtitle(followsSystem: false, fellBack: true, active: "RØDE (Rückfall)") == "Aktiv: RØDE (Rückfall)"
               && PolishEngine.allCases.map(\.title) == ["Automatisch", "Nur schnell", "Apple Intelligence"]
               && WordsPane.precisionTitle(downloading: nil) == "Eigene Wörter genauer erkennen"
               && WordsPane.precisionTitle(downloading: 0.42) == "Eigene Wörter genauer erkennen (lädt 42 %)",
               "onboarding=\(onboarding) pill=\(pill) apps=\(apps.count) \(names)")
    }

    // MARK: Glossar

    private static func glossary(_ report: (String, Bool, String) -> Void) {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell40-home-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        let store = LocalGlossaryStore()   // folgt SUPERWISPR_HOME zur Laufzeit
        let isolated = store.url.path.hasPrefix(home.path) && store.url.lastPathComponent == "glossary.json"
        let empty = store.load().isEmpty
        let added = store.addTerm("Supabase") && !store.addTerm("Supabase") && !store.addTerm("  ") && store.addTerm("North Star Studio")
        let alias = store.setAlias(heard: "Super  Base", fixed: "Supabase")
        let mode = (try? FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let reloaded = LocalGlossaryStore(url: store.url).load()
        report("Glossar lokal: isoliert in SUPERWISPR_HOME, Begriffe + Alias, 0600, nach Neuladen gleich",
               isolated && empty && added && alias && mode == 0o600 && reloaded.terms == ["Supabase", "North Star Studio"]
               && reloaded.aliases == ["super base": "Supabase"],
               "url=\(store.url.path.replacingOccurrences(of: home.path, with: "<home>")) mode=\(String(mode, radix: 8)) \(reloaded)")

        // Auto-Lernen: markenartig sofort Alias, klangähnliches Einzelwort erst beim zweiten Mal, Kleinwörter nie
        let n1 = store.learnPairs([(heard: "graphql", fixed: "GraphQL"), (heard: "haus", fixed: "maus")])
        let afterFirstWeak = store.learn([(heard: "Versel", fixed: "Vercel")])
        let g1 = store.load()
        let afterSecondWeak = store.learn([(heard: "Versel", fixed: "Vercel")])
        let g2 = store.load()
        report("Glossar: learnPairs – „graphql → GraphQL“ sofort, „Versel → Vercel“ beim 2. Mal, „haus → maus“ nie",
               n1 == 1 && g1.aliases["graphql"] == "GraphQL" && g1.terms.contains("GraphQL") && g1.aliases["haus"] == nil
               && afterFirstWeak.first?.aliasSet == false && g1.terms.contains("Vercel") && g1.aliases["versel"] == nil
               && afterSecondWeak.first?.aliasSet == true && g2.aliases["versel"] == "Vercel",
               "n1=\(n1) aliases=\(g2.aliases)")
        // gelernt wirkt sofort in der nativen Nachbearbeitung
        let pairs = AutoLearnWatcher.learnablePairs(pasted: "die graphql zahlen von gestern", current: "die GraphQL zahlen von gestern") ?? []
        _ = store.learnPairs(pairs)
        let snapped = LocalPostprocess.process("ähm die graphql zahlen", terms: g2.terms, aliases: g2.aliases)
        report("Glossar: Korrektur im Feld → Glossar → nächstes Diktat richtig geschrieben", snapped == "die GraphQL zahlen", snapped)

        // Format wie der Daemon: unbekannte Schlüssel + pending bleiben, LocalPostprocess liest dieselbe Datei
        let daemonStyle: [String: Any] = ["terms": ["ATLAS", "Supabase"], "aliases": ["atlas": "ATLAS"], "pending": ["x\ty": 1], "version": 3]
        try? JSONSerialization.data(withJSONObject: daemonStyle).write(to: store.url)
        let removed = store.removeTerm("ATLAS")   // nimmt Aliase auf ATLAS mit
        let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: store.url))) as? [String: Any]
        let viaPostprocess = LocalPostprocess.loadGlossary(from: store.url)
        let unlearned: Bool = {
            let l = store.learn([(heard: "gbrain", fixed: "GBrain")])
            store.unlearn(l)
            let g = store.load()
            return !l.isEmpty && g.aliases["gbrain"] == nil && !g.terms.contains("GBrain")
        }()
        report("Glossar: daemon-kompatibel (pending, fremde Schlüssel bleiben), Begriff weg samt Alias, Rückgängig",
               removed && (raw?["version"] as? Int) == 3 && (raw?["pending"] as? [String: Any])?["x\ty"] != nil
               && viaPostprocess.terms == ["Supabase"] && viaPostprocess.aliases.isEmpty && unlearned && store.removeAlias(heard: "nix") == false,
               "\(viaPostprocess)")
    }

    // MARK: ContentGuard

    private static func contentGuard(_ report: (String, Bool, String) -> Void) {
        typealias G = ContentGuard
        let neg = G.guardViolation(raw: "Ich komme heute nicht ins Büro", polished: "Ich komme heute ins Büro.")
        let num = G.guardViolation(raw: "Das kostet 1500 Euro und 20 Cent", polished: "Das kostet Euro und 20 Cent.")
        let thousands = G.guardViolation(raw: "Das kostet 1.500 Euro", polished: "Das kostet 1500 Euro.")
        let corrected = G.validatePolish(raw: "Wir treffen uns um 14 Uhr, nein warte 15 Uhr", polished: "Wir treffen uns um 15 Uhr.")
        let outside = G.guardViolation(raw: "Das geht nicht. Wir treffen uns um 14 Uhr nein warte um 15 Uhr",
                                       polished: "Wir treffen uns um 15 Uhr.")
        report("ContentGuard: Verneinung + Zahl verloren erkannt, 1.500 = 1500, Korrektur-Spanne frei, Rest geschützt",
               neg == "negation" && num == "number" && thousands == nil && corrected == nil && outside == "negation",
               "neg=\(neg ?? "-") num=\(num ?? "-") 1.500=\(thousands ?? "ok") korr=\(corrected ?? "ok") außerhalb=\(outside ?? "-")")

        let q = "Wie lege ich in Supabase eine neue Tabelle an"
        let fence = G.hallucinationViolation(raw: q, polished: "```sql\nCREATE TABLE x();\n```")
        let preamble = G.hallucinationViolation(raw: q, polished: "Hier ist dein Text: Wie lege ich in Supabase eine neue Tabelle an?")
        let spoken = G.hallucinationViolation(raw: "Hier ist die Liste für morgen", polished: "Hier ist die Liste für morgen.")
        let natural = G.hallucinationViolation(raw: "ähm natürlich können wir das machen", polished: "Natürlich können wir das machen.")
        let empty = G.validatePolish(raw: q, polished: "  ")
        report("ContentGuard: Codeblock, „Hier ist dein Text:“ und leere Antwort erkannt; gesprochene Satzanfänge erlaubt",
               fence == "codeblock" && preamble == "einleitung" && spoken == nil && natural == nil && empty == "leer",
               "fence=\(fence ?? "-") pre=\(preamble ?? "-") gesprochen=\(spoken ?? "ok") natürlich=\(natural ?? "ok") leer=\(empty ?? "-")")

        let long = "wir müssen morgen früh die neuen Zahlen aus dem Studio prüfen und danach mit dem Team den Plan für die nächste Woche festlegen"
        let collapse = G.lengthViolation(raw: long, polished: "Zahlen prüfen.")
        let bloat = G.lengthViolation(raw: "Danke dir sehr", polished: "Vielen herzlichen Dank, ich freue mich wirklich sehr über deine schnelle und hilfreiche Antwort von heute")
        let fine = G.lengthViolation(raw: "ähm also wir müssen halt morgen die Zahlen prüfen", polished: "Wir müssen morgen die Zahlen prüfen.")
        report("ContentGuard: Längen-Schutz (Kollaps, Aufblähen; Füllwörter zählen nicht)", collapse == "length" && bloat == "length+" && fine == nil,
               "kollaps=\(collapse ?? "-") bläh=\(bloat ?? "-") ok=\(fine ?? "ok")")

        let invented = G.rewriteViolation(source: "Wir treffen uns am Montag im Büro", output: "Treffen Montag 10 Uhr", instruction: "mach's kürzer")
        let oneDigitTranslation = G.rewriteViolation(source: "Treffen am Montag um zehn", output: "Meeting on Monday at 10", instruction: "auf englisch")
        let twoDigitsTranslation = G.rewriteViolation(source: "Treffen am Montag", output: "Meeting on Monday at 10 in room 4", instruction: "english")
        let ok = G.rewriteViolation(source: "Punkt A und Punkt B", output: "- Punkt A\n- Punkt B", instruction: "als stichpunkte")
        report("ContentGuard: Umschreiben – erfundene Zahl abgelehnt, Übersetzung darf eine Zahl ergänzen",
               invented == "neue Zahlen 10" && oneDigitTranslation == nil && twoDigitsTranslation != nil && ok == nil
               && G.rewriteViolation(source: "x", output: " ", instruction: "") == "leer",
               "erfunden=\(invented ?? "-") 1Ziffer=\(oneDigitTranslation ?? "ok") 2Ziffern=\(twoDigitsTranslation ?? "-")")
        report("ContentGuard: Selbstkorrektur-Marker", G.hasSelfCorrection("um 3, ach nee um 4") && G.hasSelfCorrection("Kommando zurück")
               && !G.hasSelfCorrection("oder lass uns das morgen machen") && !G.hasSelfCorrection("Neinhorn"), "")
    }

    // MARK: LocalPolisher

    /// D-022: Langdiktat (≈ 460 Wörter). Im Produkt aus (`chunkedLongTier1`, Real-Voice-Gate): Apple Intelligence
    /// bleibt bei der verlustfreien Stufe 0, kein Modellaufruf. Eingeschaltet stückweise: ein Stück kürzt still → es kommt
    /// unpoliert durch, alles andere poliert, kein Satz fehlt. Schwacher Mac: Budget gedeckelt, heiß kein Modell.
    private static func longDictation(_ report: (String, Bool, String) -> Void) async {
        let raw = (1...30).map { "ähm Satz \($0): wir prüfen heute die Zahlen für Projekt \($0 * 7) und nicht die alten Werte." }.joined(separator: " ")
        let gated = FakePolishModel()
        let product = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: gated)
        let pr = await product.polish(raw, mode: .default, rawMode: false)
        report("LocalPolisher Langdiktat im Produkt: stückweise aus (bench/real/ fehlt), Apple Intelligence bleibt bei Stufe 0",
               !LocalPolisher.chunkedLongTier1 && gated.calls == 0 && pr.fastPathReason == "lang" && pr.text == LocalPostprocess.process(raw),
               "\(gated.calls) Aufrufe, \(pr.fastPathReason ?? "-")")

        let fake = FakePolishModel()
        fake.answer = { input in
            if input.contains("Satz 9:") { return String(input.prefix(input.count / 3)) }   // stilles Kürzen
            return input.replacingOccurrences(of: "ähm ", with: "")
        }
        var p = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: fake)
        p.chunkedLong = true
        p.budgetMs = 800
        p.device = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib)
        let r = await p.polish(raw, mode: .default, rawMode: false)
        let complete = (1...30).allSatisfy { r.text.contains("Satz \($0): wir prüfen heute die Zahlen für Projekt \($0 * 7) und nicht die alten Werte.") }
        let words = LocalPolisher.wordCount(raw)
        report("LocalPolisher Langdiktat (\(words) Wörter): stückweise poliert, Stück mit Schutzverletzung unpoliert, kein Satz fehlt",
               words > 450 && complete && r.tier == .appleIntelligence && fake.calls >= 4
               && (r.guardFallbackReason ?? "").hasPrefix("stückweise 1/"),
               "\(fake.calls) Stücke, \(r.guardFallbackReason ?? "alle poliert"), \(Int(r.ms)) ms")

        let hot = FakePolishModel()
        var h = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: hot)
        h.chunkedLong = true
        h.device = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib, thermal: .critical)
        let hr = await h.polish(raw, mode: .default, rawMode: false)
        report("LocalPolisher Langdiktat auf heißem Mac: kein Modell, ganzer Text Stufe 0 ohne Verlust",
               hot.calls == 0 && hr.fastPathReason == "lang" && hr.text == LocalPostprocess.process(raw), "\(hot.calls) Aufrufe")
    }

    nonisolated private static let longRaw = "ähm ich wollte fragen ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen"

    private static func polisher(_ report: (String, Bool, String) -> Void) async {
        let fake = FakePolishModel()
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }
        let p = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: fake)

        let short = await p.polish("ähm hallo wie geht's", mode: .default, rawMode: false)
        let code = await p.polish(longRaw, mode: .code, rawMode: false)
        let raw = await p.polish(longRaw, mode: .default, rawMode: true)
        var fastOnly = p; fastOnly.engine = .fastOnly
        let fo = await fastOnly.polish(longRaw, mode: .default, rawMode: false)
        report("LocalPolisher Stufe 0: kurze Äußerung, Modus code, Roh-Modus, „nur schnell“ → kein Modellaufruf",
               fake.calls == 0 && short.tier == .fast && short.fastPathReason == "kurz" && short.text == "hallo wie geht's"
               && code.fastPathReason == "code" && raw.fastPathReason == "roh" && fo.fastPathReason == "nur schnell" && short.ms < 5,
               "aufrufe=\(fake.calls) kurz=\(short.text) \(String(format: "%.2f", short.ms)) ms")

        // Real-Voice-Gate: `.auto` nur Selbstkorrekturen ans Modell; > 120 Wörter ohne Selbstkorrektur bleiben dort
        // ganz auf Stufe 0 (wie vorher), mit Apple Intelligence laufen sie stückweise (eigene Attrappe, s. u.)
        var auto = p; auto.engine = .auto
        let autoProse = await auto.polish(longRaw, mode: .default, rawMode: false)
        let veryLongRaw = Array(repeating: "wir prüfen heute die Zahlen", count: 30).joined(separator: " ")
        let veryLong = await auto.polish(veryLongRaw, mode: .default, rawMode: false)
        report("LocalPolisher: `.auto` lässt Fließtext auf Stufe 0 (Real-Voice-Gate), auch > 120 Wörter ohne Selbstkorrektur",
               fake.calls == 0 && autoProse.fastPathReason == "auto: nur Selbstkorrektur" && veryLong.fastPathReason == "lang"
               && veryLong.text == LocalPostprocess.process(veryLongRaw),
               "\(autoProse.fastPathReason ?? "-") / \(veryLong.fastPathReason ?? "-")")
        await longDictation(report)
        // Hebel 6: eindeutige „X, nein warte, Y“-Korrektur löst Stufe 0 selbst (kein Modell, < 5 ms)
        // Clean-Mac (mamac, M1 Pro): Text war richtig, aber die erste Korrektur im Prozess zahlte die kalte
        // Regex-Kompilierung doppelt (Weg-Entscheidung + Stufe 0) und riss die 5 ms. Jetzt: im init vorgewärmt, 1 Auflösung.
        let callsBefore = SelfCorrectionRule.stats.resolveCalls
        let autoRule = await auto.polish("ähm wir treffen uns morgen um 14 Uhr nein warte um 15 Uhr im Studio", mode: .default, rawMode: false)
        let ruleCalls = SelfCorrectionRule.stats.resolveCalls - callsBefore
        report("LocalPolisher: `.auto` + eindeutige Selbstkorrektur → Regel in Stufe 0, kein Modellaufruf", autoRule.tier == .fast
               && autoRule.fastPathReason == "regel: selbstkorrektur" && autoRule.text == "wir treffen uns morgen um 15 Uhr im Studio"
               && fake.calls == 0 && autoRule.ms < 5,
               "\(autoRule.fastPathReason ?? "-"): \(autoRule.text) · \(String(format: "%.2f", autoRule.ms)) ms")
        report("LocalPolisher: Korrektur-Regel im init vorgewärmt und genau 1 Auflösung pro Politur (Kaltstart nicht im Diktat)",
               SelfCorrectionRule.stats.isWarm && ruleCalls == 1, "warm=\(SelfCorrectionRule.stats.isWarm) (Kaltstart \(String(format: "%.1f", SelfCorrectionRule.stats.warmUpMs)) ms) auflösungen=\(ruleCalls)")
        // nicht eindeutig („doch lieber“ zwischen Marker und neuer Zeit) → weiter Stufe 1
        fake.answer = { _ in "Wir treffen uns morgen um 14 Uhr, nein warte, doch lieber um 15 Uhr im Studio." }
        let autoCorrection = await auto.polish("ähm wir treffen uns morgen um 14 Uhr nein warte doch lieber um 15 Uhr im Studio", mode: .default, rawMode: false)
        report("LocalPolisher: `.auto` + nicht eindeutige Selbstkorrektur → Stufe 1", autoCorrection.tier == .appleIntelligence
               && fake.calls == 1, "\(autoCorrection.tier) \(autoCorrection.guardFallbackReason ?? "") \(autoCorrection.text)")
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }

        let tier1 = await p.polish(longRaw, mode: .default, rawMode: false, contextTerms: ["GraphQL"])
        let correctionShort = await p.polish("um 14 Uhr nein 15", mode: .default, rawMode: false)
        report("LocalPolisher Stufe 1 (appleIntelligence): Fließtext → Modell, <transcript>-Rahmung, Guard bestanden; kurze Selbstkorrektur geht ans Modell",
               tier1.tier == .appleIntelligence && tier1.guardFallbackReason == nil && tier1.text.hasPrefix("Ich wollte fragen")
               && fake.lastPrompt?.hasPrefix("<transcript>") == true && correctionShort.fastPathReason == nil && fake.calls == 3,
               "\(tier1.tier) \(tier1.text)")

        // Modell verliert die Verneinung / halluziniert Code / antwortet zu spät / wirft → 0-ms-Rückfall auf Stufe 0
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr doch lieber das Meeting mit dem Team machen." }
        let lostNeg = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.answer = { _ in "```swift\nlet meeting = Date()\n```" }
        let fenced = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.delayMs = 1500
        var quick = p; quick.budgetMs = 150
        let t0 = Date()
        let late = await quick.polish(longRaw, mode: .default, rawMode: false)
        let lateMs = Date().timeIntervalSince(t0) * 1000
        fake.delayMs = 0; fake.error = FakeError()
        let thrown = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.error = nil
        let fastText = LocalPostprocess.process(longRaw)
        report("LocalPolisher: Verneinung weg, Codeblock, Frist, Fehler → Stufe 0 mit Grund, Text nie verloren",
               lostNeg.guardFallbackReason == "negation" && fenced.guardFallbackReason == "codeblock" && late.guardFallbackReason == "frist"
               && lateMs < 900 && thrown.guardFallbackReason?.hasPrefix("fehler") == true
               && [lostNeg, fenced, late, thrown].allSatisfy { $0.tier == .fast && $0.text == fastText },
               "neg=\(lostNeg.guardFallbackReason ?? "-") code=\(fenced.guardFallbackReason ?? "-") frist=\(late.guardFallbackReason ?? "-") in \(Int(lateMs)) ms, fehler=\(thrown.guardFallbackReason ?? "-")")

        // Modell lässt den großen Satzanfang und den Punkt weg (Fall 1)
        fake.answer = { _ in "ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen" }
        let edges = await p.polish("Ich wollte fragen ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen.", mode: .default, rawMode: false)
        report("LocalPolisher: Satzanfang groß und Satzende wie gesprochen wiederhergestellt", edges.tier == .appleIntelligence
               && edges.text == "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen.", edges.text)

        fake.available = false
        let noAI = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.available = true
        report("LocalPolisher: ohne Apple Intelligence Stufe 0 (kein Fehler)", noAI.tier == .fast && noAI.fastPathReason == "kein Apple Intelligence", noAI.fastPathReason ?? "-")

        // Umschreiben der Auswahl
        fake.answer = { _ in "- Punkt A\n- Punkt B" }
        let rw = await p.rewrite(selectedText: "Punkt A und dann noch Punkt B", instruction: "mach daraus stichpunkte")
        fake.answer = { _ in "Treffen Montag 10 Uhr" }
        let rwBad = await p.rewrite(selectedText: "Wir treffen uns am Montag im Büro", instruction: "mach's kürzer")
        let before = fake.calls
        fake.answer = { _ in "Wir treffen uns am Montag   im Büro" }   // Modell kopiert nur
        let rwCopy = await p.rewrite(selectedText: "Wir treffen uns am Montag im Büro", instruction: "mach's förmlich")
        let copyCalls = fake.calls - before
        report("LocalPolisher Umschreiben: Stichpunkte übernommen, erfundene Zahl → Auswahl bleibt, Kopie → 2. Fassung, dann „unverändert“",
               rw.text == "- Punkt A\n- Punkt B" && rwBad.text == nil && rwBad.reason == "neue Zahlen 10"
               && rwCopy.text == nil && rwCopy.reason == "unverändert" && copyCalls == 2
               && fake.lastPrompt?.hasPrefix("Aufgabe: Formuliere den Text förmlich") == true
               && LocalPolisher.rewriteTask(for: "auf Englisch bitte").hasPrefix("Übersetze den Text ins Englische"),
               "\(rw.text ?? "-") / \(rwBad.reason ?? "-") / Kopie: \(rwCopy.reason ?? "-") nach \(copyCalls) Aufrufen")

        // live: Apple Intelligence (macOS 26+), nur ohne --skip-models (Systemmodell, dauert Sekunden)
        guard !CommandLine.arguments.contains("--skip-models") else { print("SKIP Apple-Intelligence-Live (--skip-models)"); return }
        guard AppleIntelligence.isAvailable else { print("SKIP Apple-Intelligence-Live – \(AppleIntelligence.statusText)"); return }
        let live = LocalPolisher(engine: .appleIntelligence, terms: ["Supabase", "Row Level Security"], aliases: [:])
        let supabase = "Ähm, wie kann ich in Supabase eine neue Tabelle anlegen und dafür direkt die Row Level Security aktivieren, also so dass nur eingeloggte Nutzer ihre eigenen Zeilen sehen?"
        let r = await live.polish(supabase, mode: .default, rawMode: false)
        report("Apple Intelligence live (Fall 2): Supabase-Frage wird bereinigt, nicht beantwortet – kein Codeblock, ContentGuard ok",
               !r.text.contains("```") && ContentGuard.validatePolish(raw: supabase, polished: r.text) == nil && !r.text.lowercased().contains("create table"),
               "\(r.tier.rawValue)\(r.guardFallbackReason.map { " (Rückfall: \($0))" } ?? "") \(Int(r.ms)) ms: \(r.text)")
        let selection = "Hallo Alex, vielen Dank für deine ausführliche Nachricht von gestern. Ich habe mir alles in Ruhe angeschaut und finde die Idee mit dem neuen Kursplan sehr gut. Lass uns am Donnerstag kurz telefonieren, dann können wir die letzten offenen Punkte gemeinsam klären."
        let shorter = await live.rewrite(selectedText: selection, instruction: "mach's kürzer")
        let words = { (s: String) in s.split(whereSeparator: \.isWhitespace).count }
        report("Apple Intelligence live: „mach's kürzer“ kürzt die Auswahl, ContentGuard ok",
               shorter.text.map { words($0) < words(selection) && ContentGuard.rewriteViolation(source: selection, output: $0, instruction: "mach's kürzer") == nil } ?? false,
               "\(Int(shorter.ms)) ms: \(shorter.text ?? "Auswahl bleibt (\(shorter.reason ?? "-"))")")
    }

    // MARK: Privatsphäre in der Pipeline

    private static func privacy(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mein geheimer Text für heute", ms: 5) }
        func rig() -> (PipelineSelfTest.Rig, DictationPipeline, PrivateSink) {
            let r = PipelineSelfTest.Rig()
            let sink = PrivateSink()
            var p = r.pipeline(local: ane)
            p.excludedApps = Settings.defaultExcludedApps
            p.pastePrivately = { t in sink.pasted.append(t); return .pasted }
            p.copyPrivately = { t in sink.copied.append(t) }
            p.copyOnly = { t in sink.copiedNormal.append(t) }
            p.rescue = { t, _, _ in sink.rescued.append(t) }
            return (r, p, sink)
        }
        do {   // Inkognito: nichts im Speicher, nichts im Verlauf, WAV weg
            let (r, p, sink) = rig()
            var q = r.req("com.apple.Notes"); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito → 0 Einträge im Verlauf, WAV gelöscht, Einfügen über den privaten Weg",
                   out.privacy == .incognito && r.store.all().isEmpty && !r.audioKept && r.history.count() == 0 && out.id == nil
                   && sink.pasted == ["mein geheimer Text für heute"] && r.pasted.isEmpty && out.kind == .pasted(.pasted),
                   "privacy=\(out.privacy?.rawValue ?? "-") store=\(r.store.all().count) wav=\(r.audioKept) verlauf=\(r.history.count())")
        }
        do {   // Passwort-Manager vorne
            let (r, p, sink) = rig()
            let out = await p.run(samples: samples, r.req("com.1password.1password"))
            report("Privat: ausgeschlossene App (1Password) → 0 Einträge, WAV gelöscht, kein Verlauf",
                   out.privacy == .excludedApp && r.store.all().isEmpty && !r.audioKept && r.history.count() == 0 && sink.pasted.count == 1,
                   "privacy=\(out.privacy?.rawValue ?? "-") store=\(r.store.all().count) wav=\(r.audioKept)")
        }
        do {   // erst beim Einfügen vorne (App gewechselt)
            let (r, p0, sink) = rig()
            var p = p0; p.frontApp = { "com.bitwarden.desktop" }
            let out = await p.run(samples: samples, r.req("com.apple.Notes"))
            report("Privat: beim Einfügen ist ein Passwort-Manager vorne → nichts gespeichert, WAV gelöscht",
                   out.privacy == .excludedApp && r.store.all().isEmpty && r.history.count() == 0 && !r.audioKept && sink.pasted.count == 1,
                   "\(out.privacy?.rawValue ?? "-")")
        }
        do {   // Passwortfeld: nie eingefügt, nie auf die Platte, nie ungefragt in die Zwischenablage (P0 #5: Rettungs-Puffer)
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "com.apple.Safari"); ctx.secure = true
            let out = await p.run(samples: samples, r.req("com.apple.Safari", ctx: ctx))
            report("Privat: Passwortfeld → nicht eingefügt, 0 Einträge, WAV gelöscht, im Rettungs-Puffer statt Zwischenablage",
                   out.kind == .rescued(.secureField) && out.privacy == .secure && r.store.all().isEmpty && !r.audioKept && r.pasted.isEmpty
                   && sink.rescued.count == 1 && sink.copiedNormal.isEmpty && sink.copied.isEmpty,
                   "\(out.kind) store=\(r.store.all().count) wav=\(r.audioKept)")
        }
        do {   // Inkognito + Passwortfeld: Zwischenablage ohne Verlaufs-Eintrag
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "x"); ctx.secure = true
            var q = r.req(ctx: ctx); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito im Passwortfeld → Rettungs-Puffer, keine Zwischenablage", out.kind == .rescued(.secureField)
                   && sink.rescued.count == 1 && sink.copied.isEmpty && sink.copiedNormal.isEmpty && r.store.all().isEmpty, "\(out.kind)")
        }
        do {   // Inkognito, Erkennung scheitert: auch dann keine WAV
            let (r, p0, _) = rig()
            var p = p0; p.local = { _, _ in throw FakeError() }
            var q = r.req(); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito + Erkennung scheitert → WAV trotzdem gelöscht, ehrlicher Hinweis",
                   !r.audioKept && out.hudMessage == "Nicht erkannt – privat, keine Aufnahme gespeichert", out.hudMessage ?? "-")
        }
        do {   // Gegenprobe: normales Diktat speichert wie bisher
            let (r, p, sink) = rig()
            let out = await p.run(samples: samples, r.req("com.apple.Notes"))
            report("Privat: Gegenprobe normales Diktat → Verlauf + WAV bleiben, normaler Einfügeweg",
                   out.privacy == nil && r.store.all().count == 1 && r.history.count() == 1 && out.id != nil && r.audioKept
                   && r.pasted.count == 1 && sink.pasted.isEmpty, "")
        }
    }

    // MARK: Routing in der App (Stufe 0 / Stufe 1 / Roh-Modus)

    private static func routing(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: longRaw, ms: 5) }
        let fake = FakePolishModel()
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }
        do {   // auto → Fließtext Stufe 0 (Real-Voice-Gate), appleIntelligence → Stufe 1
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            p.polisher = LocalPolisher(engine: .auto, model: fake)
            let auto = await p.run(samples: samples, r.req())
            p.polisher = LocalPolisher(engine: .appleIntelligence, model: fake)
            let ai = await p.run(samples: samples, r.req())
            report("Routing: auto → Stufe 0, appleIntelligence → Stufe 1, beides in der App",
                   auto.polishTier == .fast && ai.polishTier == .appleIntelligence
                   && r.pasted.last?.hasPrefix("Ich wollte fragen,") == true, "\(auto.polishTier?.rawValue ?? "-") / \(r.pasted.last ?? "-")")
        }
        do {   // nur schnell: nie ein Modell
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            let before = fake.calls
            p.polisher = LocalPolisher(engine: .fastOnly, model: fake)
            let out = await p.run(samples: samples, r.req())
            report("Routing: „nur schnell“ → Stufe 0, kein Modell-Aufruf", out.polishTier == .fast && fake.calls == before
                   && r.pasted.count == 1, "\(out.polishTier?.rawValue ?? "-") calls=\(fake.calls - before)")
        }
        do {   // Roh-Modus (Terminal, T3): deterministisch wie früher der Daemon, auch wenn Apple Intelligence gewählt ist
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            let before = fake.calls
            p.polisher = LocalPolisher(engine: .appleIntelligence, model: fake)
            let out = await p.run(samples: samples, r.req(raw: true))
            report("Routing: Roh-Modus → native Nachbearbeitung ohne Modell", out.polishTier == .fast && fake.calls == before
                   && r.pasted == [LocalPostprocess.process(longRaw)], "\(r.pasted)")
        }
        do {   // ohne Polisher: nur `LocalPostprocess` mit dem Glossar
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            p.glossary = (["Meeting"], [:])
            let out = await p.run(samples: samples, r.req())
            report("Routing: ohne Polisher → LocalPostprocess mit Glossar", out.polishTier == nil
                   && r.pasted == [LocalPostprocess.process(longRaw, terms: ["Meeting"])] && r.store.last()?.status == "pending", "\(r.pasted)")
        }
        do {   // Umschreiben mit Apple Intelligence; abgelehnt → Auswahl bleibt
            let r = PipelineSelfTest.Rig()
            let ins: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mach daraus stichpunkte", ms: 5) }
            var p = r.pipeline(local: ins)
            let rf = FakePolishModel(); rf.answer = { _ in "- Punkt A\n- Punkt B" }
            p.polisher = LocalPolisher(engine: .auto, model: rf)
            var ctx = DictationContext(bundleID: "com.apple.Notes"); ctx.selectedText = "Punkt A und Punkt B"
            let ok = await p.run(samples: samples, r.req("com.apple.Notes", ctx: ctx, rewrite: true))
            rf.answer = { _ in "Am 12. Mai: Punkt A" }
            let r2 = PipelineSelfTest.Rig()
            var p2 = r2.pipeline(local: ins); p2.polisher = LocalPolisher(engine: .auto, model: rf)
            let bad = await p2.run(samples: samples, r2.req("com.apple.Notes", ctx: ctx, rewrite: true))
            report("Routing: Umschreiben lokal; Guard lehnt ab → Auswahl unverändert",
                   ok.kind == .pasted(.pasted) && r.pasted == ["- Punkt A\n- Punkt B"]
                   && bad.kind == .rewriteUnavailable && r2.pasted.isEmpty && bad.hudMessage == "Umschreiben nicht sicher – Auswahl unverändert",
                   "\(r.pasted) / \(bad.kind) \(bad.guardFallbackReason ?? "-")")
        }
        do {   // „nur schnell“: kein Umschreiben (Auswahl bleibt), auto: umgeschrieben
            let ins: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mach daraus stichpunkte", ms: 5) }
            var ctx = DictationContext(bundleID: "com.apple.Notes"); ctx.selectedText = "Punkt A und Punkt B"
            let rf = FakePolishModel(); rf.answer = { _ in "- Punkt A\n- Punkt B" }
            let r1 = PipelineSelfTest.Rig()
            var p1 = r1.pipeline(local: ins); p1.polisher = LocalPolisher(engine: .fastOnly, model: rf)
            let fast = await p1.run(samples: samples, r1.req("com.apple.Notes", ctx: ctx, rewrite: true))
            let callsAfterFast = rf.calls
            let r2 = PipelineSelfTest.Rig()
            var p2 = r2.pipeline(local: ins); p2.polisher = LocalPolisher(engine: .auto, model: rf)
            let auto = await p2.run(samples: samples, r2.req("com.apple.Notes", ctx: ctx, rewrite: true))
            report("Routing: „nur schnell“ schreibt nie um (Auswahl bleibt); auto → lokal umgeschrieben",
                   fast.kind == .rewriteUnavailable && r1.pasted.isEmpty && callsAfterFast == 0
                   && auto.polishTier == .appleIntelligence && r2.pasted == ["- Punkt A\n- Punkt B"] && rf.calls == 1,
                   "\(r1.pasted) / \(r2.pasted)")
        }
    }

    // MARK: Einstellungen

    private static func settings(_ report: (String, Bool, String) -> Void) {
        let suite = "tell40.selftest.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else { report("Einstellungen: Test-Suite", false, suite); return }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        // Bestand vor 4.0: nur alte Schlüssel
        d.set(false, forKey: "keepInClipboard"); d.set(false, forKey: "pasteEnabled"); d.set(true, forKey: "vocabularyBoost")
        d.set(true, forKey: "modelPolish"); d.set(420, forKey: "restoreDelayMs"); d.set("daemon", forKey: "polishEngine")
        let s = Settings(defaults: d)
        let kept = !s.keepInClipboard && !s.pasteEnabled && s.vocabularyBoost && s.restoreDelayMs == 420
        let defaults = s.polishEngine == .auto && !s.directAXInsert && !s.incognitoMode && s.excludedApps == Settings.defaultExcludedApps
        s.incognitoMode = true; s.polishEngine = .appleIntelligence; s.excludedApps = ["com.example.vault"]
        d.set("quatsch", forKey: "polishEngine")
        let again = Settings(defaults: d)
        report("Einstellungen: alter Bestand bleibt, „daemon“ (Tell ≤ 5.0) wird „Automatisch“, Speichern hält",
               kept && defaults && again.incognitoMode && again.polishEngine == .auto && again.excludedApps == ["com.example.vault"]
               && again.isExcluded("COM.example.Vault") && !again.isExcluded(nil) && !again.keepInClipboard,
               "kept=\(kept) defaults=\(defaults) engine=\(again.polishEngine.rawValue)")
    }

    // MARK: Zwischenablage + Direct AX (nur Regeln, nie ausgeführt)

    private static func clipboard(_ report: (String, Bool, String) -> Void) {
        let pb = NSPasteboard(name: NSPasteboard.Name("de.lucaschweigmann.superwispr.selftest.tell40"))
        defer { pb.releaseGlobally() }
        func types() -> Set<NSPasteboard.PasteboardType> { Set(pb.pasteboardItems?.first?.types ?? []) }
        Paster.write("a", to: pb, transient: true)
        let transient = types()
        Paster.write("b", to: pb, transient: false, concealed: true)
        let concealed = types()
        Paster.write("c", to: pb, transient: false)
        let plain = types()
        report("Zwischenablage: transient = Transient + Concealed, privat liegen lassen = Concealed, normal = keins",
               transient.isSuperset(of: [Paster.transientType, Paster.concealedType])
               && concealed.contains(Paster.concealedType) && !concealed.contains(Paster.transientType)
               && !plain.contains(Paster.concealedType) && !plain.contains(Paster.transientType), "")
        let chrome = FrontApp(pid: 1, bundleID: "com.google.Chrome", name: "Chrome", bundleURL: nil)
        let ghostty = FrontApp(pid: 1, bundleID: "com.mitchellh.ghostty", name: "Ghostty", bundleURL: nil)
        let notes = FrontApp(pid: 1, bundleID: "com.apple.Notes", name: "Notizen", bundleURL: nil)
        report("Direct AX: nie in Chromium/Electron, Terminals oder ohne App (dort ⌘V); native Apps erlaubt",
               Paster.directAXUnsupported(chrome) && Paster.directAXUnsupported(ghostty) && Paster.directAXUnsupported(nil)
               && !Paster.directAXUnsupported(notes), "")
    }

    // MARK: Vokabel-Modell

    private static func ctc(_ report: (String, Bool, String) -> Void) {
        let emptyDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell40-ctc-\(UUID().uuidString)")
        let present = LocalSTT.ctcModelAvailable()
        report("Vokabel-Modell: Prüfung ohne Laden/Netz (leer = fehlt; hier \(present ? "vorhanden" : "nicht vorhanden"))",
               !LocalSTT.ctcModelAvailable(at: emptyDir) && LocalSTT.shared.ctcModelAvailable == present, SuperWisprHome.ctcModelName)
    }
}

/// Aufgezeichnete private Einfüge-/Kopierwege im Selftest
@MainActor
final class PrivateSink {
    var pasted: [String] = []
    var copied: [String] = []
    var copiedNormal: [String] = []
    var rescued: [String] = []
}
