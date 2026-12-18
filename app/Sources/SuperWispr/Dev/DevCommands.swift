#if DEBUG || TELL_DEV
import AppKit
import TellMCP

@MainActor
enum DevCommands {
    static func run(_ args: [String]) {
        if Bundle.main.object(forInfoDictionaryKey: "TellAppShotStage") != nil || args.contains("--appshot-stage") {
            MainActor.assumeIsolated { AppShotStage.run() }
        } else if let i = args.firstIndex(of: "--cli-listen") {
            // Selftest-Beweis für den Live-Reload der CLI (nur mit TELL_DEFAULTS_SUITE, nie gegen echte Einstellungen)
            let seconds = i + 1 < args.count ? Double(args[i + 1]) ?? 10 : 10
            let expected = i + 2 < args.count ? Int(args[i + 2]) ?? 1 : 1
            exit(MainActor.assumeIsolated { TellCLIBridge.listenProbe(seconds: seconds, expected: expected) })
        } else if let i = args.firstIndex(of: "--webhook-e2e-probe") {
            // Echter Webhook-Lauf gegen einen Loopback-Empfänger (app/scripts/webhook-e2e.sh): nur mit isoliertem SUPERWISPR_HOME
            guard i + 1 < args.count else {
                print("Nutzung: SUPERWISPR_HOME=<leer> TELL_WEBHOOK_SECRET_FILE=<datei> --webhook-e2e-probe http://127.0.0.1:<port>"); exit(2)
            }
            Task { @MainActor in exit(await WebhookE2EProbe.run(base: args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--settings-proof") {
            guard i + 2 < args.count else { print("Nutzung: --settings-proof <on|off|read> <out.json>"); exit(2) }
            exit(MainActor.assumeIsolated { SettingsProof.run(args[i + 1], to: URL(fileURLWithPath: args[i + 2])) })
        } else if args.contains("--mcp") {
            // dieselbe Funktion wie das Programm `tell-mcp`, für Tests mit dem App-Binary
            Task { await MCPLauncher.run([]); exit(0) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--appshot-bench") {
            guard i + 1 < args.count else { print("Nutzung: SUPERWISPR_HOME=<leer> --appshot-bench <ordner>"); exit(2) }
            Task { @MainActor in exit(await AppShotBench.run(dir: args[i + 1])) }
            RunLoop.main.run()
        } else if let i = args.firstIndex(of: "--appshot-demo") {
            guard i + 2 < args.count else { print("Nutzung: --appshot-demo <drehbuch.json> <ordner>"); exit(2) }
            Task { @MainActor in exit(await AppShotDemo.run(script: args[i + 1], out: args[i + 2])) }
            RunLoop.main.run()
        } else if let i = args.firstIndex(of: "--render-webhooks") {
            guard i + 1 < args.count else { print("Nutzung: --render-webhooks <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { SettingsRenderer.runWebhooks(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--first-run-probe") {
            guard i + 1 < args.count else { print("Nutzung: SUPERWISPR_HOME=<leer> --first-run-probe <16k.wav>"); exit(2) }
            Task { @MainActor in exit(await FirstRunProbe.run(wav: args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--render-clips") {
            guard i + 1 < args.count else { print("Nutzung: --render-clips <ordner>"); exit(2) }
            let dir = args[i + 1]
            // erst async vorbereiten, dann synchron rendern: SwiftUI-`.task` läuft nur bei freier Main-Queue
            var prepared: ClipsRenderer.Prepared?
            var failed = false
            Task { @MainActor in
                prepared = await ClipsRenderer.prepare()
                failed = prepared == nil
            }
            while prepared == nil && !failed { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
            guard let prepared else { exit(1) }
            exit(MainActor.assumeIsolated { ClipsRenderer.render(dir: dir, prepared) })
        } else if let i = args.firstIndex(of: "--render-public") {
            guard i + 1 < args.count else { print("Nutzung: --render-public <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { PublicRenderer.run(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--e2e-bench"), i + 2 < args.count {
            Task { @MainActor in exit(await E2EBench.run(clips: args[i + 1], out: args[i + 2])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--residency-probe") {
            guard i + 1 < args.count else { print("Nutzung: --residency-probe <a.wav>"); exit(2) }
            Task { exit(await ResidencyProbe.run(args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--stt-batch") {
            guard i + 2 < args.count else {
                print("Nutzung: --stt-batch <clips.jsonl> <out.jsonl> [--model-dir <dir>] [--boost-terms <file>]"); exit(2)
            }
            Task { @MainActor in exit(await STTBatch.run(clips: args[i + 1], out: args[i + 2])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--polish-bench") {
            guard i + 1 < args.count else {
                print("Nutzung: --polish-bench <texte.jsonl> [--out <report.json>] [--limit N] [--engine fastOnly|appleIntelligence]"); exit(2)
            }
            Task { @MainActor in exit(await PolishBench.run(path: args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--idle-probe") {
            guard i + 2 < args.count, let seconds = Double(args[i + 2]) else { print("Nutzung: --idle-probe <legacy|current> <sekunden>"); exit(2) }
            let mode = args[i + 1]
            MainActor.assumeIsolated { IdleProbe.setup(mode: mode) }
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            MainActor.assumeIsolated { print("ticks \(IdleProbe.ticks)") }
            exit(0)
        } else if let i = args.firstIndex(of: "--latency-gate") {
            guard i + 1 < args.count else {
                print("Nutzung: --latency-gate <test400|ids.txt|a.wav …> [--out <prefix>] [--limit N] [--boost]"); exit(2)
            }
            let rest = Array(args[(i + 1)...])
            Task { @MainActor in exit(await LatencyGate.run(args: rest)) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--tempo-video") {
            let rest = Array(args[(i + 1)...])
            guard #available(macOS 15.0, *) else { print("ab macOS 15"); exit(2) }
            Task { @MainActor in exit(await TempoVideo.run(args: rest)) }
            NSApplication.shared.run()
        } else if let i = args.firstIndex(of: "--load-probe") {
            let rest = Array(args[(i + 1)...])
            Task { exit(await LoadProbe.run(args: rest)) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--tempo") {
            let rest = Array(args[(i + 1)...])
            Task { @MainActor in exit(await TempoProbe.run(args: rest)) }
            RunLoop.main.run()
        } else if let i = args.firstIndex(of: "--long-bench") {
            guard i + 1 < args.count else {
                print("Nutzung: --long-bench <set|ids.txt|a.wav …> [--out <prefix>] [--variants base,turbo] [--limit N] [--tail-probe]"); exit(2)
            }
            let rest = Array(args[(i + 1)...])
            Task { @MainActor in exit(await LongBench.run(args: rest)) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--stream-bench") {
            guard i + 1 < args.count else { print("Nutzung: --stream-bench <a.wav> [b.wav …]"); exit(2) }
            let paths = Array(args[(i + 1)...])
            Task { @MainActor in exit(await StreamBench.run(paths: paths)) }
            dispatchMain()
        } else if args.contains("--aside-probe") {
            // Aside-Diagnose des aktiven Tabs wie beim App-Shot: Dauer und Anzahl, Inhalte nur mit --full
            let t0 = Date()
            let d = AsideBridge.captureActiveTab(timeout: 1.5)
            print(String(format: "Aside: %@ in %.0f ms, CLI: %@", d == nil ? "keine Diagnose" : "gelesen", Date().timeIntervalSince(t0) * 1000,
                         AsideBridge.cliPath() ?? "nicht gefunden"))
            if let d {
                print("Tab-URL: \(d.pageURL == nil ? "–" : "ja"), Console \(d.consoleErrors.count), Netzwerk \(d.networkErrors.count), Alerts \(d.alertBanners.count)")
                if args.contains("--full") { print(d.compactSummary ?? "(keine Fehler)"); print(d.markdownSection ?? "") }
            }
            exit(d == nil ? 1 : 0)
        } else if args.contains("--context-probe") {
            // Kontext des vorderen Fensters nur lesen (kein Klick, keine Taste): Dauer und Umfang, keine Inhalte
            MainActor.assumeIsolated {
                let front = FrontApp.current()
                var runs: [Double] = []
                var last = DictationContext()
                for _ in 0..<5 {
                    let t = Date()
                    last = ContextCapture.captureWithElement(app: front).0
                    runs.append(Date().timeIntervalSince(t) * 1000)
                }
                print("App: \(front?.bundleID ?? "?"), Bedienungshilfen: \(AXIsProcessTrusted() ? "ja" : "nein"), secure: \(last.secure)")
                print(String(format: "Kontext gesamt ms: erster %.1f, danach %@", runs[0], runs.dropFirst().map { String(format: "%.1f", $0) }.joined(separator: " / ")))
                print("Fenstertitel: \(last.windowTitle.map { "\($0.count) Zeichen" } ?? "–"), Bildschirmtext: \(last.screenSnippet.map { "\($0.count) Zeichen" } ?? "–"), Begriffe: \(ContextText.terms(from: last).count)")
            }
            exit(0)
        } else if let i = args.firstIndex(of: "--mic-latency") {
            guard i + 1 < args.count else { print("Nutzung: --mic-latency <out.json>"); exit(2) }
            Task { @MainActor in exit(await MicLatency.run(out: args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--click-probe") {
            guard i + 1 < args.count else { print("Nutzung: SUPERWISPR_HOME=<leer> --click-probe <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { ClickProbe.run(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--render-settings") {
            guard i + 1 < args.count else { print("Nutzung: --render-settings <out.png>"); exit(2) }
            exit(MainActor.assumeIsolated { SettingsRenderer.run(outPath: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--render-settings-window") {
            guard i + 1 < args.count else { print("Nutzung: --render-settings-window <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { SettingsRenderer.runSettingsWindow(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--render-onboarding") {
            guard i + 1 < args.count else { print("Nutzung: --render-onboarding <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { OnboardingRenderer.run(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--render-earned-invite") {
            guard i + 1 < args.count else { print("Nutzung: --render-earned-invite <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { SettingsRenderer.runEarnedInvite(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--meeting-video-e2e-probe") {
            guard i + 1 < args.count else { print("Nutzung: --meeting-video-e2e-probe <ausgabeordner>"); exit(2) }
            Task { @MainActor in exit(await MeetingVideoE2EProbe.run(outDir: args[i + 1])) }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--render-meetings") {
            guard i + 1 < args.count else { print("Nutzung: --render-meetings <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { MeetingsRenderer.run(dir: args[i + 1]) })
        } else if args.contains("--list-inputs") {
            // Eingabegeräte, die CoreAudio sieht, und welches SuperWispr nehmen würde (öffnet kein Mikrofon)
            let def = AudioDevices.systemDefaultInput()
            for d in AudioDevices.inputs() {
                print("\(d.id == def?.id ? "*" : " ") \(d.name)\(d.bluetooth ? " (Bluetooth)" : "") – UID \(d.uid)")
            }
            let c = AudioDevices.current()
            print("Gewählt: \(AudioDevices.preferredUID ?? "Systemstandard") → benutzt: \(c.device?.name ?? "-")\(c.fellBack ? " (Rückfall)" : "")")
            exit(0)
        } else if let i = args.firstIndex(of: "--render-variants") {
            guard i + 1 < args.count else { print("Nutzung: --render-variants <ordner>"); exit(2) }
            exit(MainActor.assumeIsolated { VariantsRenderer.run(dir: args[i + 1]) })
        } else if let i = args.firstIndex(of: "--render-t3-hud") {
            guard i + 1 < args.count else { print("Nutzung: --render-t3-hud <out.png>"); exit(2) }
            _ = NSApplication.shared
            exit(HUDRenderer.runT3(outPath: args[i + 1]))
        } else if args.contains("--t3-probe") {
            // Nur lesen: offene T3-Chats + Dauer, Bildschirmaufnahme-Freigabe dieses Prozesses (kein Dialog, kein Senden)
            let t0 = Date()
            let r = T3Bridge.openThreads()
            let ms = Date().timeIntervalSince(t0) * 1000
            switch r {
            case .success(let list):
                print(String(format: "T3-Chats: %d in %.1f ms", list.count, ms))
                for (n, t) in list.enumerated() { print("  \(n). \(t.title)  [Chip: \(t.shortTitle)]") }
            case .failure(let e): print("T3-Chats: \(e.description)")
            }
            print("Bildschirmaufnahme erlaubt: \(CGPreflightScreenCaptureAccess() ? "ja" : "nein")")
            print("t3-CLI: \(T3Bridge.cliPath() ?? "nicht gefunden")")
            if args.contains("--shot") {
                // ein echtes Bildschirmfoto des aktiven Bildschirms: Dauer + Pixelmaße, Datei wird sofort gelöscht
                Task { @MainActor in
                    let rect = T3Bridge.activeDisplayRect()
                    let t0 = Date()
                    let r = await AppShotPhoto.take(.init(window: nil, display: rect), excluded: Settings.shared.excludedApps)
                    let ms = Date().timeIntervalSince(t0) * 1000
                    if case .success(let p) = r {
                        print(String(format: "Bildschirmfoto: %d×%d px in %.0f ms (Bildschirm %@)", p.image.width, p.image.height, ms,
                                     rect.map { "\(Int($0.width))×\(Int($0.height)) pt" } ?? "?"))
                    } else { print("Bildschirmfoto: \(r)") }
                    exit(0)
                }
                dispatchMain()
            }
            exit(0)
        } else if let i = args.firstIndex(of: "--render-killer") {
            // Audio-Wahrheit, Snippets, Chamäleon, Rettung: Pillen hell/dunkel + Wörterbuch mit Snippets (Vorschau-Export)
            guard i + 1 < args.count else { print("Nutzung: --render-killer <ordner>"); exit(2) }
            _ = NSApplication.shared
            let dir = URL(fileURLWithPath: args[i + 1])
            exit(MainActor.assumeIsolated {
                let pills = HUDRenderer.runKiller(dir: dir)
                let tall = CGSize(width: MainWindowController.size.width, height: 940)
                let dict = SettingsRenderer.render([
                    .init(name: "dictionary-snippets-light", section: .dictionary, size: SettingsRenderer.windowSize, dark: false),
                    .init(name: "dictionary-snippets-dark", section: .dictionary, size: SettingsRenderer.windowSize, dark: true),
                    .init(name: "dictionary-snippets-full-light", section: .dictionary, size: tall, dark: false),
                    .init(name: "dictionary-snippets-full-dark", section: .dictionary, size: tall, dark: true),
                ], into: dir)
                return pills && dict ? 0 : 1
            })
        } else if let i = args.firstIndex(of: "--render-mark-motion") {
            guard i + 1 < args.count else { exit(2) }
            exit(HUDRenderer.markMotion(in: URL(fileURLWithPath: args[i + 1])))
        } else if let i = args.firstIndex(of: "--render-hud") {
            guard i + 1 < args.count else { print("Nutzung: --render-hud <out.png>"); exit(2) }
            _ = NSApplication.shared
            exit(HUDRenderer.run(outPath: args[i + 1]))
        }
    }
}
#endif
