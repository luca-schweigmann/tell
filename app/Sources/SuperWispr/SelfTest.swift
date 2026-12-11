import AppKit
import Foundation
import SwiftUI
import TellCore

@MainActor
enum SelfTest {
    private static var failures = 0

    private static func report(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
    }

    static func run() async -> Int32 {
        testModes()
        testWav()
        testClipboard()
        testStateMachine()
        TriggerSelfTest.run(report: report)
        await AirPodsAppShotSelfTest.run(report: report)
        await T3BridgeSelfTest.run(report: report)
        testDiff()
        testV3()
        testHUDAnchor()
        testHUDScreens()
        testDesign()
        testTraces()
        await PipelineSelfTest.run(report: report)
        await StreamingSelfTest.run(report: report)
        await ExpressiveVoiceSelfTest.run(report: report)
        await CaptureSelfTest.run(report: report)
        IdlePowerSelfTest.run(report: report)
        await ReviewSelfTest.run(report: report)
        await GateSelfTest.run(report: report)
        DeepAppContextSelfTest.run(report: report)
        await PublicReadinessSelfTest.run(report: report)
        await Tell40SelfTest.run(report: report)
        await MeetingsSelfTest.run(report: report)
        await SpeedSelfTest.run(report: report)
        await Tell50SelfTest.run(report: report)
        await Tell50PillSelfTest.run(report: report)
        await KillerFeaturesSelfTest.run(report: report)
        await DeviceSyncSelfTest.run(report: report)
        testNativeOnly()
        EarnedInvitationSelfTest.run(report: report)
        await TellCLISelfTest.run(report: report)
        await CohereSelfTest.run(report: report)
        await OnboardingSelfTest.run(report: report)
        await ClipsSelfTest.run(report: report)
        await Wave1SelfTest.run(report: report)
        await WeakHardwareSelfTest.run(report: report)
        await Wave4ASelfTest.run(report: report)
        if CommandLine.arguments.contains("--skip-models") {
            print("SKIP Neural-Engine-Prüfungen (--skip-models)")
        } else {
            await testLocalSTT()
            await testBoost()
            await ReviewSelfTest.modelFallback(report: report)
        }
        print(failures == 0 ? "ERGEBNIS: OK" : "ERGEBNIS: \(failures) FAIL")
        return failures == 0 ? 0 : 1
    }

    static func testV3() {
        let learnFails = AutoLearnWatcher.selfCheck()
        report("Auto-Lernen: Diff-Regeln (13 Fälle)", learnFails.isEmpty, learnFails.joined(separator: "; "))
        var ctx = DictationContext(bundleID: "com.apple.mail")
        ctx.before = "Hallo Alex, wie besprochen schicke ich dir"; ctx.after = " morgen."
        let adapted = ContextText.adapt("Die GraphQL-Zahlen.", to: ctx)
        report("Mitten im Satz: klein, Leerzeichen, kein Punkt", adapted == " die GraphQL-Zahlen", "'\(adapted)'")
        let keep = ContextText.adapt("ACME ist wichtig.", to: ctx)
        report("Mitten im Satz: Marke bleibt groß", keep == " ACME ist wichtig", "'\(keep)'")
        var c2 = DictationContext(bundleID: "x"); c2.before = "Deploy läuft über Vercel und SuperWispr v3, Ticket ACME-142 an @lena."
        let terms = ContextText.terms(from: c2)
        report("Cursor-Begriffe", terms.contains("SuperWispr") && terms.contains("ACME-142") && !terms.contains("Deploy") && !terms.contains("v3") && !terms.contains("lena"), terms.joined(separator: ", "))
        // Leeres Eingabefeld (90 % der Diktate): Begriffe kommen aus Fenstertitel und sichtbarem Text
        var c3 = DictationContext(bundleID: "com.t3tools.t3code")
        c3.windowTitle = "SuperWispr — acme42-web-app — T3 Code"
        c3.screenSnippet = "Generation AI · Neue Nachricht · Deploy der GraphQL-Anbindung über Supabase Edge Functions · Ticket ACME-142 · Die Zahlen von North Star Studio"
        let screen = ContextText.terms(from: c3)
        let wantScreen = ["SuperWispr", "acme42-web-app", "T3", "Generation AI", "GraphQL", "Supabase Edge Functions", "ACME-142", "North Star Studio"]
        let missing = wantScreen.filter { w in !screen.contains(w) }
        let noise = screen.filter { ["Neue Nachricht", "Die Zahlen", "Deploy"].contains($0) }
        report("Bildschirm-Begriffe bei leerem Feld (Fenstertitel + sichtbarer Text)", c3.before == nil && missing.isEmpty && noise.isEmpty
               && screen.firstIndex(of: "SuperWispr")! < screen.firstIndex(of: "Generation AI")!,
               "\(screen.joined(separator: ", "))\(missing.isEmpty ? "" : " | fehlt: \(missing)")\(noise.isEmpty ? "" : " | Rauschen: \(noise)")")
        // Cursor-Text zuerst, Grenze 18, Satzanfang am Cursor ist kein Eigenname, Secure liefert nichts
        var c4 = DictationContext(bundleID: "x")
        c4.before = "Hallo Alex, schick mir die ACME Cloud Zahlen"; c4.windowTitle = "Gmail – Posteingang"
        c4.screenSnippet = (1...40).map { "Proj\($0)X" }.joined(separator: " · ")
        let t4 = ContextText.terms(from: c4)
        var c5 = c3; c5.secure = true
        report("Begriffe: Cursor zuerst, höchstens 18, Satzanfang kein Name, Passwortfeld leer",
               t4.first == "ACME" && t4.count == 18 && !t4.contains("Hallo Alex") && t4.contains("ACME Cloud Zahlen")
               && ContextText.terms(from: c5).isEmpty, t4.prefix(5).joined(separator: ", "))
        report("Roh-Modus nur in Terminals", ModeTable.isTerminal("com.mitchellh.ghostty") && !ModeTable.isTerminal("com.t3tools.t3code"))
        report("Browser-Domain -> Modus", ModeTable.mode(for: "com.google.Chrome", domain: "mail.google.com") == .email
               && ModeTable.mode(for: "com.google.Chrome", domain: "web.whatsapp.com") == .chat
               && ModeTable.mode(for: "com.google.Chrome", domain: nil) == .default)
    }

    /// 6 Snap-Punkte: alle im sichtbaren Bereich, nächster Anker für Ecken/Kanten/Mitte, Standard oben mittig.
    static func testHUDAnchor() {
        let size = NSSize(width: 220, height: 38)
        let screens = [NSRect(x: 0, y: 0, width: 1512, height: 944),       // MacBook, Menüleiste abgezogen
                       NSRect(x: -1920, y: 120, width: 1920, height: 1055),  // zweiter Bildschirm links, versetzt
                       NSRect(x: 0, y: 0, width: 400, height: 300)]
        var outside: [String] = []
        for vf in screens {
            for a in HUDAnchor.allCases {
                let r = NSRect(origin: a.origin(for: size, in: vf), size: size)
                if !vf.contains(r) { outside.append("\(a.rawValue)@\(Int(vf.minX))") }
                if abs((a.isTop ? vf.maxY - r.maxY : r.minY - vf.minY) - 14) > 0.5 { outside.append("\(a.rawValue) Abstand") }
            }
        }
        report("HUD-Anker: alle 6 Ursprünge im sichtbaren Bereich, 14 pt Abstand", outside.isEmpty && HUDAnchor.allCases.count == 6,
               outside.joined(separator: ", "))

        let vf = screens[0]
        func near(_ x: CGFloat, _ y: CGFloat) -> HUDAnchor {
            HUDAnchor.nearest(to: NSPoint(x: x - size.width / 2, y: y - size.height / 2), panelSize: size, in: vf)
        }
        let cases: [(CGFloat, CGFloat, HUDAnchor)] = [
            (20, vf.maxY - 10, .topLeft), (vf.maxX - 5, vf.maxY - 5, .topRight), (5, 5, .bottomLeft), (vf.maxX - 5, 5, .bottomRight),
            (vf.midX + 40, vf.maxY - 60, .topCenter), (vf.midX - 30, 30, .bottomCenter),
            (300, vf.maxY - 200, .topLeft), (vf.maxX - 260, 180, .bottomRight),
            (vf.midX, vf.midY + 30, .topCenter), (vf.midX, vf.midY - 30, .bottomCenter),
        ]
        let wrong = cases.filter { near($0.0, $0.1) != $0.2 }.map { "(\(Int($0.0)),\(Int($0.1)))→\(near($0.0, $0.1).rawValue) statt \($0.2.rawValue)" }
        let roundTrip = HUDAnchor.allCases.allSatisfy { a in
            HUDAnchor.nearest(to: a.origin(for: size, in: vf), panelSize: size, in: vf) == a
        }
        report("HUD-Anker: nächster Snap-Punkt (Ecken, Kanten, Mitte, Rundlauf)", wrong.isEmpty && roundTrip, wrong.joined(separator: "; "))

        let d = UserDefaults.standard
        let stored = d.string(forKey: "hudAnchor")
        report("HUD-Anker: Standard oben mittig", HUDAnchor.default == .topCenter
               && HUDAnchor(rawValue: "") == nil && (stored == nil || HUDAnchor(rawValue: stored!) != nil),
               "gespeichert: \(stored ?? "–")")
        // Panel-Geometrie: Pille sitzt am Anker genau 14 pt vom Rand, egal wie breit sie gerade ist
        var drift: [String] = []
        for a in HUDAnchor.allCases {
            let o = HUDController.panelOrigin(a, in: vf)
            for w in [120.0, 260.0, 480.0] {
                let pill = NSSize(width: w, height: DS.pillHeight)
                let off = HUDController.pillOffset(a, pill: pill)
                let r = NSRect(x: o.x + off.x, y: o.y + off.y, width: pill.width, height: pill.height)
                let want = NSRect(origin: a.origin(for: pill, in: vf, margin: HUDController.margin), size: pill)
                if abs(r.minX - want.minX) > 1 || abs(r.minY - want.minY) > 1 { drift.append("\(a.rawValue)/\(Int(w))") }
            }
        }
        report("HUD-Panel: Pille sitzt bei jeder Breite am Anker", drift.isEmpty, drift.joined(separator: ", "))
        let lv = HUDModel.mirror([1, 0.5, 0.2])
        report("HUD-Waveform: 18 Balken, symmetrisch, Mitte am höchsten",
               HUDModel.barCount == 18 && HUDModel.previewLevels(0.7).count == 18 && lv == lv.reversed() && lv[2] == lv.max(),
               "\(lv)")
    }

    /// 3 Bildschirme wie bei Luca: gemerkter Bildschirm gewinnt, abgesteckt/leer -> Bildschirm mit der Maus.
    static func testHUDScreens() {
        let omen = HUDScreenInfo(name: "OMEN by HP 25", frame: NSRect(x: -1920, y: 0, width: 1920, height: 1080))
        let phl = HUDScreenInfo(name: "PHL34E1C5600", frame: NSRect(x: 0, y: 0, width: 3440, height: 1440))
        let aw = HUDScreenInfo(name: "AW2521HF", frame: NSRect(x: 3440, y: 0, width: 1920, height: 1080))
        let all = [omen, phl, aw]
        let onRight = NSPoint(x: 4000, y: 500), onLeft = NSPoint(x: -900, y: 300), nowhere = NSPoint(x: 99_999, y: 99_999)
        let cases: [(String, [HUDScreenInfo], NSPoint, Int?, String)] = [
            ("PHL34E1C5600", all, onRight, 1, "gemerkt schlägt Maus"),
            ("", all, onRight, 2, "leer = Bildschirm mit Maus"),
            ("", all, onLeft, 0, "leer = Bildschirm mit Maus (links)"),
            ("DELL U2720Q", all, onLeft, 0, "abgesteckt -> Maus"),
            ("PHL34E1C5600", [omen, aw], onRight, 1, "PHL abgesteckt -> Maus rechts"),
            ("", all, nowhere, 0, "Maus außerhalb -> erster"),
            ("PHL34E1C5600", [], onRight, nil, "kein Bildschirm -> nil"),
        ]
        let wrong = cases.filter { HUDScreenInfo.resolve(pinned: $0.0, among: $0.1, mouse: $0.2) != $0.3 }.map(\.4)
        report("HUD-Bildschirm: gemerkter Bildschirm, Rückfall auf aktiven bei leer/abgesteckt (7 Fälle)", wrong.isEmpty,
               wrong.joined(separator: "; "))

        // Wurf: von der Mitte oben kurz Richtung rechte obere Ecke geschleudert -> oben rechts; ohne Wurf oben mittig
        let vf = NSRect(x: 0, y: 0, width: 1512, height: 944), size = NSSize(width: 220, height: 38)
        let start = NSPoint(x: 900, y: vf.maxY - 60)
        let samples = (0..<6).map { HUDFlick.Sample(t: Double($0) * 0.012, p: NSPoint(x: Double($0) * 30, y: 0)) }
        let v = HUDFlick.velocity(samples, releasedAt: 0.065)
        let flung = HUDAnchor.nearest(to: HUDFlick.project(start, velocity: v), panelSize: size, in: vf)
        let still = HUDAnchor.nearest(to: start, panelSize: size, in: vf)
        let rested = HUDFlick.velocity(samples, releasedAt: 0.30)   // Maus stand vor dem Loslassen
        let capped = HUDFlick.velocity([.init(t: 0, p: .zero), .init(t: 0.015, p: NSPoint(x: 900, y: 0))], releasedAt: 0.02)
        report("HUD-Wurf: Geschwindigkeit 0,08 s projiziert, Ruhe = kein Wurf, gedeckelt",
               abs(v.dx - 2_500) < 1 && flung == .topRight && still == .topCenter && rested == .zero
               && abs(hypot(capped.dx, capped.dy) - HUDFlick.maxSpeed) < 1,
               String(format: "v %.0f pt/s → %@ (ohne: %@)", v.dx, flung.rawValue, still.rawValue))

        // Pegel: wahrgenommen (dB) statt linear
        func lv(_ db: Float) -> Float { AudioCapture.perceptualLevel(rms: pow(10, db / 20)) }
        let quiet = lv(-50), room = lv(-46), leaned = (lv(-34), lv(-24)), close = lv(-10), clip = lv(0)
        report("Waveform-Pegel: −46 dB → 0, zurückgelehnt (−34…−24 dB) 35–75 %, nah −10 dB → 1",
               quiet == 0 && room < 0.001 && (0.35...0.45).contains(leaned.0) && (0.62...0.75).contains(leaned.1)
               && abs(close - 1) < 0.001 && clip == 1 && AudioCapture.perceptualLevel(rms: 0) == 0,
               String(format: "−34 dB %.2f, −24 dB %.2f, −10 dB %.2f", leaned.0, leaned.1, close))
        report("Pillen-Varianten: A 38 pt/18 Balken, B 32 pt/12, C 40 pt mit Unterlicht",
               PillStyle.sculpted.height == 38 && PillStyle.sculpted.bars == 18 && PillStyle.compact.height == 32
               && PillStyle.compact.bars == 12 && Waveform.center(HUDModel.previewLevels(0.3), 12).count == 12
               && PillStyle.ambient.height == 40 && PillStyle.ambient.underlight > 0)
    }

    /// Traces: alle Felder, kein Text, 0600; `snapped` kommt aus dem nativen TermSnapper.
    static func testTraces() {
        let t = LatencyLog.Trace(ts: 1, audio_s: LatencyLog.Trace.round1(10.4625), after_keyup_ms: 88, stt_ms: 73, polish_ms: 4,
                                 mode: "chat", raw: false, context: true, stt: "ane", streaming: false, stream_chunks: 0,
                                 stream_tail_ms: nil, mic: "RØDE PodMic USB", context_terms: 7, snapped: 2)
        let line = LatencyLog.line(t)
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        let want = ["ts", "audio_s", "after_keyup_ms", "stt_ms", "polish_ms", "mode", "raw", "context", "stt", "streaming",
                    "stream_chunks", "mic", "context_terms", "snapped"]
        let missing = want.filter { obj[$0] == nil }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-trace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("latency.jsonl")
        LatencyLog.write(line + "\n", to: f)
        LatencyLog.write(line + "\n", to: f)
        let perms = (try? FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as? Int) ?? 0
        let lines = ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n").count
        report("Traces: alle Kennzahlen, Audio auf 0,1 s, Datei 0600, angehängt", missing.isEmpty && obj["audio_s"] as? Double == 10.5
               && obj["stream_tail_ms"] == nil && perms == 0o600 && lines == 2,
               "\(missing.isEmpty ? "" : "fehlt \(missing) ")Rechte \(String(perms, radix: 8)), \(lines) Zeilen")

        let run = LocalPostprocess.run("die Superbase Migration und graph ql", terms: ["Supabase", "GraphQL"])
        report("Traces: eingerastete Begriffe zählt die native Nachbearbeitung (kein Daemon-stats mehr)",
               Set(run.snapped) == ["Supabase", "GraphQL"] && run.text.contains("Supabase") && run.text.hasSuffix("GraphQL"),
               "\(run.snapped) „\(run.text)“")
    }

    static func testDesign() {
        let idle = MenuBarIcon.image(recording: false), rec = MenuBarIcon.image(recording: true)
        report("Menüleisten-Symbol: 18 pt, Template in Ruhe, farbig bei Aufnahme",
               idle.size == NSSize(width: 18, height: 18) && idle.isTemplate && !rec.isTemplate
               && idle.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
        report("HUD-Timer erst ab 5 s, Format m:ss", HUDPill.timer(5) == "0:05" && HUDPill.timer(134) == "2:14")
    }

    static func testLocalSTT() async {
        let t = Date()
        do {
            try await LocalSTT.shared.loadPreferred()
            let tone = (0..<16_000).map { Float(sin(2 * Double.pi * 220 * Double($0) / 16_000)) * 0.1 }
            let ms = try await LocalSTT.shared.transcribe(samples: tone, gate: .off).ms
            let dir = await LocalSTT.shared.modelDir
            report("Neural-Engine-Erkennung (FluidAudio Parakeet, intern)", dir.map(SuperWisprHome.isInternal) == true,
                   "\(dir?.path ?? "?"), geladen in \(Int(Date().timeIntervalSince(t) * 1000)) ms, 1 s Audio in \(Int(ms)) ms")
        } catch { report("Neural-Engine-Erkennung (FluidAudio Parakeet v3)", false, error.localizedDescription) }
    }

    /// Echter Clip aus der v3-Messung (falls die Platte da ist): Boosting schreibt „Edge Functions“ richtig.
    static func testBoost() async {
        let norm = LocalSTT.normalizedTerms(["Supabase", " supabase", "AI", "Edge Functions"])
        report("Boosting: Begriffe bereinigt", norm == ["Edge Functions", "Supabase"], "\(norm)")
        let clips = ProcessInfo.processInfo.environment["TELL_BENCH_CLIPS"]
            ?? SelfTestRepoRoot.find()?.appendingPathComponent("bench/v3/clips").path ?? ""
        let wav = "\(clips)/d02_anna.wav"
        guard await LocalSTT.shared.isReady, let pcm = try? WavReader.read16kMono(wav) else {
            print("SKIP Boosting auf echtem Clip – Clip oder Erkennung nicht verfügbar"); return
        }
        do {
            let r = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: ["Edge Functions", "GraphQL"])
            report("Boosting: Clip d02 → „Edge Functions“", r.text.contains("Edge Functions"),
                   "\(r.text) (\(Int(r.boostMs ?? 0)) ms Boosting)")
        } catch { report("Boosting: Clip d02", false, error.localizedDescription) }
    }

    /// Tell 5.1: alles in einem Prozess. Kein Python-Kind, Lernen/Verlauf/Glossar nativ unter `<home>/data`.
    static func testNativeOnly() {
        let children = ProcessCheck.children(of: getpid())
        let python = children.filter { $0.path.lowercased().contains("python") || $0.path.contains("server.py") }
        report("Kein Python: Tell hat 0 Python-Kindprozesse (kein Daemon, kein Subprozess-Rückfall)", python.isEmpty,
               "\(children.count) Kinder, davon Python \(python.count)")

        let home = TellHome.url.standardizedFileURL.path
        report("Pfade: Verlauf, Glossar und Korrekturen liegen nativ unter <home>/data",
               DictationHistory.shared.url.path == home + "/data/history.db"
               && LocalGlossaryStore.shared.url.path == home + "/data/glossary.json"
               && LocalGlossaryStore.shared.correctionsURL.path == home + "/data/corrections.jsonl",
               DictationHistory.shared.url.path)

        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-learn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalGlossaryStore(url: dir.appendingPathComponent("glossary.json"))
        let first = store.learnCorrection(raw: "wir deployen auf fussel", polished: "Wir deployen auf Fussel.", corrected: "Wir deployen auf Vercel.")
        let second = store.learnCorrection(raw: "wir deployen auf fussel", polished: "Wir deployen auf Fussel.", corrected: "Wir deployen auf Vercel.")
        let strong = store.learnCorrection(raw: "wir trainieren mit at las", polished: "Wir trainieren mit at las.", corrected: "Wir trainieren mit ATLAS.")
        let cmode = (try? FileManager.default.attributesOfItem(atPath: store.correctionsURL.path)[.posixPermissions] as? NSNumber)?.intValue
        let g = store.load()
        report("Selbstlernen nativ: ähnlich klingend → Begriff, beim 2. Mal Alias; markenförmig sofort Alias; corrections.jsonl 0600",
               first.first?.aliasSet == false && second.first?.aliasSet == true && g.aliases["fussel"] == "Vercel"
               && strong.first?.aliasSet == true && g.aliases["at las"] == "ATLAS" && g.terms.contains("Vercel")
               && cmode == 0o600, "\(g.aliases) mode \(String(cmode ?? 0, radix: 8))")

        let flips: [(String, String)] = [
            ("Cloud Code und Cloud Opus testen", "Claude Code und Claude Opus testen"),
            ("Mein Cloud-Abo ist fast am Limit.", "Mein Claude-Abo ist fast am Limit."),
            ("Leg das einfach ins Sport.", "Leg das einfach ins Board."),
            ("Im HYROX-Kurs brauchen wir noch zwei Cadillacs.", "Im HYROX-Kurs brauchen wir noch zwei Kettlebells."),
        ]
        let keeps = ["Die Dateien liegen in der Cloud als Backup.", "Wir gehen heute Abend zum Sport.", "Alle Trainer sind an Bord.",
                     "Er fährt einen alten Cadillac in der Garage.", "Weil es in der Google Cloud liegt.", "Open https://cloud.google.com/docs"]
        let badFlip = flips.filter { LocalPostprocess.process($0.0) != $0.1 }.map(\.0)
        let falsePos = keeps.filter { LocalPostprocess.process($0) != $0 }
        report("Kontext nativ: Claude/Cloud, Board/Sport, Kettlebell/Cadillac – 4 Treffer, 0 falsch Positive",
               badFlip.isEmpty && falsePos.isEmpty, (badFlip + falsePos).joined(separator: " · "))

        let stretched = ["Let's gooo!", "Jaaa, das war stark.", "Neeein, nicht schon wieder."]
        let lost = stretched.filter { LocalPostprocess.process($0, terms: ["Go", "GitHub", "Gemma 4"]) != $0 }
        report("Gedehnte Vokale bleiben („Let's gooo!“), auch mit Glossar", lost.isEmpty, lost.joined(separator: " · "))

        let terms = ["Gemma 4", "FIELD-Notes", "TrailMap", "ATLAS", "Stripe", "Supabase", "North Star Studio", "Vercel", "GitHub", "Claude Code"]
            + (0..<68).map { "Begriff\($0)" }
        let aliases = Dictionary(uniqueKeysWithValues: (0..<51).map { ("alias \($0)", "Ziel\($0)") })
        let text = "Also ich möchte, dass wir die Superbase Migration heute noch fertig machen, und danach schauen wir uns an, wie "
            + "Magic Line die Termine liefert, damit das Team morgen früh direkt weiterarbeiten kann. Frag mal Cloud Code dazu."
        _ = LocalPostprocess.process(text, terms: terms, aliases: aliases)
        let ms = (0..<41).map { _ -> Double in
            let t = DispatchTime.now().uptimeNanoseconds
            _ = LocalPostprocess.process(text, terms: terms, aliases: aliases)
            return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        }.sorted()
        report("Tempo nativ: Nachbearbeitung eines typischen Diktats (78 Begriffe, 51 Aliase) Median < 1 ms",
               ms[20] < 1.0, String(format: "Median %.3f ms, max %.3f ms", ms[20], ms[40]))
    }

    static func testModes() {
        let cases: [(String?, Mode)] = [
            ("net.whatsapp.WhatsApp", .chat), ("desktop.WhatsApp", .chat), ("ru.keepcoder.Telegram", .chat),
            ("com.apple.MobileSMS", .chat), ("com.tinyspeck.slackmacgap", .chat),
            ("com.apple.mail", .email), ("com.microsoft.Outlook", .email), ("com.superhuman.electron", .email),
            ("com.todesktop.230313mzl4w4u92", .code), ("com.mitchellh.ghostty", .code), ("com.apple.dt.Xcode", .code),
            ("com.t3tools.t3code", .code), ("com.example.My-T3-Code-Fork", .code), ("com.foo.t3code.nightly", .code),
            ("md.obsidian", .notes), ("com.apple.Notes", .notes), ("notion.id", .notes),
            ("com.apple.Safari", .default), (nil, .default),
        ]
        let bad = cases.filter { ModeTable.mode(for: $0.0) != $0.1 }.map { "\($0.0 ?? "nil")" }
        report("Modus-Tabelle (\(cases.count) IDs)", bad.isEmpty, bad.joined(separator: ", "))
    }

    static func testWav() {
        let n = 16_000
        let samples = (0..<n).map { Int16(12_000 * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("superwispr-selftest.wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try WavWriter.write(samples: samples, to: url)
            let data = try Data(contentsOf: url)
            let h = WavWriter.readHeader(data)
            let ok = h == .init(channels: 1, sampleRate: 16_000, bitsPerSample: 16, dataBytes: 32_000, format: 1) && data.count == 44 + 32_000
            report("WAV-Writer (1 s, 16 kHz mono Int16)", ok, "\(data.count) Bytes, Header \(String(describing: h))")
        } catch { report("WAV-Writer", false, "\(error)") }
    }

    static func testClipboard() {
        let pb = NSPasteboard(name: NSPasteboard.Name("de.lucaschweigmann.superwispr.selftest"))
        let custom = NSPasteboard.PasteboardType("de.lucaschweigmann.superwispr.custom")
        let payload = Data([1, 2, 3, 4, 5])
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString("Original", forType: .string)
        item.setData(payload, forType: custom)
        pb.writeObjects([item])
        let snap = PasteboardSnapshot(pb)
        let ours = Paster.write("Poliert", to: pb, transient: true)
        let wrote = pb.string(forType: .string) == "Poliert" && pb.changeCount == ours
        snap.restore(to: pb)
        let restored = pb.string(forType: .string) == "Original" && pb.data(forType: custom) == payload
        report("Zwischenablage speichern → schreiben → wiederherstellen", wrote && restored, "write=\(wrote) restore=\(restored)")
        pb.releaseGlobally()
    }

    static func testStateMachine() {
        typealias M = HotkeyStateMachine
        func run(_ inputs: [M.Input]) -> [M.Output] {
            var m = M(); return inputs.compactMap { m.process($0) }
        }
        let hold = run([.down(0), .up(1.0)])
        report("Hotkey: Halten → start, stop", hold == [.start, .stop], "\(hold)")
        let short = run([.down(0), .up(0.1)])
        report("Hotkey: kurzer Tipp (<200 ms) ignoriert", short == [.start, .discard], "\(short)")
        let dbl = run([.down(0), .up(0.1), .down(0.25), .up(0.35), .down(3.0), .up(3.1)])
        report("Hotkey: Doppeltipp sperrt, Einzeltipp stoppt", dbl == [.start, .discard, .start, .lock, .stop], "\(dbl)")
        let slow = run([.down(0), .up(0.1), .down(1.0), .up(1.1)])
        report("Hotkey: zwei Tipps ausserhalb Fenster = kein Lock", slow == [.start, .discard, .start, .discard], "\(slow)")
        let escHold = run([.down(0), .escape(0.5), .up(0.8)])
        report("Hotkey: Esc bricht Halten ab", escHold == [.start, .cancel], "\(escHold)")
        let escLock = run([.down(0), .up(0.1), .down(0.2), .up(0.3), .escape(2), .down(3), .up(3.1)])
        report("Hotkey: Esc bricht Lock ab, danach neu startbar", escLock == [.start, .discard, .start, .lock, .cancel, .start, .discard], "\(escLock)")
        let other = run([.down(0), .otherKey(0.2), .up(0.4)])
        report("Hotkey: Fremdtaste kurz nach Druck bricht ab", other == [.start, .cancel], "\(other)")
        let holdLong = run([.down(0), .otherKey(2.0), .up(3)])
        report("Hotkey: Fremdtaste nach langem Halten wird ignoriert", holdLong == [.start, .stop], "\(holdLong)")
    }

    static func testDiff() {
        let d = WordDiff.compute("hallo gmmer vier ist da", "Hallo, Gemma 4 ist da.")
        let leftChanged = d.left.filter(\.changed).map(\.word)
        let rightChanged = d.right.filter(\.changed).map(\.word)
        report("Wort-Diff", leftChanged == ["gmmer", "vier"] && rightChanged == ["Gemma", "4"], "\(leftChanged) / \(rightChanged)")
    }

}
