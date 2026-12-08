import CoreGraphics
import Foundation
import TellCore

/// Prüfungen zu den Review-Punkten (eigene Events, Einfügeziel, Reihenfolge, Grenzen, Token, Modellwahl …).
/// Alles headless: Events werden nur gebaut, nie gesendet; Mikrofon und Modelle sind Attrappen.
@MainActor final class LogBox { var items: [String] = [] }

@MainActor
enum ReviewSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "hallo welt", ms: 5) }

        // 1a) eigene ⌘V/Return sind markiert und werden vom Tap durchgelassen, fremde nicht
        do {
            let own = Paster.returnEvents() + Paster.commandVEvents()
            let foreign = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
            let cmdOK = Paster.commandVEvents().allSatisfy { $0.flags.contains(.maskCommand) }
            report("Eigene Events: Return/⌘V markiert (eventSourceUserData), fremdes Return nicht",
                   own.count == 4 && own.allSatisfy(Paster.isOwn) && foreign.map(Paster.isOwn) == false && cmdOK,
                   "\(own.count) eigene, fremd=\(foreign.map(Paster.isOwn).map(String.init(describing:)) ?? "nil")")
        }
        // 1b) andere App vorne (Multi-Monitor-Workflow): immer am aktuellen Cursor einfügen (inkl. Enter),
        // aber alten Cursor-Kontext (midSentence) der Start-App nicht mehr anwenden
        do {
            let r = PipelineSelfTest.Rig()
            let capAne: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "Hallo Welt.", ms: 5) }
            var p = r.pipeline(local: capAne)
            p.frontApp = { "com.t3tools.t3code" }
            var req = r.req("com.apple.Safari", raw: true, enter: true)
            req.ctx.before = "mitten im Satz"
            let out = await p.run(samples: samples, req)
            report("Einfügeziel: App gewechselt → trotzdem am aktuellen Cursor eingefügt (+ Enter, ohne alten Satzkontext)",
                   out.kind == .pasted(.pasted) && out.sent && out.appSwitched && r.pasted == ["Hallo Welt."] && r.enters == 1
                   && r.store.last()?.app == "com.t3tools.t3code",
                   "\(out.kind) pasted=\(r.pasted) enters=\(r.enters) app=\(r.store.last()?.app ?? "-")")

            // App gewechselt IN ein Passwortfeld → weiterhin blockiert
            let rSec = PipelineSelfTest.Rig()
            var pSec = rSec.pipeline(local: ane)
            pSec.frontApp = { "com.1password.1password" }
            pSec.secureNow = { true }
            let outSec = await pSec.run(samples: samples, rSec.req("com.apple.Safari", raw: true, enter: true))
            report("Einfügeziel: Wechsel in Passwortfeld → weiterhin blockiert, kein Enter",
                   outSec.kind == .rescued(.secureField) && rSec.pasted.isEmpty && rSec.enters == 0, "\(outSec.kind)")

            var p2 = r.pipeline(local: ane)
            p2.frontApp = { "com.apple.Notes" }
            let same = await p2.run(samples: samples, r.req("com.apple.Notes", raw: true))
            report("Einfügeziel: gleiche App → eingefügt", same.kind == .pasted(.pasted) && !same.appSwitched && r.pasted.last == "hallo welt", "\(same.kind)")
        }
        // 1c) Reihenfolge: ein späteres kurzes Diktat überholt kein früheres langes
        do {
            let q = SerialQueue()
            let log = LogBox()
            let a = Task { @MainActor in
                await q.run { log.items.append("A start"); try? await Task.sleep(for: .milliseconds(300)); log.items.append("A fertig") }
            }
            try? await Task.sleep(for: .milliseconds(20))
            let b = Task { @MainActor in await q.run { log.items.append("B start"); log.items.append("B fertig") } }
            await a.value; await b.value
            report("Reihenfolge: Diktate werden nacheinander fertig (kurzes wartet auf langes)",
                   log.items == ["A start", "A fertig", "B start", "B fertig"], log.items.joined(separator: ", "))
        }
        // 2) Passwortfeld/Secure Input erst beim Einfügen aktiv: nie einfügen
        do {
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            p.secureNow = { true }
            let out = await p.run(samples: samples, r.req("com.apple.Safari", raw: true, enter: true))
            report("Passwortfeld beim Einfügen (Secure Input) → nicht eingefügt, kein Enter, nichts gespeichert",
                   out.kind == .rescued(.secureField) && r.pasted.isEmpty && r.enters == 0 && r.store.all().isEmpty && out.privacy == .secure, "\(out.kind)")
        }
        // 4) Modellwahl: nur vollständige Ordner zählen
        do {
            let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-models-\(UUID().uuidString)")
            let partial = base.appendingPathComponent("parakeet-ultra"), full = base.appendingPathComponent("parakeet-tdt-0.6b-v3")
            for d in [partial, full] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
            try? FileManager.default.createDirectory(at: partial.appendingPathComponent("Encoder.mlmodelc"), withIntermediateDirectories: true)
            for f in LocalSTT.requiredFiles {
                FileManager.default.createFile(atPath: full.appendingPathComponent(f).path, contents: Data())
            }
            defer { try? FileManager.default.removeItem(at: base) }
            let picked = SuperWisprHome.completeModelDirs([partial, full])
            report("Modellwahl: Ordner nur mit Encoder wird übersprungen", picked == [full], picked.map(\.lastPathComponent).joined())
        }
        // 5) Grenzen: 25 min, knapper Platz
        do {
            let gb: Int64 = 1 << 30
            let ok = RecordingLimits.stopReason(elapsed: 24 * 60, freeBytes: 10 * gb) == nil
                && RecordingLimits.stopReason(elapsed: 25 * 60, freeBytes: 10 * gb) == "25 min erreicht"
                && RecordingLimits.stopReason(elapsed: 60, freeBytes: 100 << 20) == "Platte fast voll"
                && RecordingLimits.freeBytes() > 0
            report("Grenzen: Stopp bei 25 min oder < 500 MB frei", ok, "frei jetzt \(RecordingLimits.freeBytes() / gb) GB")
        }
        // 6) begin() mit Vorpuffer, aber Engine inzwischen abgebaut: wird neu gebaut
        do {
            let cap = AudioCapture()
            var builds = 0
            cap.buildOverride = { builds += 1 }
            cap.simulateRunning = true
            var ph = 0.0
            for _ in 0..<10 { cap.ingest(CaptureSelfTest.buffer(rate: 16_000, channels: 1, frames: 1_600, phase: &ph)) }
            let pre = (try? cap.begin(spool: nil, usePreRoll: true, startEngine: true)) ?? -1
            _ = cap.cancel()
            report("Vorpuffer: Engine nach begin() garantiert an (abgebaute wird neu gebaut)", pre == 4800 && builds == 1,
                   "Vorpuffer \(pre) Samples, Neuaufbau \(builds)×")
        }
        // 7) Neural Engine hängt: Frist, dann Abbruch (Aufnahme gesichert, kein zweiter Prozess)
        do {
            let r = PipelineSelfTest.Rig()
            let hang: DictationPipeline.LocalTranscribe = { _, _ in
                try await Task.sleep(for: .seconds(3)); return LocalSTT.Output(text: "zu spät", ms: 3000)
            }
            var p = r.pipeline(local: hang)
            p.localBudget = { _ in 0.15 }
            let t = Date()
            let out = await p.run(samples: samples, r.req("x", raw: true))
            let waited = Date().timeIntervalSince(t)
            report("Neural Engine hängt → nach Frist abgebrochen, Aufnahme gesichert", r.pasted.isEmpty && r.audioKept
                   && out.kind == .sttFailed(LocalSTT.STTError.timedOut.localizedDescription) && waited < 2
                   && DictationPipeline.localDeadline(audioSeconds: 1500) == 395,
                   "nach \(Int(waited * 1000)) ms, Frist 25 min = \(Int(DictationPipeline.localDeadline(audioSeconds: 1500))) s")
        }
        // 8) Belegung ändern während der Aufnahme: greift erst danach, Esc/Toggle bleiben intakt
        do {
            var c = TriggerConfig()
            c.primary = DictationBinding(trigger: .key(keyCode: 10, modifiers: 0), mode: .toggle)
            var e = TriggerEngine(config: c)
            _ = e.handle(.keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 0)); _ = e.handle(.keyUp(keyCode: 10, flags: 0, t: 0.1))
            var c2 = c; c2.enterSends = false
            e.setConfig(c2)
            let pendingWhileRec = e.pendingConfig != nil && e.isRecording && e.config.enterSends
            let esc = e.handle(.keyDown(keyCode: 53, flags: 0, isRepeat: false, t: 1))
            let applied = e.pendingConfig == nil && !e.config.enterSends
            // Toggle-Stopp nach Änderung: ein Druck reicht
            var e2 = TriggerEngine(config: c)
            _ = e2.handle(.keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 0)); _ = e2.handle(.keyUp(keyCode: 10, flags: 0, t: 0.1))
            e2.setConfig(c2)
            let stop = e2.handle(.keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 2))
            report("Einstellung während der Aufnahme: greift danach, Esc und Toggle-Stopp gehen weiter",
                   pendingWhileRec && esc.swallow && esc.actions == [.cancel] && applied && stop.actions == [.stop(send: false)],
                   "Esc \(esc.actions), Toggle \(stop.actions)")
        }
        // 9) Verlauf: bestehende history.db (Schema von Tell ≤ 5.0) wird weitergeführt, IDs laufen weiter, Datei 0600
        do {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-hist-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("history.db")
            let a = DictationHistory(url: url).record(app: "com.apple.Notes", mode: "notes", raw: "ähm hallo", text: "Hallo", sttMs: 40, polishMs: 0.2)
            let h2 = DictationHistory(url: url)   // wie nach einem Neustart
            let b = h2.record(app: nil, mode: "default", raw: "zwei", text: "Zwei", sttMs: nil, polishMs: nil)
            let corrected = a.map { h2.setCorrected(id: $0, corrected: "Hallo Welt") } ?? false
            let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
            let row = a.flatMap { h2.row(id: $0) }
            report("Verlauf: IDs laufen nach Neustart weiter, Korrektur gespeichert, Datei 0600",
                   a != nil && b == a.map { $0 + 1 } && corrected && row?.corrected == "Hallo Welt" && row?.raw == "ähm hallo"
                   && h2.search("welt").map(\.id) == [a ?? -1] && mode == 0o600,
                   "ids \(a ?? -1)/\(b ?? -1) mode \(String(mode ?? 0, radix: 8))")
        }
        // 10) leere Erkennung bei ≥ 0,3 s: „Nichts erkannt“, Aufnahme bleibt, nichts eingefügt
        do {
            let r = PipelineSelfTest.Rig()
            let empty: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "", ms: 5) }
            let out = await r.pipeline(local: empty).run(samples: [Int16](repeating: 0, count: 8_000), r.req("x"))
            let rec = RecordingStore.Recording(url: r.recording, date: Date(), seconds: 0.5, done: false)
            let kept = RecordingStore.toDelete([rec] + (0..<30).map { i in
                RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/n\(i).wav"), date: Date(), seconds: 5, done: true)
            }).isEmpty == false && !RecordingStore.toDelete([rec]).contains(rec)
            report("Leere Erkennung (0,5 s): „Nichts erkannt“, nichts eingefügt, Aufnahme bleibt",
                   out.kind == .nothingRecognized && r.pasted.isEmpty && r.audioKept && kept
                   && out.hudMessage?.hasPrefix("Nichts erkannt") == true && r.history.count() == 0, out.hudMessage ?? "-")
        }
    }

    /// Ladefehler beim ersten Kandidaten → nächster Kandidat (echtes Modell, nur mit `--selftest` ohne `--skip-models`).
    static func modelFallback(report: (String, Bool, String) -> Void) async {
        guard let real = SuperWisprHome.asrModelCandidates.last else { print("SKIP Modell-Rückfall – kein Modell"); return }
        let broken = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-broken-\(UUID().uuidString)/parakeet-ultra")
        try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        for f in LocalSTT.requiredFiles {
            if f.hasSuffix(".mlmodelc") { try? FileManager.default.createDirectory(at: broken.appendingPathComponent(f), withIntermediateDirectories: true) }
            else { FileManager.default.createFile(atPath: broken.appendingPathComponent(f).path, contents: Data("{}".utf8)) }
        }
        defer { try? FileManager.default.removeItem(at: broken.deletingLastPathComponent()) }
        let stt = LocalSTT()
        do {
            try await stt.loadPreferred([broken, real])
            let dir = await stt.modelDir
            report("Modell-Rückfall: kaputter erster Kandidat → nächster lädt", dir == real, dir?.lastPathComponent ?? "-")
        } catch { report("Modell-Rückfall: kaputter erster Kandidat → nächster lädt", false, error.localizedDescription) }
    }
}
