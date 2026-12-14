#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellCore

/// `--first-run-probe <16k.wav>`: der Weg eines externen Testers, headless – leeres `SUPERWISPR_HOME`, einmaliger
/// Modell-Download, Erkennung auf der Neural Engine, native Pipeline in Swift. Eingefügt wird nichts.
@MainActor
enum FirstRunProbe {
    static func run(wav: String) async -> Int32 {
        guard let env = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"], !env.isEmpty else {
            print("Abbruch: SUPERWISPR_HOME auf einen leeren Testordner setzen (nie das echte Verzeichnis)"); return 2
        }
        guard let samples = try? WavReader.read16kMono(wav), !samples.isEmpty else { print("Abbruch: WAV nicht lesbar"); return 2 }
        let started = Date()
        print("Home: \(SuperWisprHome.url.path)")
        print("Vorhandene Modelle: \(SuperWisprHome.asrModelCandidates.count) · T3: \(T3Bridge.isT3Installed)")
        // wie die App: Erkennung nach den Einstellungen (Tests: eigene Suite, dieselbe wie `tell config set`)
        await LocalSTT.shared.useSettings(CohereConfig.headlessDefaults())
        let steps = ProbeSteps()
        do {
            try await LocalSTT.shared.loadOrDownload(onProgress: { steps.add($0) })
        } catch { print("FAIL Modell: \(error.localizedDescription)"); return 1 }
        print(String(format: "Modell bereit nach %.1f s, %d Fortschrittsmeldungen, zuletzt %.2f",
                     Date().timeIntervalSince(started), steps.count, steps.last))
        print("Modell: \(await LocalSTT.shared.describe())")
        let config = await LocalSTT.shared.config
        let t0 = Date()
        let backend = await LocalSTT.shared.prepareEngine()
        let reason = await LocalSTT.shared.cohereFallback
        print("Erkennung: \(backend?.statusName ?? LocalSTT.parakeetName) (Wahl \(config.engine.rawValue), \(config.mode.rawValue), "
              + "Sprache \(config.language.rawValue)\(reason.map { ", Rückfall: \($0)" } ?? ""))"
              + (backend == nil ? "" : String(format: ", geladen in %.1f s", Date().timeIntervalSince(t0))))

        let dir = SuperWisprHome.url.appendingPathComponent("probe", isDirectory: true)
        var pasted: [String] = []
        let heard = ProbeOutput()
        var pipeline = DictationPipeline(
            local: { pcm, terms in
                let o = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms)
                heard.set(o)
                return o
            },
            paste: { text in pasted.append(text); return .pasted },
            sendReturn: {})
        pipeline.glossary = LocalPostprocess.loadGlossary()
        pipeline.store = DictationStore(url: dir.appendingPathComponent("dictations.jsonl"))
        let req = DictationRequest(mode: .default, app: "probe", ctx: DictationContext(bundleID: "probe"), terms: [],
                                   rawMode: true, rewrite: false, boostTerms: [], sendEnter: false)
        let out = await pipeline.run(samples: samples, req)
        if let o = heard.value {
            print(String(format: "Roh (%@, %.0f ms, %.1f s Audio): %@", o.engine, o.ms, Double(samples.count) / 16_000, o.text))
            let words = zip(o.pieces, o.tokens).prefix(6).map { String(format: "%@ %.2f–%.2f", $0.0.trimmingCharacters(in: .whitespaces), $0.1.start, $0.1.end) }
            print("Wortzeiten: \(o.tokens.count)\(words.isEmpty ? "" : ", " + words.joined(separator: " | "))")
        }
        print("Erkannt: \(pasted.first ?? "–") (\(Int(out.sttMs)) ms Erkennung, \(String(format: "%.2f", out.polishMs ?? -1)) ms nativ)")
        let ok = pasted.count == 1 && !pasted[0].isEmpty && out.hudMessage == nil
        print("Warnung: \(out.hudMessage ?? "keine")")
        print(ok ? "ERGEBNIS: OK" : "ERGEBNIS: FAIL")
        return ok ? 0 : 1
    }
}

private final class ProbeOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var output: LocalSTT.Output?
    var value: LocalSTT.Output? { lock.withLock { output } }
    func set(_ o: LocalSTT.Output) { lock.withLock { output = o } }
}

private final class ProbeSteps: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    private(set) var last = 0.0
    private var printed = -1
    func add(_ v: Double) {
        lock.withLock {
            count += 1; last = v
            let tenth = Int(v * 10)
            if tenth > printed { printed = tenth; print("  Download \(Int(v * 100)) %"); fflush(stdout) }
        }
    }
}

/// `--render-public <ordner>`: Oberfläche eines externen Testers offscreen (Standalone, ohne T3 Code), hell und dunkel,
/// in doppelter Auflösung. Kein Fenster wird gezeigt (alles bei −20 000 pt gezeichnet).
@MainActor
enum PublicRenderer {
    private static func state() -> AppState {
        let s = SettingsRenderer.sampleState()
        s.previewT3Installed = false
        s.updater = AppUpdater(previewAvailable: true)   // öffentlicher Build: Update-Zeile sichtbar
        return s
    }

    /// Dateiname je Bereich (Vorschau-Export)
    static func fileName(_ s: MainSection) -> String {
        switch s {
        case .history: return "history"
        case .meetings: return "meetings"
        case .videos: return "videos"
        case .words: return "dictionary"
        }
    }

    /// Dateiname je Einstellungs-Reiter (Vorschau-Export)
    static func fileName(_ t: SettingsTab) -> String {
        switch t {
        case .general: return "settings-general"
        case .dictation: return "settings-dictation"
        case .capture: return "settings-capture"
        case .agents: return "settings-agents"
        case .advanced: return "settings-advanced"
        }
    }

    static func run(dir path: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        func save(_ name: String, _ data: Data?) {
            let url = dir.appendingPathComponent("\(name).png")
            let done = data.map { (try? $0.write(to: url)) != nil } ?? false
            print("\(done ? "OK" : "FEHLER") \(url.path)")
            ok = ok && done
        }
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            // 1) Onboarding: Schritt 2 (Rechte, Modell bereitet sich vor) und Schritt 3 (Live-Diktat mit Bestätigung)
            let shots = OnboardingRenderer.shots()
            if let perms = shots.first(where: { $0.step == .permissions && !$0.accessibility }) {
                save("onboarding-download-\(mode)", OnboardingRenderer.snapshot(perms, dark: dark))
            }
            if let live = shots.first(where: { $0.step == .key }) {
                save("onboarding-live-test-\(mode)", OnboardingRenderer.snapshot(live, dark: dark))
            }
            // 3) Jeder Sidebar-Bereich in Fenstergröße (passt in einen Viewport)
            for section in MainSection.allCases {
                let s = state()
                s.section = section
                save("\(fileName(section))-\(mode)", SettingsRenderer.snapshotWindow(state: s, size: SettingsRenderer.windowSize, dark: dark))
            }
            // 3b) Jeder Reiter des Einstellungsfensters (⌘,)
            for tab in SettingsTab.allCases {
                let s = state()
                s.settingsTab = tab
                save("\(fileName(tab))-\(mode)", SettingsRenderer.snapshotSettingsWindow(state: s, dark: dark))
            }
        }
        // 4) Wörter während des einmaligen Zusatzmodell-Downloads (Fläche bleibt ruhig, Fortschritt nur im …-Menü)
        let boosting = state()
        boosting.section = .words
        boosting.ctcDownloadProgress = 0.63
        save("dictionary-download-light", SettingsRenderer.snapshotWindow(state: boosting, size: SettingsRenderer.windowSize, dark: false))
        // 5) App-Shot-Pille mit der Tasten-Legende der ersten drei App-Shots
        let hud = HUDRenderer.runAppShot(to: dir.appendingPathComponent("hud-tell4-appshot.png"))
        ok = ok && hud
        return ok ? 0 : 1
    }
}
#endif
