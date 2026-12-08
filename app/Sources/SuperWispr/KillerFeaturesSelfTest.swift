@preconcurrency import AVFoundation
import Foundation
import TellCore

/// Audio-Wahrheit (D-008), Kontext-Chamäleon, Voice-Snippets (D-007) und Diktat-Rettung (P0 #5).
/// Headless: virtuelle Uhr, Attrappen für Einfügen/Retten, Events nur gebaut, nie gesendet, kein Fenster.
@MainActor
enum KillerFeaturesSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        audioTruth(report)
        audioTruthThroughCapture(report)
        chameleon(report)
        await chameleonPipeline(report)
        snippets(report)
        await snippetsPipeline(report)
        await rescue(report)
        secureFocusGuard(report)
        hudStates(report)
    }

    // MARK: Audio-Wahrheit

    /// Virtuelle Uhr: Blöcke alle 10 ms mit festem Spitzenwert, Prüftakt 250 ms wie im Betrieb. Zeitpunkt des ersten
    /// Zustands `want` ab `from` (nil = nie bis `until`).
    private static func simulate(_ w: inout AudioWatchdog, from: Double, until: Double, peak: Int16?, want: AudioWatchdog.State) -> Double? {
        var t = from, nextTick = (from / AudioWatchdog.tickInterval).rounded(.up) * AudioWatchdog.tickInterval
        var hit: Double?
        while t <= until + 1e-9 {
            if let peak { w.frame(at: t, peak: peak) }
            if t + 1e-9 >= nextTick { w.tick(at: t); nextTick += AudioWatchdog.tickInterval }
            if hit == nil, w.state == want { hit = t }
            t += 0.01
        }
        return hit
    }

    static func audioTruth(_ report: (String, Bool, String) -> Void) {
        let voice: Int16 = 4_000        // ~ −18 dBFS
        let room: Int16 = 160           // ~ −46 dBFS Raumrauschen (Nachdenken bei gehaltener Taste)

        // 1) erster echter PCM-Block macht das Signet lebendig, vorher ruht es
        var a = AudioWatchdog(start: 0)
        let before = a.state
        a.frame(at: 0.012, peak: voice)
        report("Audio-Wahrheit: Signet ruht bis zum ersten echten PCM-Block, dann sofort lebendig",
               before == .waiting && a.state == .live, "\(before) → \(a.state)")

        // 2) gar keine Frames: „Kein Signal vom Mikrofon“ unter 2,5 s
        var b = AudioWatchdog(start: 0)
        let noFrames = simulate(&b, from: 0, until: 4, peak: nil, want: .noSignal)
        // 3) nur digitale Nullen ab Start (Hardware-Mute, Gain 0): „Mikrofon stumm“ unter 2,5 s, Signet nie lebendig
        var c = AudioWatchdog(start: 0)
        var everLive = false
        var silentAt: Double?
        var t = 0.0
        while t <= 4 {
            c.frame(at: t, peak: 0)
            if Int((t * 100).rounded()) % 25 == 0 { c.tick(at: t) }
            if c.state == .live { everLive = true }
            if silentAt == nil, c.state == .silent { silentAt = t }
            t += 0.01
        }
        report("Audio-Wahrheit: keine Frames → „Kein Signal vom Mikrofon“ < 2,5 s, nur Nullen → „Mikrofon stumm“ < 2,5 s, Signet bleibt ruhig",
               (noFrames ?? 99) < 2.5 && (silentAt ?? 99) < 2.5 && !everLive && b.state.message == "Kein Signal vom Mikrofon"
               && c.state.message == "Mikrofon stumm",
               String(format: "kein Signal nach %.2f s, stumm nach %.2f s", noFrames ?? -1, silentAt ?? -1))

        // 4) mitten in der Aufnahme: Tap friert ein / Nullen kommen → < 2,5 s ab Fehlerbeginn
        var d = AudioWatchdog(start: 0)
        _ = simulate(&d, from: 0, until: 1, peak: voice, want: .live)
        let frozen = simulate(&d, from: 1.01, until: 5, peak: nil, want: .noSignal).map { $0 - 1.0 }
        var e = AudioWatchdog(start: 0)
        _ = simulate(&e, from: 0, until: 1, peak: voice, want: .live)
        let muted = simulate(&e, from: 1.01, until: 5, peak: 0, want: .silent).map { $0 - 1.0 }
        report("Audio-Wahrheit: Störung mitten in der Aufnahme (Tap eingefroren / stummgeschaltet) sichtbar < 2,5 s",
               (frozen ?? 99) < 2.5 && (muted ?? 99) < 2.5 && d.sawFault && e.sawFault,
               String(format: "eingefroren %.2f s, stumm %.2f s", frozen ?? -1, muted ?? -1))

        // 5) Erholung erst nach 0,5 s gültigem Signal, kurzer Knackser reicht nicht
        var f = AudioWatchdog(start: 0)
        _ = simulate(&f, from: 0, until: 2, peak: 0, want: .silent)
        _ = simulate(&f, from: 2.01, until: 2.3, peak: voice, want: .live)
        let stillSilent = f.state == .silent
        _ = simulate(&f, from: 2.31, until: 2.7, peak: voice, want: .live)
        report("Audio-Wahrheit: Erholung erst nach 0,5 s echtem Signal (0,3 s reichen nicht)", stillSilent && f.state == .live, "\(f.state)")

        // 6) Raumrauschen / Nachdenken 6 s lang: nie eine Warnung
        var g = AudioWatchdog(start: 0)
        _ = simulate(&g, from: 0, until: 0.5, peak: voice, want: .live)
        _ = simulate(&g, from: 0.51, until: 6.5, peak: room, want: .silent)
        report("Audio-Wahrheit: leiser Raum (−46 dBFS) 6 s lang → keine Warnung", g.state == .live && !g.sawFault, "\(g.state)")
        report("Audio-Wahrheit: Spitzenwert + −80-dBFS-Schwelle", AudioWatchdog.peak([0, -3, 2]) == 3 && AudioWatchdog.peak([100, -32768]) == Int16.max
               && AudioWatchdog.silentPeak == 3, "\(AudioWatchdog.peak([0, -3, 2]))")
    }

    /// Echte `AudioCapture.ingest`: Spitzenwerte kommen beim Wächter an (Nullpuffer = 0, Ton > Schwelle).
    static func audioTruthThroughCapture(_ report: (String, Bool, String) -> Void) {
        final class Box: @unchecked Sendable { let lock = NSLock(); var peaks: [Int16] = [] }
        let box = Box()
        let cap = AudioCapture()
        cap.onPeak = { p in box.lock.withLock { box.peaks.append(p) } }
        do { try cap.begin(spool: nil, usePreRoll: false, startEngine: false) } catch {
            report("Audio-Wahrheit über AudioCapture.ingest", false, "begin: \(error)"); return
        }
        // 16 kHz: kein Resampler-Vorlauf, jeder Puffer ergibt genau einen Block
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let zero = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1_600)!
        zero.frameLength = 1_600
        for i in 0..<1_600 { zero.floatChannelData![0][i] = 0 }
        for _ in 0..<3 { cap.ingest(zero) }
        var ph = 0.0
        for _ in 0..<3 { cap.ingest(CaptureSelfTest.buffer(rate: 16_000, channels: 1, frames: 1_600, phase: &ph)) }
        _ = cap.cancel()
        let peaks = box.lock.withLock { box.peaks }
        var w = AudioWatchdog(start: 0)
        for (i, p) in peaks.prefix(3).enumerated() { w.frame(at: 0.1 * Double(i), peak: p) }
        let waitingOnZeros = w.state == .waiting
        for (i, p) in peaks.dropFirst(3).enumerated() { w.frame(at: 0.3 + 0.1 * Double(i), peak: p) }
        report("Audio-Wahrheit über AudioCapture.ingest: Nullpuffer lassen das Signet ruhen, echter Ton macht es lebendig",
               peaks.count >= 6 && peaks.prefix(3).allSatisfy { $0 <= AudioWatchdog.silentPeak }
               && peaks.dropFirst(3).contains { $0 > 5_000 } && waitingOnZeros && w.state == .live,
               "\(peaks.count) Blöcke, Spitzen \(peaks.map(String.init).joined(separator: "/"))")
    }

    // MARK: Kontext-Chamäleon

    static let golden: [(StyleProfile, String, String)] = [
        (.chat, "Bin in zehn Minuten da.", "Bin in zehn Minuten da"),
        (.chat, "Bin gleich da. Bring den Schlüssel mit.", "Bin gleich da. Bring den Schlüssel mit."),
        (.chat, "Kommst du heute Abend?", "Kommst du heute Abend?"),
        (.chat, "Das kostet ca. 3 Euro.", "Das kostet ca. 3 Euro"),
        (.chat, "Treffen wir uns um 10 Uhr, neue Zeile, bring den Laptop mit.", "Treffen wir uns um 10 Uhr\nBring den Laptop mit."),
        (.chat, "Okay, mach ich usw.", "Okay, mach ich usw."),
        (.singleLine, "Wetter Stuttgart morgen.", "Wetter Stuttgart morgen"),
        (.singleLine, "Erste Zeile\nzweite Zeile.", "Erste Zeile zweite Zeile"),
        (.singleLine, "Wie spät ist es in Tokio?", "Wie spät ist es in Tokio?"),
        (.terminal, "git status.", "git status"),
        (.terminal, "npm run build", "npm run build"),
        (.mail, "Hallo Sam, wie besprochen schicke ich dir die Zahlen. Viele Grüße, Alex.",
         "Hallo Sam,\n\nWie besprochen schicke ich dir die Zahlen.\n\nViele Grüße\nAlex"),
        (.mail, "Liebe Frau Weber, danke für die schnelle Antwort. Beste Grüße.",
         "Liebe Frau Weber,\n\nDanke für die schnelle Antwort.\n\nBeste Grüße"),
        (.mail, "Sag ihm schöne Grüße.", "Sag ihm schöne Grüße."),
        (.mail, "Die Zahlen kommen morgen.", "Die Zahlen kommen morgen."),
        (.notes, "Überschrift Wochenplan. Erstens Training planen, zweitens Mails beantworten, drittens Einkauf.",
         "# Wochenplan\n1. Training planen\n2. Mails beantworten\n3. Einkauf"),
        (.notes, "Für morgen erstens Training, zweitens Mails.", "Für morgen:\n1. Training\n2. Mails"),
        (.notes, "Erstens war das gut.", "Erstens war das gut."),
        (.code, "Bau die Supabase Edge Function um.", "Bau die Supabase Edge Function um."),
        (.standard, "Bin in zehn Minuten da.", "Bin in zehn Minuten da."),
    ]

    static let werCorpus: [String] = [
        "Hallo Alex, wie besprochen schicke ich dir morgen früh die aktuellen GraphQL-Zahlen für Kunde Nord. Viele Grüße, Alex.",
        "Bin in zehn Minuten da, bring den Schlüssel mit.", "Kannst du mir die PR #142 bis Freitag reviewen?",
        "Überschrift Sprint. Erstens API fertig, zweitens Tests, drittens Deploy am 3. Dezember.",
        "Das Meeting ist um 14:30 Uhr, neue Zeile, Raum 2.04 im zweiten Stock.", "git commit -m fix: Tippfehler im README.",
        "Ich glaube nicht, dass wir das schaffen. Lass uns das verschieben.", "Wetter Stuttgart morgen.",
        "Sehr geehrte Damen und Herren, anbei die Rechnung Nr. 2026-118. Mit freundlichen Grüßen.",
        "Liebe Grüße an alle, neuer Absatz, und danke für gestern!", "Für morgen erstens Training, zweitens Mails, drittens Einkauf.",
        "Bau die Supabase Edge Function so um, dass sie den Webhook erst nach der Signaturprüfung verarbeitet.",
        "Kein Problem, mache ich ca. bis 18 Uhr.", "Ist das wirklich 1,5 Millionen oder nur 150.000?",
    ]

    static func chameleon(_ report: (String, Bool, String) -> Void) {
        // Erkennung: App + Feldform → Profil
        let cases: [(Mode, String?, Bool?, StyleProfile)] = [
            (.chat, "com.tinyspeck.slackmacgap", false, .chat), (.chat, "net.whatsapp.WhatsApp", nil, .chat),
            (.email, "com.apple.mail", false, .mail), (.email, "com.apple.mail", true, .singleLine),
            (.code, "com.todesktop.230313mzl4w4u92", false, .code), (.code, "com.t3tools.t3code", nil, .code),
            (.code, "com.apple.Terminal", nil, .terminal), (.notes, "md.obsidian", false, .notes),
            (.default, "com.apple.Safari", true, .singleLine), (.default, "com.example.unknown", false, .standard),
            (.default, nil, nil, .standard),
        ]
        let wrong = cases.filter { ContextChameleon.profile(mode: $0.0, bundleID: $0.1, singleLineField: $0.2) != $0.3 }
        let roles = ContextCapture.singleLine(role: "AXTextField", subrole: nil) == true
            && ContextCapture.singleLine(role: "AXTextField", subrole: "AXSearchField") == true
            && ContextCapture.singleLine(role: "AXComboBox", subrole: nil) == true
            && ContextCapture.singleLine(role: "AXTextArea", subrole: nil) == false
            && ContextCapture.singleLine(role: "AXWebArea", subrole: nil) == nil
        report("Kontext-Chamäleon: App + AX-Feldform → Form (Chat, Mail, Code, Terminal, Notiz, Einzeilig, Standard)",
               wrong.isEmpty && roles, wrong.map { "\($0.1 ?? "nil")/\(String(describing: $0.2))" }.joined(separator: ", "))

        let bad = golden.filter { ContextChameleon.apply($0.1, $0.0) != $0.2 }
        report("Kontext-Chamäleon: Golden-Set \(golden.count) Fälle exakt (Chat ohne Punkt, Mail-Zeilen, Liste, Überschrift, einzeilig)",
               bad.isEmpty, bad.prefix(3).map { "\($0.0.rawValue): '\(ContextChameleon.apply($0.1, $0.0))'" }.joined(separator: " | "))

        // 0 WER-Verlust: Inhaltswörter bleiben in jeder Form identisch (nur Satzzeichen, Umbrüche, Form-Befehle ändern sich)
        var lost: [String] = []
        for text in werCorpus + golden.map(\.1) {
            for p in StyleProfile.allCases where ContextChameleon.contentWords(ContextChameleon.apply(text, p)) != ContextChameleon.contentWords(text) {
                lost.append("\(p.rawValue): \(text.prefix(30))")
            }
        }
        report("Kontext-Chamäleon: 0 WER-Verlust (\((werCorpus.count + golden.count) * StyleProfile.allCases.count) Läufe, Inhaltswörter unverändert)",
               lost.isEmpty, lost.prefix(3).joined(separator: " | "))

        let t0 = Date()
        for _ in 0..<200 { for text in werCorpus { for p in StyleProfile.allCases { _ = ContextChameleon.apply(text, p) } } }
        let perCall = Date().timeIntervalSince(t0) * 1000 / Double(200 * werCorpus.count * StyleProfile.allCases.count)
        report("Kontext-Chamäleon: unter 1 ms je Diktat", perCall < 1, String(format: "%.3f ms", perCall))
    }

    static func chameleonPipeline(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        // Slack: Chat-Zeile ohne Punkt, `Original` kennt den Text mit Punkt
        do {
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Bin in zehn Minuten da.", ms: 5) })
            p.frontApp = { "com.tinyspeck.slackmacgap" }
            let out = await p.run(samples: samples, r.req("com.tinyspeck.slackmacgap", raw: true, mode: .chat))
            report("Kontext-Chamäleon in der Pipeline: Slack → ohne Schlusspunkt eingefügt, `Original` = mit Punkt",
                   out.kind == .pasted(.pasted) && r.pasted == ["Bin in zehn Minuten da"] && out.form == .chat
                   && out.formOriginal == "Bin in zehn Minuten da." && out.insertedApp == "com.tinyspeck.slackmacgap",
                   "\(r.pasted) form=\(out.form) original=\(out.formOriginal ?? "-")")
        }
        // Suchfeld (einzeilig) in unbekannter App
        do {
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Wetter Stuttgart morgen.", ms: 5) })
            p.frontApp = { "com.apple.Safari" }
            var ctx = DictationContext(bundleID: "com.apple.Safari"); ctx.singleLineField = true
            let out = await p.run(samples: samples, r.req("com.apple.Safari", ctx: ctx, raw: true))
            // mitten im Text einer Mail: keine Mail-Zeilen (Anrede gehört dann nicht an den Anfang)
            let r2 = PipelineSelfTest.Rig()
            var p2 = r2.pipeline(local: { _, _ in LocalSTT.Output(text: "Hallo Alex, die Zahlen kommen.", ms: 5) })
            p2.frontApp = { "com.apple.mail" }
            var c2 = DictationContext(bundleID: "com.apple.mail"); c2.before = "Wie gesagt: "
            _ = await p2.run(samples: samples, r2.req("com.apple.mail", ctx: c2, raw: true, mode: .email))
            report("Kontext-Chamäleon in der Pipeline: Suchfeld einzeilig ohne Punkt, mitten in einer Mail keine Mail-Zeilen",
                   r.pasted == ["Wetter Stuttgart morgen"] && out.form == .singleLine && !(r2.pasted.first ?? "\n").contains("\n"),
                   "\(r.pasted) | \(r2.pasted)")
        }
    }

    // MARK: Voice-Snippets

    static func snippets(_ report: (String, Bool, String) -> Void) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-snippets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnippetStore(url: dir.appendingPathComponent("studio/snippets.json"), device: "studio")
        let a = store.upsert(trigger: "Kalender-Link", text: "https://example.com/termin/30min")
        let b = store.upsert(trigger: "Signatur", text: "Viele Grüße\nAlex")
        let again = store.upsert(trigger: "kalender link", text: "https://example.com/termin/15min")
        let tooCommon = store.upsert(trigger: "Hallo", text: "x")
        let empty = store.upsert(trigger: "  ", text: "x")
        let mode = (try? FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let reloaded = SnippetStore(url: store.url, device: "studio").active
        var okKinds = false
        if case .added = a, case .added = b, case .updated(let u) = again, u.rev == 2, u.text.hasSuffix("15min"),
           case .invalid = tooCommon, case .invalid = empty { okKinds = true }
        let removed = store.remove(id: reloaded.first { $0.trigger == "Signatur" }?.id ?? "")
        let afterRemove = store.load()
        report("Snippets: snippets.json 0600, gleicher Auslöser aktualisiert (rev 2), Allerweltswort abgelehnt, Löschen = Löschmarker",
               okKinds && mode == 0o600 && reloaded.count == 2 && removed && afterRemove.active.map(\.trigger) == ["kalender link"]
               && afterRemove.snippets.count == 2 && afterRemove.snippets.contains { $0.deleted && $0.trigger == "Signatur" },
               "mode=\(String(mode, radix: 8)) aktiv=\(afterRemove.active.map(\.trigger))")

        // Export → Import auf zweitem Gerät, idempotent; Löschmarker und höhere Version gewinnen; fremde Datei abgelehnt
        let book = SnippetStore(url: dir.appendingPathComponent("macbook/snippets.json"), device: "macbook")
        book.upsert(trigger: "Zusage", text: "Ich bin dabei.")
        let exported = SnippetStore.exportData(store.load())
        let parsed = exported.flatMap(SnippetStore.parse)
        let first = parsed.map(book.merge) ?? .init()
        let second = parsed.map(book.merge) ?? .init()
        // Gegenrichtung: MacBook ändert „kalender link“ (höhere Version) → Studio übernimmt
        if let k = book.active.first(where: { $0.trigger == "kalender link" }) { book.upsert(trigger: k.trigger, text: "https://example.com/neu") }
        let back = SnippetStore.exportData(book.load()).flatMap(SnippetStore.parse).map(store.merge) ?? .init()
        let glossaryJSON = Data(#"{"terms":["GraphQL"],"aliases":{}}"#.utf8)
        report("Snippets: Export/Import ohne Verlust, zweiter Import ändert nichts, neuere Version gewinnt, Glossar ist keine Snippet-Datei",
               first.added == 1 && second.isEmpty && book.active.map(\.trigger).sorted() == ["kalender link", "Zusage"].sorted()
               && back.updated >= 1 && store.active.first?.text == "https://example.com/neu"
               && SnippetStore.parse(glossaryJSON) == nil && LocalGlossaryStore.parse(exported ?? Data()) == nil,
               "first=\(first) second=\(second) back=\(back) \(store.active.map(\.text))")

        // Ersetzen: allein, mitten im Satz, Schreibweisen, ganze Wörter, längster Auslöser zuerst
        let now = Date().timeIntervalSince1970
        func sn(_ t: String, _ x: String) -> Snippet { Snippet(id: t, trigger: t, text: x, rev: 1, device: "t", updated: now) }
        let set = [sn("Kalender-Link", "https://example.com/termin"), sn("Signatur", "Viele Grüße\nAlex"),
                   sn("Signatur privat", "LG Alex"), sn("Standard-Zusage", "Danke, ich bin dabei.")]
        let cases: [(String, String, Int)] = [
            ("Mein Kalender-Link.", "Mein https://example.com/termin.", 1),
            ("Kalender-Link.", "https://example.com/termin", 1),
            ("Hier ist mein Kalenderlink, buch dir was.", "Hier ist mein https://example.com/termin, buch dir was.", 1),
            ("Hier ist mein Kalender Link.", "Hier ist mein https://example.com/termin.", 1),
            ("Signatur privat", "LG Alex", 1),
            ("Danke dir. Signatur", "Danke dir. Viele Grüße\nAlex", 1),
            ("Öffne die Signatur-Datei.", "Öffne die Signatur-Datei.", 0),
            ("Die Signaturen fehlen.", "Die Signaturen fehlen.", 0),
            ("Schick mir den Kalender und den Link.", "Schick mir den Kalender und den Link.", 0),
        ]
        let failed = cases.filter { c in
            let e = SnippetEngine.expand(c.0, snippets: set)
            return e.text != c.1 || e.hits.count != c.2
        }
        report("Snippets: allein und mitten im Satz ersetzt, Bindestrich/Leerzeichen/zusammen gleich, ganze Wörter, längster zuerst",
               failed.isEmpty, failed.map { "'\($0.0)' → '\(SnippetEngine.expand($0.0, snippets: set).text)'" }.joined(separator: " | "))

        // 20 Auslöser in 200 Diktaten ohne Auslöser: 0 falsche Ersetzungen; 20 Diktate mit Auslöser: alle getroffen; < 1 ms
        let triggers = ["Kalender-Link", "Signatur", "Standard-Zusage", "Adresse Büro", "Bankverbindung", "Zoom-Raum", "Absage höflich",
                        "Rechnungsadresse", "Lieferadresse", "Telefonnummer Büro", "Steuernummer", "Website-Link", "Podcast-Link",
                        "Zusage Termin", "Feedback-Formular", "Onboarding-Mail", "Wochenbericht", "Urlaubsnotiz", "Danke-Satz", "Grußformel"]
        let many = triggers.map { sn($0, "<\($0)>") }
        let subjects = ["Ich", "Wir", "Das Team", "Lena", "Der Kunde"], verbs = ["schickt", "braucht", "prüft", "kennt", "sucht"]
        let objects = ["den Kalender", "einen Link", "die Adresse", "das Büro", "die Rechnung", "eine Signaturdatei", "den Zoom-Call",
                       "die Steuer", "den Bericht", "die Website", "das Formular", "die Zusage", "eine Absage", "den Podcast"]
        var corpus: [String] = []
        for i in 0..<200 {
            corpus.append("\(subjects[i % 5]) \(verbs[(i / 5) % 5]) \(objects[i % objects.count]) bis \(["Montag", "Freitag", "morgen", "heute"][i % 4]).")
        }
        let falseHits = corpus.filter { SnippetEngine.expand($0, snippets: many).changed }
        let positives = triggers.map { "Schick bitte \($0) an Lena." }
        let missed = positives.enumerated().filter { i, text in SnippetEngine.expand(text, snippets: many).text != "Schick bitte <\(triggers[i])> an Lena." }
        let t0 = Date()
        for text in corpus { _ = SnippetEngine.expand(text, snippets: many) }
        let ms = Date().timeIntervalSince(t0) * 1000 / Double(corpus.count)
        report("Snippets: 20 Auslöser × 200 Diktate → 0 falsche Ersetzungen, 20/20 Treffer, unter 1 ms je Diktat",
               falseHits.isEmpty && missed.isEmpty && ms < 1,
               String(format: "falsch %d, verfehlt %d, %.3f ms", falseHits.count, missed.count, ms))

        // Platzhalter + Anlegen per Stimme
        var comps = DateComponents(); comps.year = 2026; comps.month = 11; comps.day = 29; comps.hour = 9; comps.minute = 41
        let date = Calendar(identifier: .gregorian).date(from: comps)!
        let filled = SnippetEngine.fillPlaceholders("Stand {datum}, {wochentag} {uhrzeit}: {zwischenablage} {unbekannt}", now: date,
                                                    clipboard: { "Ablage" })
        let commands: [(String, String?)] = [
            ("Speicher das als Snippet Kalender-Link", "Kalender-Link"), ("Speichere das als Snippet Signatur.", "Signatur"),
            ("Leg das als Snippet Zusage an", "Zusage"), ("Merk dir das als Snippet Bank Daten", "Bank Daten"),
            ("Mach das kürzer", nil), ("Speicher das als Datei", nil),
        ]
        let badCmd = commands.filter { SnippetEngine.saveCommand($0.0) != $0.1 }
        report("Snippets: Platzhalter {datum} {wochentag} {uhrzeit} {zwischenablage}, „Speicher das als Snippet …“ erkannt",
               filled == "Stand 29.11.2026, Sonntag 09:41: Ablage {unbekannt}" && badCmd.isEmpty,
               "\(filled) | \(badCmd.map(\.0))")
    }

    static func snippetsPipeline(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let now = Date().timeIntervalSince1970
        let link = Snippet(id: "k", trigger: "Kalender-Link", text: "https://example.com/termin", rev: 1, device: "t", updated: now)
        // mitten im Satz ersetzt, `Wörtlich` kennt die gesprochenen Wörter; die Rücknahme findet den Text am Cursor
        do {
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Hier ist mein Kalender-Link, buch dir was.", ms: 5) })
            p.snippets = [link]
            p.frontApp = { "com.apple.Notes" }
            let out = await p.run(samples: samples, r.req("com.apple.Notes", raw: true))
            let inserted = r.pasted.first ?? ""
            let field = "Notiz: " + inserted
            let at = TextReplacer.rangeOfJustInserted(inserted, value: field, cursor: (field as NSString).length)
            let changed = TextReplacer.rangeOfJustInserted(inserted, value: field + "x", cursor: (field as NSString).length + 1)
            report("Snippets in der Pipeline: mitten im Satz ersetzt, `Wörtlich` = gesprochene Wörter, Rücknahme nur bei unverändertem Feld",
                   inserted == "Hier ist mein https://example.com/termin, buch dir was." && out.snippetHits.count == 1
                   && out.literal == "Hier ist mein Kalender-Link, buch dir was." && at?.location == 7 && changed == nil,
                   "'\(inserted)' literal='\(out.literal ?? "-")'")
        }
        // Text markiert + „Speicher das als Snippet Signatur“: angelegt, nichts eingefügt, nichts umgeschrieben
        do {
            let r = PipelineSelfTest.Rig()
            var saved: [(String, String)] = []
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Speicher das als Snippet Signatur", ms: 5) })
            p.saveSnippet = { t, x in saved.append((t, x)); return .added(Snippet(id: "s1", trigger: t, text: x, rev: 1, device: "t", updated: 0)) }
            var ctx = DictationContext(bundleID: "com.apple.mail"); ctx.selectedText = "Viele Grüße\nAlex"
            let out = await p.run(samples: samples, r.req("com.apple.mail", ctx: ctx, rewrite: true))
            report("Snippets per Stimme: markierter Text + „Speicher das als Snippet Signatur“ → angelegt, Auswahl unverändert",
                   out.kind == .snippetSaved(trigger: "Signatur", id: "s1") && saved.first?.0 == "Signatur"
                   && saved.first?.1 == "Viele Grüße\nAlex" && r.pasted.isEmpty && r.history.count() == 0,
                   "\(out.kind) verlauf=\(r.history.count())")
        }
        // Passwortfeld: Snippets werden nie expandiert (und nichts eingefügt)
        do {
            let r = PipelineSelfTest.Rig()
            var rescued: [String] = []
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Kalender-Link", ms: 5) })
            p.snippets = [link]
            p.rescue = { t, _, _ in rescued.append(t) }
            var ctx = DictationContext(bundleID: "x"); ctx.secure = true
            _ = await p.run(samples: samples, r.req(ctx: ctx, raw: true))
            report("Snippets: im Passwortfeld nie ersetzt", rescued == ["Kalender-Link"] && r.pasted.isEmpty, "\(rescued)")
        }
    }

    // MARK: Diktat-Rettung

    static func rescue(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "Das ist mein langes Diktat.", ms: 5) }
        final class Sink { var rescued: [(String, Bool, RescueReason)] = []; var clipboard: [String] = [] }
        func rig() -> (PipelineSelfTest.Rig, DictationPipeline, Sink) {
            let r = PipelineSelfTest.Rig(), sink = Sink()
            var p = r.pipeline(local: ane)
            p.rescue = { t, priv, why in sink.rescued.append((t, priv, why)) }
            p.copyOnly = { sink.clipboard.append($0) }
            p.copyPrivately = { sink.clipboard.append($0) }
            p.pastePrivately = { t in r.pasted.append(t); return r.pasteResult }
            return (r, p, sink)
        }

        // 1) Puffer: genau einmal, privat verfällt nach 10 min, leer zählt nicht
        let buf = RescueBuffer()
        let t0 = Date()
        buf.keep("geheim", isPrivate: true, reason: .secureField, now: t0)
        let fresh = buf.current(now: t0.addingTimeInterval(599))?.text
        let expired = buf.current(now: t0.addingTimeInterval(601))
        buf.keep("normal", isPrivate: false, reason: .appSwitched, now: t0)
        let old = buf.current(now: t0.addingTimeInterval(86_400))?.text
        let once = buf.take()?.text, twice = buf.take()
        buf.keep("   ", isPrivate: false, reason: .notDelivered)
        report("Rettungs-Puffer: genau einmal einfügbar, privat nach 10 min weg, normal bleibt, Leeres zählt nicht",
               fresh == "geheim" && expired == nil && old == "normal" && once == "normal" && twice == nil && buf.current() == nil, "")

        // 2) Passwortfeld: gerettet, NIE in der System-Zwischenablage, kein Einfügen, kein Return, nichts gespeichert
        do {
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "com.apple.Safari"); ctx.secure = true
            let out = await p.run(samples: samples, r.req("com.apple.Safari", ctx: ctx, raw: true, enter: true))
            report("Rettung: Passwortfeld → Rettungs-Puffer (privat), nie Zwischenablage, kein Einfügen, kein Return, 0 Einträge",
                   out.kind == .rescued(.secureField) && sink.rescued.count == 1 && sink.rescued[0].1 && sink.clipboard.isEmpty
                   && r.pasted.isEmpty && r.enters == 0 && r.store.all().isEmpty && !r.audioKept,
                   "\(out.kind) clip=\(sink.clipboard.count)")
        }
        // 3) Inkognito + Secure Input erst beim Einfügen: ebenso nie Zwischenablage
        do {
            let (r, p0, sink) = rig()
            var p = p0; p.secureNow = { true }
            var q = r.req("com.apple.Notes", raw: true); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Rettung: Inkognito + Secure Input beim Einfügen → Puffer, nie Zwischenablage",
                   out.kind == .rescued(.secureField) && sink.clipboard.isEmpty && sink.rescued.first?.1 == true && r.pasted.isEmpty, "\(out.kind)")
        }
        // 4) nach dem Loslassen App gewechselt: nicht ins falsche Ziel, kein Return, Text im Verlauf + Puffer
        do {
            let (r, p0, sink) = rig()
            var p = p0; p.frontApp = { "com.apple.Safari" }
            var q = r.req("com.apple.Notes", raw: true, enter: true); q.appAtKeyUp = "com.apple.Notes"
            let out = await p.run(samples: samples, q)
            // während des Sprechens gewechselt (beim Loslassen schon vorne): wie bisher dort einfügen
            let (r2, p2a, _) = rig()
            var p2 = p2a; p2.frontApp = { "com.apple.Safari" }
            var q2 = r2.req("com.apple.Notes", raw: true); q2.appAtKeyUp = "com.apple.Safari"
            let out2 = await p2.run(samples: samples, q2)
            report("Rettung: App nach dem Loslassen gewechselt → gerettet (kein falsches Ziel, kein Return); beim Sprechen gewechselt → eingefügt",
                   out.kind == .rescued(.appSwitched) && r.pasted.isEmpty && r.enters == 0 && sink.rescued.first?.0 == "Das ist mein langes Diktat."
                   && r.store.last()?.status == "rescued" && out2.kind == .pasted(.pasted) && r2.pasted.count == 1,
                   "\(out.kind) / \(out2.kind)")
        }
        // 5) ⌘V nachweislich ohne Wirkung: gerettet, kein zweiter Versuch, kein Return
        do {
            let (r, p, sink) = rig()
            r.pasteResult = .notDelivered
            let out = await p.run(samples: samples, r.req("com.apple.Notes", raw: true, enter: true))
            report("Rettung: Einfügen kam nicht an → genau ein Versuch, gerettet, kein Return",
                   out.kind == .rescued(.notDelivered) && r.pasted.count == 1 && r.enters == 0 && sink.rescued.count == 1, "\(out.kind)")
        }
        // 6) Rücknahme/Markieren: Bereich exakt links vom Cursor (UTF-16, Umlaute/Emoji), Anhängsel, ⇧←-Events nur gebaut
        let value = "Grüße 👋 an Jörg. Bin da"
        let r1 = TextReplacer.rangeOfJustInserted("Bin da", value: value, cursor: (value as NSString).length)
        let r2 = TextReplacer.rangeOfJustInserted("👋 an Jörg", value: "Grüße 👋 an Jörg", cursor: ("Grüße 👋 an Jörg" as NSString).length)
        let ev = TextReplacer.shiftLeftEvents(count: 3)
        report("Rücknahme & Markierung (D-007): Text links vom Cursor exakt gefunden, Anhängsel erkannt, ⇧← als eigene Events",
               r1 == NSRange(location: (value as NSString).length - 6, length: 6) && r2?.length == ("👋 an Jörg" as NSString).length
               && TextReplacer.appendOnly(from: "Bin da", to: "Bin da.") == "." && TextReplacer.appendOnly(from: "a", to: "b") == nil
               && ev.count == 6 && ev.allSatisfy { Paster.isOwn($0) && $0.flags.contains(.maskShift) },
               "\(String(describing: r1)) \(String(describing: r2)) events=\(ev.count)")
    }

    // MARK: Passwortfeld-Fokus-Guard (Live-Bug 02.12.: inaktives Browser-Fenster blockiert nicht mehr)

    static func secureFocusGuard(_ report: (String, Bool, String) -> Void) {
        let chrome = "com.google.Chrome"
        let safari = "com.apple.Safari"
        let t3 = "com.t3tools.t3code"
        let terminal = "com.apple.Terminal"
        let secAgent = "com.apple.SecurityAgent"

        // 1) Echtes AXSecureTextField blockiert immer (auch ohne Secure Event Input)
        let axDirect = ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: "AXSecureTextField",
            secureInputEnabled: false, secureInputOwnerPID: nil, frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXSecureTextField", focusedSubrole: nil,
            secureInputEnabled: false, secureInputOwnerPID: nil, frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: echtes AXSecureTextField blockiert immer", axDirect, "")

        // 2) Lucas Live-Bug: Twilio-Login im Browser links hält globales Secure Input (PID 200), Cursor ist rechts in T3 Code (PID 100)
        let crossAppAllowed = !ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: t3
        ) && !ContextCapture.evaluateSecure(
            focusedRole: nil, focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: safari,
            frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: fremdes Fenster mit offenem Passwortfeld blockiert andere App nicht", crossAppAllowed, "")

        // 3) Zwei Fenster desselben Browsers (PID 100): Twilio links, normales Eingabefeld rechts → erlaubt; Passwortfeld/nil/AXWebArea → blockiert
        let sameBrowser = !ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && !ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: safari,
            frontPID: 100, frontBundleID: safari
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: "AXSecureTextField",
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: nil, focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXWebArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        )
        report("Passwortfeld-Guard: gleicher Browser → normales Textfeld frei, Passwortfeld/ohne AX fail-closed", sameBrowser, "")

        // 4) Fail-Closed-Schutz: Terminal sudo-Prompt, macOS SecurityAgent-Modal, unbekannter Besitzer → immer blockiert
        let failClosed = ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: terminal,
            frontPID: 100, frontBundleID: terminal
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: secAgent,
            frontPID: 100, frontBundleID: t3
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: nil, secureInputOwnerBundleID: nil,
            frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: Terminal sudo, SecurityAgent-Dialog & unbekannter Besitzer bleiben gesperrt", failClosed, "")
    }

    // MARK: Pille

    static func hudStates(_ report: (String, Bool, String) -> Void) {
        let decided = HUDPhase.decided(label: "Snippet: Kalender-Link", action: "Wörtlich")
        report("Pille: neue Zustände sind kurz und blockieren nie (kein Busy), Stille-Zeilen auf Deutsch",
               !decided.isBusy && !HUDPhase.rescued(.secureField).isBusy && !HUDPhase.confirm(text: "x", action: "y").isRecording
               && AudioWatchdog.State.waiting.message == nil && AudioWatchdog.State.live.message == nil
               && StyleProfile.chat.pillLabel == "Als Chat-Zeile" && StyleProfile.singleLine.pillLabel == "Einzeilig, ohne Punkt",
               "")
    }
}
