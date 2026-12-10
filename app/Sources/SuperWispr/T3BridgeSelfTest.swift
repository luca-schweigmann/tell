import AppKit
import CoreGraphics
import Foundation
import SQLite3

/// „Direkt an T3“ headless: Chat-Suche auf einer Temp-DB mit T3s Schema (+ nur lesend auf der echten), Kurztitel,
/// Nachrichtenformat, Bildschirmfoto-Schutz, Aufräumen und Senden über eine Attrappe der CLI. Nie ein echtes Senden.
@MainActor
enum T3BridgeSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("superwispr-t3-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        discovery(dir, report)
        realDB(dir, report)
        titles(report)
        format(report)
        await screenshot(dir, report)
        screenCaptureRequest(report)
        await cli(dir, report)
        composer(dir, report)
        asideDiagnostics(dir, report)
        asideCLI(dir, report)
        appShotMarks(report)
        appShotBurnIn(report)
        appShotPipeline(dir, report)
        appShotText(dir, report)
        config(report)
    }

    /// Quelltext-Wächter für die Aufrufstellen. Der Headless-Selftest öffnet keinen macOS-Dialog.
    private static func screenCaptureRequest(_ report: (String, Bool, String) -> Void) {
        guard let sources = SelfTestRepoRoot.sources else { return }
        let controller = (try? String(contentsOf: sources.appendingPathComponent("AppController.swift"), encoding: .utf8)) ?? ""
        let request = "ScreenCaptureAccess.requestAndOpenSettings()"
        let requestCalls = controller.components(separatedBy: request).count - 1
        let explicitAction = /hud\.model\.onAction = \{[^{}]*ScreenCaptureAccess\.requestAndOpenSettings\(\)[^{}]*\}\s*hud\.show\(\.decided\(label: hint\.label, action: hint\.action\)/
        let inClickHandler = controller.contains(explicitAction)
        report("App-Shot-Regression: Abbruch und Ende ohne automatischen Bildschirmaufnahme-Dialog",
               requestCalls == 1 && inClickHandler && !controller.contains("CGRequestScreenCaptureAccess")
               && !controller.contains("screenCapturePromptPending"),
               "\(requestCalls) Request-Aufruf in AppController, ausschließlich in der Aktion „Bildschirm freigeben“: \(inClickHandler)")
    }

    // MARK: Chat-Suche

    static let schema = """
        CREATE TABLE orchestration_v2_projection_threads (
          thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL, default_provider TEXT NOT NULL,
          runtime_mode TEXT NOT NULL, interaction_mode TEXT NOT NULL, active_provider_thread_id TEXT,
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL,
          provider_instance_id TEXT, fork_run_ids_json TEXT);
        """

    private static func makeDB(_ path: String, rows: [(id: String, title: String, updated: String, archived: String?, deleted: String?, payload: String)]) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { return false }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "PRAGMA journal_mode=WAL;" + schema, nil, nil, nil) == SQLITE_OK else { return false }
        for r in rows {
            var st: OpaquePointer?
            let sql = "INSERT INTO orchestration_v2_projection_threads VALUES (?, 'p', ?, 'claude', 'full', 'default', NULL, '2026-11-01T00:00:00.000Z', ?, ?, ?, ?, NULL, NULL)"
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
            let T = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(st, 1, r.id, -1, T)
            sqlite3_bind_text(st, 2, r.title, -1, T)
            sqlite3_bind_text(st, 3, r.updated, -1, T)
            if let a = r.archived { sqlite3_bind_text(st, 4, a, -1, T) } else { sqlite3_bind_null(st, 4) }
            if let d = r.deleted { sqlite3_bind_text(st, 5, d, -1, T) } else { sqlite3_bind_null(st, 5) }
            sqlite3_bind_text(st, 6, r.payload, -1, T)
            let ok = sqlite3_step(st) == SQLITE_DONE
            sqlite3_finalize(st)
            if !ok { return false }
        }
        return true
    }

    private static func discovery(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let path = dir.appendingPathComponent("state v2.sqlite").path   // Leerzeichen: URI-Kodierung mitprüfen
        let root = #"{"lineage":{"parentThreadId":null,"relationshipToParent":null},"settledAt":null,"snoozedUntil":null}"#
        func at(_ m: Int) -> String { String(format: "2026-11-28T10:%02d:00.000Z", m) }
        let rows: [(id: String, title: String, updated: String, archived: String?, deleted: String?, payload: String)] = [
            ("orch", "ORCHESTRATOR", at(1), nil, nil, root),                    // ältester, trotzdem Index 0
            ("a", "[P1 · ACME] Sprint Planning Januar & Linear", at(50), nil, nil, root),
            ("b", "[Ben] Always-On Agent", at(40), nil, nil, root),
            ("c", "Umfang des 200-Dollar-Plans", at(30), nil, nil, root),
            ("d", "[Video] Taildrop-Videos", at(20), nil, nil, root),
            ("e", "Fünfter offener Chat", at(10), nil, nil, root),               // fällt aus Top 5 heraus
            ("thread:delegated-task:command%3Amcp%3A1", "Delegation", at(59), nil, nil, root),
            ("thread:subagent:x", "Subagent", at(58), nil, nil, root),
            ("child", "Kind-Chat", at(57), nil, nil, #"{"lineage":{"parentThreadId":"orch"}}"#),
            ("legacy-child", "Alt-Kind", at(57), nil, nil, #"{"parentThreadId":"orch"}"#),
            ("arch", "Archiviert", at(56), "2026-11-28T10:56:00.000Z", nil, root),
            ("del", "Gelöscht", at(55), nil, "2026-11-28T10:55:00.000Z", root),
            ("settled", "Erledigt", at(54), nil, nil, #"{"settledAt":"2026-11-28T10:54:00.000Z","settledOverride":"settled"}"#),
            ("snoozed", "Schlummert", at(53), nil, nil, #"{"snoozedUntil":"2099-01-01T00:00:00.000Z"}"#),
            ("woke", "Wieder wach", at(45), nil, nil, #"{"snoozedUntil":"2020-01-01T00:00:00.000Z"}"#),
        ]
        guard makeDB(path, rows: rows) else { report("T3-Chats: Temp-DB mit T3-Schema", false, "Anlegen fehlgeschlagen"); return }
        let res = T3Bridge.openThreads(dbPath: path)
        guard case .success(let list) = res else { report("T3-Chats: Temp-DB lesen", false, "\(res)"); return }
        let ids = list.map(\.id)
        report("T3-Chats: ORCHESTRATOR Index 0, dann 4 zuletzt aktive; Subagent/Delegation/Kind/archiviert/gelöscht/erledigt/schlummernd raus",
               ids == ["orch", "a", "woke", "b", "c"], ids.joined(separator: ", "))
        report("T3-Chats: Rückfall auf ORCHESTRATOR (gemerkter Chat erledigt/archiviert/unbekannt), sonst gemerkter",
               T3Bridge.initialIndex(list, lastID: "settled") == 0 && T3Bridge.initialIndex(list, lastID: "arch") == 0
               && T3Bridge.initialIndex(list, lastID: nil) == 0 && T3Bridge.initialIndex(list, lastID: "b") == 3, "")
        // nur lesend: fehlende Datei wird nie angelegt
        let missing = dir.appendingPathComponent("fehlt.sqlite").path
        let m = T3Bridge.openThreads(dbPath: missing)
        var failed = false
        if case .failure = m { failed = true }
        report("T3-Chats: fehlende DB -> Fehler, keine Datei angelegt", failed && !FileManager.default.fileExists(atPath: missing), "\(m)")
    }

    /// Echte DB auf diesem Mac: fehlt sie (frischer Mac ohne T3) oder hat sie keinen ORCHESTRATOR-Chat (fremder Mac,
    /// Lucas Chat-Name), ist das kein Produktfehler → SKIP statt FAIL. Nur lesend, Grenzen ≤ 5 und < 20 ms gelten immer.
    enum RealDBVerdict: Equatable {
        case skip(String)
        case checked(ok: Bool, orchestrator: Bool, detail: String)
    }

    static func realDBVerdict(path: String) -> RealDBVerdict {
        guard FileManager.default.fileExists(atPath: path) else { return .skip("nicht vorhanden") }
        _ = T3Bridge.openThreads(dbPath: path)   // erster Lauf wärmt den Seiten-Cache
        let t0 = Date()
        let r = T3Bridge.openThreads(dbPath: path)
        let ms = Date().timeIntervalSince(t0) * 1000
        guard case .success(let list) = r else { return .checked(ok: false, orchestrator: false, detail: "\(r)") }
        guard !list.isEmpty else { return .skip("keine offenen Chats") }
        let hasOrchestrator = list.contains { $0.title == T3Bridge.orchestratorTitle }
        let ok = (!hasOrchestrator || list.first?.title == T3Bridge.orchestratorTitle) && list.count <= T3Bridge.maxThreads && ms < 20
            && list.allSatisfy { $0.shortTitle.count <= T3Bridge.shortTitleMax }
        return .checked(ok: ok, orchestrator: hasOrchestrator,
                        detail: String(format: "%.1f ms · ", ms) + list.map(\.shortTitle).joined(separator: " | "))
    }

    private static func realDB(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        // Clean-Mac-Fälle auf Fixtures: keine DB → SKIP, DB ohne ORCHESTRATOR → geprüft, aber ohne Reihenfolge-Pflicht
        let missing = realDBVerdict(path: dir.appendingPathComponent("kein-t3/statev2.sqlite").path)
        let foreignPath = dir.appendingPathComponent("fremd.sqlite").path
        let root = #"{"settledAt":null}"#
        let made = makeDB(foreignPath, rows: [("x", "Erster Chat", "2026-11-28T10:00:00.000Z", nil, nil, root),
                                              ("y", "Zweiter Chat", "2026-11-28T10:05:00.000Z", nil, nil, root)])
        let foreign = realDBVerdict(path: foreignPath)
        var foreignOK = false
        if case .checked(true, false, _) = foreign { foreignOK = true }
        report("T3-Chats echte DB: frischer Mac ohne T3 → SKIP, fremde DB ohne ORCHESTRATOR → gelesen, kein FAIL",
               missing == .skip("nicht vorhanden") && made && foreignOK, "\(missing) · \(foreign)")

        switch realDBVerdict(path: T3Bridge.defaultDBPath) {
        case .skip(let why):
            print("SKIP T3-Chats echte DB (\(why))")
        case .checked(let ok, let orchestrator, let detail):
            if !orchestrator { print("SKIP T3-Chats echte DB: ORCHESTRATOR zuerst (kein ORCHESTRATOR-Chat auf diesem Mac)") }
            report(orchestrator ? "T3-Chats echte DB (nur lesend): ORCHESTRATOR zuerst, ≤ 5, < 20 ms"
                                : "T3-Chats echte DB (nur lesend): ≤ 5, < 20 ms", ok, detail)
        }
    }

    private static func titles(_ report: (String, Bool, String) -> Void) {
        let cases = ["ORCHESTRATOR", "[P1b · ACME] Roadmap 2027, Launch & Strategietage", "[Nachtlauf] SuperWispr v3 & Talk-to-Mac Voice-Stack",
                     "Umfang des 200-Dollar-Plans", "[Ben]", "Superkalifragilistischexpialigetisch-Langwort"]
        let short = cases.map(T3Bridge.shortTitle)
        let ok = short[0] == "ORCHESTRATOR" && short.allSatisfy { $0.count <= 22 } && !short[1].hasPrefix("[")
            && short[1].hasPrefix("Roadmap 2027") && short[1].hasSuffix("…") && short[3] == "Umfang des 200-Dollar…"
            && short[4] == "[Ben]" && !short[2].hasSuffix("&…")
        report("T3-Kurztitel ≤ 22 Zeichen, Klammer-Präfix weg, Kürzen an Wortgrenze", ok, short.joined(separator: " | "))
    }

    // MARK: Nachricht

    private static func format(_ report: (String, Bool, String) -> Void) {
        var safari = DictationContext(bundleID: "com.apple.Safari", appName: "Safari")
        safari.windowTitle = "Review-Board"; safari.domain = "localhost"
        let m1 = T3Bridge.formatMessage(text: "Schau dir das an.", context: safari, screenshotPath: nil)
        report("T3-Nachricht: Kontext-Kopf Safari · Titel (Domain)",
               m1 == "[Kontext: Safari · \"Review-Board\" (localhost)]\nSchau dir das an.", m1)
        var finder = DictationContext(bundleID: "com.apple.finder", appName: "Finder"); finder.windowTitle = "Dokumente"
        report("T3-Nachricht: Finder ohne Domain", T3Bridge.formatMessage(text: "x", context: finder, screenshotPath: nil)
               == "[Kontext: Finder · \"Dokumente\"]\nx", "")
        var t3 = DictationContext(bundleID: "com.t3tools.t3code", appName: "T3 Code"); t3.windowTitle = "ORCHESTRATOR"
        var secure = safari; secure.secure = true
        report("T3-Nachricht: kein Kontext, wenn T3 Code vorne oder Passwortfeld",
               T3Bridge.formatMessage(text: "Hallo", context: t3, screenshotPath: nil) == "Hallo"
               && T3Bridge.formatMessage(text: "Hallo", context: secure, screenshotPath: nil) == "Hallo"
               && T3Bridge.formatMessage(text: "Hallo", context: nil, screenshotPath: nil) == "Hallo", "")
        let shot = T3Bridge.formatMessage(text: "Hallo", context: secure, screenshotPath: "/x/shot-1.png")
        var long = safari; long.windowTitle = String(repeating: "Lang ", count: 40)
        let header = T3Bridge.contextHeader(long) ?? ""
        report("T3-Nachricht: Screenshot-Pfad angehängt, Titel ≤ 80 Zeichen",
               shot == "Hallo\n\nScreenshot (bitte mit read_file ansehen): /x/shot-1.png" && header.contains("…\"")
               && header.count == "[Kontext: Safari · \"\" (localhost)]".count + 80, shot.replacingOccurrences(of: "\n", with: "⏎") + " · \(header.count)")
    }

    // MARK: Bildschirmfoto

    private static func screenshot(_ dir: URL, _ report: (String, Bool, String) -> Void) async {
        let shots = dir.appendingPathComponent("captures", isDirectory: true)
        let denied = await T3Bridge.capture(rect: nil, dir: shots, preflight: { false })
        report("Screenshot ohne Freigabe: sofort screenRecordingDenied, kein Dialog, keine Datei",
               denied == .screenRecordingDenied && !FileManager.default.fileExists(atPath: shots.path), "\(denied)")
        let name = T3Bridge.shotName(Date(timeIntervalSince1970: 1_796_000_000))
        report("Screenshot-Name shot-YYYYMMDD-HHMMSS-XXXX.png",
               name.range(of: #"^shot-\d{8}-\d{6}-[0-9A-F]{4}\.png$"#, options: .regularExpression) != nil, name)
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        for i in 0..<25 {
            FileManager.default.createFile(atPath: shots.appendingPathComponent(String(format: "shot-202611%02d-120000-AAAA.png", i + 1)).path, contents: Data())
        }
        FileManager.default.createFile(atPath: shots.appendingPathComponent("anderes.txt").path, contents: Data())
        T3Bridge.prune(dir: shots)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: shots.path)) ?? []
        let pngs = left.filter { $0.hasPrefix("shot-") }
        report("Screenshots: nur die neuesten 20 bleiben, fremde Dateien bleiben",
               pngs.count == 20 && pngs.contains("shot-20261125-120000-AAAA.png") && !pngs.contains("shot-20261105-120000-AAAA.png")
               && left.contains("anderes.txt"), "\(pngs.count)")
    }

    // MARK: Senden (Attrappe der CLI)

    private static func script(_ dir: URL, _ name: String, _ body: String) -> String {
        let url = dir.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private static func cli(_ dir: URL, _ report: (String, Bool, String) -> Void) async {
        let ok = script(dir, "t3-ok", "printf '%s\\n' \"$@\" > \"$0.args\"\ncat > \"$0.stdin\"\n")
        let msg = "[Kontext: Safari · \"Board\"]\nÄnderung prüfen – größer, schöner. 🚀"
        let r1 = await T3Bridge.send(threadID: "thread:mcp:abc:2", message: msg, cli: ok)
        let args = (try? String(contentsOfFile: ok + ".args", encoding: .utf8)) ?? ""
        let stdin = (try? String(contentsOfFile: ok + ".stdin", encoding: .utf8)) ?? ""
        report("T3 senden: `thread send <id> -`, Nachricht UTF-8 über stdin", r1 == .ok
               && args == "thread\nsend\nthread:mcp:abc:2\n-\n" && stdin == msg, "\(r1) \(args.replacingOccurrences(of: "\n", with: " "))")
        let bad = script(dir, "t3-bad", "cat > /dev/null\necho 'Thread nicht gefunden' >&2\nexit 3\n")
        let r2 = await T3Bridge.send(threadID: "x", message: "m", cli: bad)
        let slow = script(dir, "t3-slow", "sleep 5\n")
        let t0 = Date()
        let r3 = await T3Bridge.send(threadID: "x", message: "m", cli: slow, timeout: 0.4)
        let waited = Date().timeIntervalSince(t0)
        let r4 = await T3Bridge.send(threadID: "x", message: "m", cli: nil)
        var timedOut = false
        if case .error(let e) = r3, e.contains("Zeitüberschreitung") { timedOut = true }
        report("T3 senden: Fehler mit Grund, Frist bricht ab, fehlende CLI -> Fehler (nie hängen)",
               r2 == .error("Thread nicht gefunden") && timedOut && waited < 2.5 && r4 != .ok,
               "\(r2) · \(r3) in \(String(format: "%.1f", waited)) s")
    }

    // MARK: Composer-Deep-Link

    private static func composer(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let envFile = dir.appendingPathComponent("environment-id")
        try? "env-123\n".write(to: envFile, atomically: true, encoding: .utf8)
        let readEnv = T3Bridge.environmentID(path: envFile.path)
        let msg = "[Kontext: Safari · \"Board\"]\nmyintense+ & C++ = 100% gut"
        let url = T3Bridge.composerURL(envID: "env-123", threadID: "thread:mcp:abc:2", prompt: msg)
        let rawStr = url?.absoluteString ?? ""
        let encodedPlus = rawStr.contains("myintense%2B") && rawStr.contains("%26") && rawStr.contains("%3D")
        let decoded = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "prompt" })?.value }
        report("T3-Composer-Link: t3code://threads/<env>/<id>?prompt= (+ als %2B, Doppelpunkte im Thread-ID)",
               readEnv == "env-123" && rawStr.hasPrefix("t3code://threads/env-123/thread:mcp:abc:2?prompt=") && encodedPlus && decoded == msg,
               String(rawStr.prefix(90)))

        var openedURL: URL?
        let r1 = T3Bridge.openInComposer(threadID: "t1", message: msg, envID: "env-123", openURL: { openedURL = $0; return true })
        let big = String(repeating: "a", count: T3Bridge.composerMaxPromptChars + 50)
        var bigURL: URL?
        let r2 = T3Bridge.openInComposer(threadID: "t1", message: big, envID: "env-123", openURL: { bigURL = $0; return true })
        let r3 = T3Bridge.openInComposer(threadID: "t1", message: msg, envID: nil, openURL: { _ in true })
        var envErr = false
        if case .error = r3 { envErr = true }
        report("T3-Composer öffnen: normal -> opened, >7900 Zeichen -> openedClipboardOnly ohne ?prompt=, ohne envID -> Fehler",
               r1 == .opened && openedURL?.query != nil && r2 == .openedClipboardOnly && bigURL?.query == nil && envErr,
               "\(r1) · \(r2) · \(r3)")

        // App-Shot-Kontextpaket (URL, Datei, Repo, AX-Fenstertext; nie für Passwortfeld oder T3 Code)
        var safari = DictationContext(bundleID: "com.apple.Safari", appName: "Safari")
        safari.windowTitle = "Review-Board"
        safari.fullURL = "http://127.0.0.1:8787/#superwispr"
        safari.documentPath = "/tmp/test.md"
        safari.screenSnippet = "Karte 1 · App-Shot testen"
        safari.mouseTarget = MouseTarget(cgPoint: CGPoint(x: 400, y: 300), relX: 64, relY: 42, role: "AXButton", label: "Speichern", parentLabel: "Review-Board")
        let pktDir = dir.appendingPathComponent("packets", isDirectory: true)
        let pkt = T3Bridge.writeContextPacket(context: safari, screenshotPath: "/x/shot-1.png", dir: pktDir)
        let pktBody = pkt.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        var sec = safari; sec.secure = true
        let secPkt = T3Bridge.writeContextPacket(context: sec, screenshotPath: nil, dir: pktDir)
        let t3Pkt = T3Bridge.writeContextPacket(context: DictationContext(bundleID: "com.t3tools.t3code", appName: "T3 Code"), screenshotPath: nil, dir: pktDir)
        let perms = pkt.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? NSNumber)?.intValue }
        let msgWithMouse = T3Bridge.formatMessage(text: "Fix das hier", context: safari, screenshotPath: nil)
        report("App-Shot-Kontextpaket + Mausziel: 0600, volle URL + Datei + Mausziel + AX-Text, nie bei Passwortfeld oder T3 Code",
               pkt != nil && perms == 0o600 && pktBody.contains("- **URL:** http://127.0.0.1:8787/\n") && !pktBody.contains("#superwispr")
               && pktBody.contains("Button \"Speichern\"") && msgWithMouse.contains("[Maus: Button \"Speichern\" in \"Review-Board\" (64 %, 42 %)]")
               && secPkt == nil && t3Pkt == nil,
               pkt?.lastPathComponent ?? "nil")

        // Multi-Representation Pasteboard für 1× ⌘V in T3 Code (public.png + public.utf8-plain-text + public.html mit <img>+Text)
        let pb = NSPasteboard(name: .init("de.lucaschweigmann.superwispr.appshot.selftest"))
        let dummyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        _ = Paster.writeAppShot(text: msgWithMouse, pngData: dummyPNG, to: pb, transient: false)
        let types = Set((pb.types ?? []).map(\.rawValue))
        let html = pb.string(forType: .html) ?? ""
        report("App-Shot-Clipboard: public.png + plain-text + html(<img>+Text), kein TransientType",
               types.contains("public.png") && types.contains("public.utf8-plain-text") && types.contains("public.html")
               && !types.contains(Paster.transientType.rawValue) && html.contains("<img") && html.contains("Fix das hier"),
               types.sorted().joined(separator: ", "))

        // Live-Stift: Ziehen -> Strich, Klick -> Pin ①②, Undo/Clear, PNG-Einbrennen & Stroke-AX-Format
        var draw = AppShotDrawing()
        draw.addStroke([CGPoint(x: 100, y: 100), CGPoint(x: 102, y: 101)])   // kurzer Klick -> Pin 1
        draw.addStroke([CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 20), CGPoint(x: 80, y: 80), CGPoint(x: 20, y: 80)])   // Strich
        draw.addStroke([CGPoint(x: 150, y: 150)])                           // Klick -> Pin 2
        let targets = draw.sampleTargets()
        let hadThree = draw.count == 3 && targets.count >= 3 && targets[0].tag == "Pin 1" && targets[1].tag == "Markierung 1" && targets[2].tag == "Pin 2"
        draw.undo()
        let afterUndo = draw.count == 2
        // Echtes 200x200-PNG erzeugen & Markierungen einbrennen
        let testPNG = dir.appendingPathComponent("draw-test.png")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let origData = rep.representation(using: .png, properties: [:])!
        try? origData.write(to: testPNG)
        let rendered = NSBitmapImageRep(data: origData)?.cgImage.flatMap {
            AppShotComposer.encodePNG(draw.renderImage(onto: $0, captureBounds: CGRect(x: 0, y: 0, width: 200, height: 200)), to: testPNG)
        }
        let renderedOK = rendered != nil && rendered != origData && (rendered?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
        draw.clear()
        // Format mit Markierungen im Bild
        var markedCtx = safari
        markedCtx.markedTargets = [MarkedElement(tag: "Pin 1", target: safari.mouseTarget!)]
        let markedMsg = T3Bridge.formatMessage(text: "Mach das blau", context: markedCtx, screenshotPath: nil)
        // TriggerEngine: Z (6 & 16), Backspace (51) und C (8) während T3-Aufnahme
        var eng = TriggerEngine(config: TriggerConfig())
        _ = eng.handle(.mouseDown(button: 3, flags: CGEventFlags.maskCommand.rawValue, t: 1))
        let undoUS = eng.handle(.keyDown(keyCode: 6, flags: 0, isRepeat: false, t: 2))
        _ = eng.handle(.keyUp(keyCode: 6, flags: 0, t: 2.1))
        let undoDE = eng.handle(.keyDown(keyCode: 16, flags: 0, isRepeat: false, t: 2.2))
        _ = eng.handle(.keyUp(keyCode: 16, flags: 0, t: 2.3))
        let clr = eng.handle(.keyDown(keyCode: 8, flags: 0, isRepeat: false, t: 2.4))
        report("Live-Stift: Klick->Pin ①②, Ziehen->Strich, Undo/Clear, Retina-PNG-Einbrennen, Stroke-AX-Kopf, Tasten Z/QWERTZ-Z/C",
               hadThree && afterUndo && renderedOK && draw.isEmpty
               && markedMsg.contains("[Markiert im Bild: Pin 1 = Button \"Speichern\"")
               && undoUS.actions == [.t3UndoDraw] && undoDE.actions == [.t3UndoDraw] && clr.actions == [.t3ClearDraw],
               "marks=\(targets.map(\.tag).joined(separator: ",")) png=\(rendered?.count ?? 0)B")
    }

    // MARK: Aside-Diagnose

    /// Nutzdaten wie aus der Seite, absichtlich ungesäubert: Swift muss alles selbst bereinigen.
    private static let asidePayload = #"""
        {"url":"http://127.0.0.1:8080/path?token=abc#frag","title":"Board ?x=1",
         "consoleErrors":["Fetch https://api.example.com/v1/x?token=TOPSECRET1 failed","Authorization: Bearer TOPSECRET2abcdef","Zeile eins\n## Zeile zwei"],
         "networkErrors":["500 https://youtube.com/youtubei/v1/browse?auth=SAPISIDHASH_TOPSECRET3","FAILED /api/bar?sig=TOPSECRET4","500 https://youtube.com/youtubei/v1/browse?auth=TOPSECRET5","kein Netzwerk-Eintrag"],
         "alertBanners":["Speichern fehlgeschlagen (session_id=TOPSECRET6)"]}
        """#

    private static func asideDiagnostics(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let urls: [(String, String)] = [
            ("http://127.0.0.1:8080/path?token=abc", "http://127.0.0.1:8080/path"),
            ("https://user:pw@example.com/a/b?key=k&sig=s#access_token=z", "https://example.com/a/b"),
            ("https://www.youtube.com/v1?auth=SAPISIDHASH_123_abc", "https://www.youtube.com/v1"),
            ("/api/foo?token=secret", "/api/foo"),
            ("data:text/plain,token=secret", "data:"),
            ("blob:https://example.com/uuid", "blob:"),
        ]
        let badURLs = urls.filter { AsideBridge.sanitizeURL($0.0) != $0.1 }.map { "\($0.0) → \(AsideBridge.sanitizeURL($0.0))" }
        let broken = ["ht!tp://[kaputt?token=secret", "%%% SAPISIDHASH 1700_secret", "%%% auth=secret", "%%% key=secret sig=secret"]
            .map(AsideBridge.sanitizeURL)
        report("Aside: URL nur origin + pathname, auch unlesbar ohne token/auth/key/sig/SAPISIDHASH",
               badURLs.isEmpty && broken.allSatisfy { !$0.contains("secret") && !$0.contains("SAPISIDHASH") },
               (badURLs + broken).joined(separator: " | "))

        let secrets = ["Bearer abcDEF123456ghi", "eyJhbGciOiJIUzI1NiJ9." + "eyJzdWIiOiIxIn0.sflKxwRJSMeKKF2QT4", #"{"password":"hunter2secret"}"#,
                       "access_token=zzzsecret", "ghp_" + "testtokenplaceholder0000000000000000", "GET /x/y?apikey=zzzsecret&b=1"]
        let leaked = secrets.map(AsideBridge.scrub).filter { s in
            ["abcDEF123456ghi", "eyJhbGci", "hunter2secret", "zzzsecret", "testtokenplaceholder"].contains { s.contains($0) }
        }
        let harmless = "TypeError: Cannot read properties of undefined (reading 'id') at https://app.example.com/main.js:12:34"
        report("Aside: Tokens in Console-Texten geschwärzt, normale Fehlertexte bleiben", leaked.isEmpty && AsideBridge.scrub(harmless) == harmless,
               leaked.isEmpty ? AsideBridge.scrub(harmless) : leaked.joined(separator: " | "))

        func parse(_ obj: Any) -> AsideDiagnostics? { (try? JSONSerialization.data(withJSONObject: obj)).flatMap(AsideBridge.parseREPLJSON) }
        let plain = AsideBridge.parseREPLJSON(Data(asidePayload.utf8))
        let payload = (try? JSONSerialization.jsonObject(with: Data(asidePayload.utf8))) ?? [:]
        let wrapped = parse(["ok": true, "result": payload])
        let asString = parse(["ok": true, "result": asidePayload])   // mehrzeiliges JSON als Text
        // Format der CLI 1.26: Text mit eigenen Meldezeilen, Nutzdaten als letzte JSON-Zeile
        let line = asidePayload.replacingOccurrences(of: "\n", with: " ")
        let real = parse(["run": ["content": [["type": "text", "text": "✔︎ Opened a new tab (http://x/?token=TOPSECRET7)\n\(line)"]], "error": NSNull()]])
        let rejected = [parse(["ok": false, "result": payload]), parse(["run": ["content": [["text": line]], "error": "Error: boom"]]),
                        parse(["run": ["content": [["text": ""]], "error": NSNull()]]), parse(["etwas": 1]),
                        AsideBridge.parseREPLJSON(Data("kein json".utf8))]
        report("Aside: REPL-Antwort verpackt, nackt und im CLI-Format gelesen; Fehler/Leeres → nil",
               plain != nil && wrapped == plain && asString == plain && real == plain && rejected.allSatisfy { $0 == nil },
               "plain=\(plain != nil) wrapped=\(wrapped == plain) string=\(asString == plain) cli=\(real == plain) nil=\(rejected.filter { $0 == nil }.count)/5")

        guard let diag = plain else { return }
        var ctx = DictationContext(bundleID: AsideBridge.bundleID, appName: "Aside")
        ctx.adopt(aside: diag)
        let pktDir = dir.appendingPathComponent("aside-packets", isDirectory: true)
        let pkt = T3Bridge.writeContextPacket(context: ctx, screenshotPath: nil, dir: pktDir)
        let body = pkt.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let msg = T3Bridge.formatMessage(text: "Fix das", context: ctx, screenshotPath: nil)
        report("Aside: Zusammenfassung in der Nachricht, Abschnitt im Paket, nirgends Query oder Token, Seitentext einzeilig",
               diag.compactSummary == "[Aside: 3 Console-Errors · 2 Netzwerk-Fehler · 1 Alert-Banner]"
               && msg.contains(diag.compactSummary!) && msg.hasSuffix("Fix das")
               && body.contains("## Aside Browser Diagnostik (Console & Network)")
               && body.contains("- 500 https://youtube.com/youtubei/v1/browse\n") && body.contains("- FAILED /api/bar\n")
               && body.contains("- Zeile eins ## Zeile zwei") && body.contains("Speichern fehlgeschlagen")
               && !(body + msg).contains("TOPSECRET") && !(body + msg).contains("token=abc") && !(body + msg).contains("SAPISIDHASH"),
               msg.replacingOccurrences(of: "\n", with: "⏎"))
        report("Aside: URL/Domain/Titel nachgetragen, AX-Werte haben Vorrang", ctx.fullURL == "http://127.0.0.1:8080/path"
               && ctx.domain == "127.0.0.1" && ctx.windowTitle == "Board ?x=1", "\(ctx.fullURL ?? "-") · \(ctx.domain ?? "-") · \(ctx.windowTitle ?? "-")")

        var secure = ctx; secure.secure = true   // selbst mit gesetzter Diagnose
        var fresh = DictationContext(bundleID: AsideBridge.bundleID, appName: "Aside"); fresh.secure = true
        fresh.adopt(aside: diag)
        let secMsg = T3Bridge.formatMessage(text: "Fix das", context: secure, screenshotPath: nil)
        report("Aside: Passwortfeld → keine Diagnose in Nachricht oder Paket", secure.asideDiag != nil && secMsg == "Fix das"
               && T3Bridge.writeContextPacket(context: secure, screenshotPath: nil, dir: pktDir) == nil
               && fresh.asideDiag == nil && fresh.fullURL == nil, secMsg)

        let many = parse(["url": "chrome://newtab", "consoleErrors": (1...15).map { "Fehler \($0) " + String(repeating: "x", count: 400) },
                          "networkErrors": (1...15).map { "404 https://a.de/\($0)" }, "alertBanners": (1...8).map { "Alert \($0) " + String(repeating: "y", count: 400) }])
        var quiet = DictationContext(bundleID: AsideBridge.bundleID, appName: "Aside")
        quiet.adopt(aside: AsideDiagnostics(pageURL: "https://example.com/"))
        report("Aside: Grenzen 10/10/5 und 240/200 Zeichen (neueste bleiben); ohne Fehler keine [Aside]-Zeile",
               many?.consoleErrors.count == 10 && many?.consoleErrors.first?.hasPrefix("Fehler 6 ") == true
               && many?.consoleErrors.allSatisfy { $0.count == 240 } == true && many?.networkErrors.count == 10
               && many?.alertBanners.count == 5 && many?.alertBanners.allSatisfy { $0.count == 200 } == true && many?.pageURL == nil
               && quiet.asideDiag?.compactSummary == nil && AsideDiagnostics().isEmpty && AsideDiagnostics().markdownSection == nil
               && !T3Bridge.formatMessage(text: "x", context: quiet, screenshotPath: nil).contains("[Aside"),
               "\(many?.consoleErrors.count ?? -1)/\(many?.networkErrors.count ?? -1)/\(many?.alertBanners.count ?? -1)")
        report("Aside: Bundle-Erkennung", AsideBridge.isAsideBundle("at.studio.AsideBrowser") && !AsideBridge.isAsideBundle("com.apple.Safari")
               && !AsideBridge.isAsideBundle(nil), "")
    }

    private static func asideCLI(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let ok = script(dir, "aside-ok", "printf '%s\\n' \"$1 $2\" > \"$0.args\"\ncat > \"$0.stdin\"\necho '{\"ok\":true,\"result\":{\"url\":\"https://a.de/x?token=1\"}}'\n")
        let good = AsideBridge.captureActiveTab(timeout: 3, cli: ok)
        let args = (try? String(contentsOfFile: ok + ".args", encoding: .utf8)) ?? ""
        let stdin = (try? String(contentsOfFile: ok + ".stdin", encoding: .utf8)) ?? "?"
        let bad = AsideBridge.captureActiveTab(timeout: 3, cli: script(dir, "aside-bad", "echo '{\"url\":\"https://a.de/\"}'\nexit 1\n"))
        let slow = script(dir, "aside-slow", "sleep 5\n")
        let t0 = Date()
        let hung = AsideBridge.captureActiveTab(timeout: 0.4, cli: slow)
        let waited = Date().timeIntervalSince(t0)
        report("Aside: `repl --json`, stdin zu, Exit-Fehler/fehlende CLI → nil, harte Frist (nie hängen)",
               good?.pageURL == "https://a.de/x" && args == "repl --json\n" && stdin.isEmpty && bad == nil && hung == nil && waited < 1.0
               && AsideBridge.captureActiveTab(timeout: 1, cli: nil) == nil,
               String(format: "Frist nach %.2f s", waited))
    }

    // MARK: App-Shot Pro

    private static func appShotMarks(_ report: (String, Bool, String) -> Void) {
        typealias Tool = AppShotDrawing.Tool
        let tools = Tool.from([], blurMode: false) == .pen && Tool.from(.shift, blurMode: false) == .arrow
            && Tool.from(.control, blurMode: false) == .rect && Tool.from(.option, blurMode: false) == .blur
            && Tool.from([.option, .shift], blurMode: false) == .blur && Tool.from([], blurMode: true) == .blur
            && Tool.from(.shift, blurMode: true) == .blur && Tool.from(.command, blurMode: false) == .pen
        let latch = Tool.pen.latched(.arrow) == .arrow && Tool.arrow.latched(.pen) == .arrow && Tool.rect.latched(.pen) == .rect
            && Tool.blur.latched(.pen) == .blur && Tool.blur.latched(.arrow) == .blur && Tool.arrow.latched(.blur) == .blur
        report("App-Shot-Werkzeug: ⇧ Pfeil, ⌃ Rechteck, ⌥/B Blur; zu früh losgelassene Taste ändert nichts, Blur bleibt Blur",
               tools && latch, "tools=\(tools) latch=\(latch)")

        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        var d = AppShotDrawing()
        d.addGesture(.arrow, points: [p(100, 100)], end: p(300, 200))
        d.addGesture(.rect, points: [p(600, 400)], end: p(500, 300))                 // rückwärts gezogen
        d.addGesture(.blur, points: [p(700, 500)], end: p(900, 501))                 // fast gerader Streifen
        d.addGesture(.pen, points: [p(1000, 100)], end: p(1000, 100))                // Klick -> Pin 1
        d.addGesture(.pen, points: [p(400, 600), p(460, 650), p(420, 680)], end: p(420, 680))
        d.addGesture(.arrow, points: [p(50, 50)], end: p(52, 51))                    // Klick mit ⇧: keine Form
        d.addGesture(.blur, points: [p(50, 50)], end: p(50, 50))
        let blur = CGRect(x: 700, y: 493.5, width: 200, height: 14)
        report("App-Shot-Marken: Pfeil, Rechteck, Blur (Mindesthöhe 14 pt), Pin, Strich; Klick ergibt keine Form",
               d.marks == [.arrow(start: p(100, 100), end: p(300, 200)), .rect(CGRect(x: 500, y: 300, width: 100, height: 100)),
                           .blur(blur), .pin(.init(number: 1, point: p(1000, 100))),
                           .stroke(.init(points: [p(400, 600), p(460, 650), p(420, 680)]))]
               && d.blurRects == [blur] && d.hasVisibleMarks, "\(d.marks.count) Marken")
        var onlyBlur = AppShotDrawing(); onlyBlur.addGesture(.blur, points: [p(0, 0)], end: p(80, 40))
        let focus = d.focusRects
        report("App-Shot-Lupe: Fokus = Pfeilspitze ±55, Rechteck, Pin ±48, Strich-Rahmen; nie ein Blur",
               focus == [CGRect(x: 245, y: 145, width: 110, height: 110), CGRect(x: 500, y: 300, width: 100, height: 100),
                         CGRect(x: 952, y: 52, width: 96, height: 96), CGRect(x: 400, y: 600, width: 60, height: 80)]
               && onlyBlur.focusRects.isEmpty && !onlyBlur.hasVisibleMarks && !onlyBlur.isEmpty, "\(focus.count)")
        let targets = d.sampleTargets()
        report("App-Shot-Ziele: Pfeilspitze „Pfeil 1“, Rahmen-Mitte „Rahmen 1“, Blur wird nie abgetastet",
               targets.map(\.tag) == ["Pfeil 1", "Rahmen 1", "Pin 1", "Markierung 1"] && targets[0].point == p(300, 200)
               && targets[1].point == p(550, 350) && !targets.contains { blur.contains($0.point) }
               && onlyBlur.sampleTargets().isEmpty, targets.map(\.tag).joined(separator: ", "))
        var second = AppShotDrawing()
        second.addGesture(.pen, points: [p(10, 10)], end: p(10, 10))
        second.addGesture(.blur, points: [p(200, 200)], end: p(300, 260))
        second.addGesture(.pen, points: [p(250, 230)], end: p(250, 230))             // Pin auf der Schwärzung
        for x in 0..<4 { second.addGesture(.pen, points: [p(500 + CGFloat(x) * 60, 40)], end: p(0, 0)) }
        let many = AppShotDrawing.markedSampleTargets([d, second])
        let two = AppShotDrawing.markedSampleTargets([onlyBlur, second])
        report("App-Shot-Ziele über mehrere Bilder: höchstens 6, mit Bildnummer, nichts unter einer Schwärzung",
               many.count == 6 && many[0].tag == "Bild 1 · Pfeil 1" && many[4].tag == "Bild 2 · Pin 1"
               && two.first?.tag == "Bild 2 · Pin 1" && !two.contains { $0.point == p(250, 230) }
               && AppShotDrawing.markedSampleTargets([second]).first?.tag == "Pin 1", two.map(\.tag).joined(separator: ", "))
    }

    private static func bitmap(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx)
        return ctx.makeImage()!
    }

    /// Weißer Grund mit 2-px-Streifen (steht für feinen Text)
    private static func striped(_ w: Int, _ h: Int) -> CGImage {
        bitmap(w, h) { c in
            c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            for x in stride(from: 0, to: w, by: 4) { c.fill(CGRect(x: x, y: 0, width: 2, height: h)) }
        }
    }

    /// RGBA, Zeile 0 = oben
    private struct Raster {
        let width: Int, height: Int
        var data: [UInt8]
        init(_ img: CGImage) {
            width = img.width; height = img.height
            var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
            buf.withUnsafeMutableBytes { raw in
                CGContext(data: raw.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    .draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            }
            data = buf
        }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * width + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
        func isVermilion(_ x: Int, _ y: Int) -> Bool { let c = rgb(x, y); return c.0 > 225 && (45...125).contains(c.1) && c.2 < 95 }
        func isWhite(_ x: Int, _ y: Int) -> Bool { let c = rgb(x, y); return c.0 > 235 && c.1 > 215 && c.2 > 210 }
        /// Harte Hell-Dunkel-Kanten in einem Bereich: viele = Streifen noch lesbar
        func edges(_ r: CGRect) -> Int {
            var n = 0
            for y in Int(r.minY)..<Int(r.maxY) {
                for x in Int(r.minX)..<Int(r.maxX) - 1 where abs(rgb(x, y).1 - rgb(x + 1, y).1) > 120 { n += 1 }
            }
            return n
        }
        var allBlack: Bool { stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] == 0 && data[$0 + 1] == 0 && data[$0 + 2] == 0 } }
    }

    private static func appShotBurnIn(_ report: (String, Bool, String) -> Void) {
        let gray = bitmap(800, 600) { $0.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 800, height: 600)) }
        let bounds = CGRect(x: 100, y: 50, width: 400, height: 300)                   // Retina 2×, verschobener Ursprung
        var d = AppShotDrawing()
        d.marks = [.arrow(start: CGPoint(x: 150, y: 100), end: CGPoint(x: 350, y: 100)),   // Pixel: (100,100) → (500,100)
                   .rect(CGRect(x: 200, y: 180, width: 150, height: 100))]                  // Pixel: x 200…500, y 260…460
        let out = Raster(d.renderImage(onto: gray, captureBounds: bounds))
        // 10 pt vor der Spitze ist die Spitze 4,5 pt breit (je Seite), der Schaft nur 2 pt
        let head = out.isVermilion(480, 100) && out.isVermilion(480, 107) && out.isVermilion(480, 93) && !out.isVermilion(300, 107)
        let shaft = out.isVermilion(300, 100) && out.isWhite(300, 105) && out.isWhite(300, 95) && !out.isVermilion(512, 100)
        report("App-Shot-Einbrennen: Pfeil mit gefüllter Spitze am Ziel, weißer Rand, Retina-Maßstab", head && shaft,
               "spitze=\(head) schaft=\(shaft) \(out.rgb(480, 107)) \(out.rgb(300, 105))")
        let edgesOK = out.isVermilion(350, 260) && out.isVermilion(350, 460) && out.isVermilion(200, 360) && out.isVermilion(500, 360)
        let corner = !out.isVermilion(200, 260) && !out.isVermilion(500, 460)         // abgerundet
        let inside = out.rgb(350, 360) == Raster(gray).rgb(350, 360)
        report("App-Shot-Einbrennen: Rechteck mit runden Ecken (6 pt), innen unberührt", edgesOK && corner && inside,
               "kanten=\(edgesOK) ecken=\(corner) innen=\(inside)")
        var secret = AppShotDrawing()
        secret.marks = [.arrow(start: CGPoint(x: 120, y: 100), end: CGPoint(x: 300, y: 100)),   // vor dem Blur gezeichnet
                        .blur(CGRect(x: 150, y: 70, width: 150, height: 60))]                    // Pixel: x 100…400, y 40…160
        let source = striped(800, 600)
        let burned = Raster(secret.renderImage(onto: source, captureBounds: bounds))
        let probe = CGRect(x: 120, y: 52, width: 260, height: 30)
        let closed = Raster(secret.renderImage(onto: source, captureBounds: nil))
        report("App-Shot-Sicherheit: erst verpixeln, dann Markierung obenauf; ohne Bezugsrahmen alles schwarz",
               Raster(source).edges(probe) > 1_000 && burned.edges(probe) < Raster(source).edges(probe) / 10
               && burned.isVermilion(250, 100) && closed.allBlack,
               "Kanten \(Raster(source).edges(probe)) → \(burned.edges(probe)), schwarz=\(closed.allBlack)")
        if let sampleDir = ProcessInfo.processInfo.environment["SUPERWISPR_APPSHOT_SAMPLES"], !sampleDir.isEmpty {
            appShotSample(URL(fileURLWithPath: sampleDir))
        }
    }

    /// Nur zur Sichtprüfung: eingebrannte Markierungen und die Live-Vorschau des Blurs auf einer Beispielseite.
    private static func appShotSample(_ dir: URL) {
        func page() -> CGImage {
            bitmap(1400, 900) { c in
                c.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 1400, height: 900))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                for i in 0..<14 {
                    ("Zeile \(i + 1) · Erika Musterfrau · erika@kunde.example · Betrag \(120 + i * 7) €" as NSString)
                        .draw(at: NSPoint(x: 80, y: 820 - i * 56),
                              withAttributes: [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.darkGray])
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let bounds = CGRect(x: 0, y: 0, width: 700, height: 450)
        var d = AppShotDrawing()
        d.marks = [.blur(CGRect(x: 150, y: 52, width: 190, height: 48)), .arrow(start: CGPoint(x: 560, y: 330), end: CGPoint(x: 345, y: 90)),
                   .rect(CGRect(x: 36, y: 176, width: 300, height: 56)), .pin(.init(number: 1, point: CGPoint(x: 500, y: 200))),
                   .stroke(.init(points: [CGPoint(x: 60, y: 350), CGPoint(x: 180, y: 320), CGPoint(x: 250, y: 370), CGPoint(x: 140, y: 395), CGPoint(x: 62, y: 355)]))]
        _ = AppShotComposer.encodePNG(d.renderImage(onto: page(), captureBounds: bounds), to: dir.appendingPathComponent("marks-burned.png"))
        let base = page()
        let live = bitmap(1400, 900) { c in
            c.draw(base, in: CGRect(x: 0, y: 0, width: 1400, height: 900))
            for r in d.blurRects {
                AppShotMarkPainter.paintBlurPreview(CGRect(x: r.minX * 2, y: 900 - r.maxY * 2, width: r.width * 2, height: r.height * 2), in: c, scale: 2)
            }
            AppShotMarkPainter.paint(d.marks, in: c, scale: 2) { CGPoint(x: $0.x * 2, y: 900 - $0.y * 2) }
        }
        _ = AppShotComposer.encodePNG(live, to: dir.appendingPathComponent("marks-live.png"))
    }

    private static func appShotPipeline(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let shots = dir.appendingPathComponent("pipeline", isDirectory: true)
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        let source = striped(1400, 900)
        let secretArea = CGRect(x: 120, y: 120, width: 360, height: 80)
        func shot(_ name: String) -> URL {
            let url = shots.appendingPathComponent(name)
            _ = AppShotComposer.encodePNG(source, to: url)
            return url
        }
        func disk(_ url: URL?) -> Raster? {
            url.flatMap { try? Data(contentsOf: $0) }.flatMap { NSBitmapImageRep(data: $0)?.cgImage }.map(Raster.init)
        }
        func mode(_ url: URL?) -> Int? {
            url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? NSNumber)?.intValue }
        }
        var d = AppShotDrawing()
        d.marks = [.blur(CGRect(x: 100, y: 100, width: 400, height: 120)), .rect(CGRect(x: 800, y: 500, width: 160, height: 90))]
        let url = shot("shot-20261128-100000-AAAA.png")
        let one = AppShotPipeline.process(frames: [.init(url: url, bounds: bounds, drawing: d)], autoZoom: true, drawCursor: true)
        let main = disk(one.imageURL)
        let originalEdges = Raster(source).edges(secretArea)
        report("App-Shot-Pipeline Einzelbild: PNG auf der Platte verpixelt + markiert, Lupe darunter, alles 0600",
               one.imageURL == url && (main?.height ?? 0) > 900 && (main?.edges(secretArea) ?? .max) < originalEdges / 10
               && main?.isVermilion(880, 500) == true && one.zoomPath?.hasSuffix("-AAAA-zoom.png") == true && one.framePaths.isEmpty
               && one.files.count == 2 && one.files.allSatisfy { mode($0) == 0o600 }
               && one.pngData == (try? Data(contentsOf: url)),
               "\(main?.width ?? 0)×\(main?.height ?? 0), Kanten \(originalEdges) → \(main?.edges(secretArea) ?? -1)")
        AppShotPipeline.discard(one)
        report("App-Shot-Pipeline: Verwerfen löscht Bild und Lupe",
               one.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "")

        let off = AppShotPipeline.process(frames: [.init(url: shot("shot-20261128-100001-AAAA.png"), bounds: bounds, drawing: d)],
                                          autoZoom: false, drawCursor: true)
        var blurOnly = AppShotDrawing(); blurOnly.marks = [d.marks[0]]
        let quiet = AppShotPipeline.process(frames: [.init(url: shot("shot-20261128-100002-AAAA.png"), bounds: bounds, drawing: blurOnly,
                                                          mouseCG: CGPoint(x: 1000, y: 700))], autoZoom: true, drawCursor: true)
        let ring = AppShotPipeline.process(frames: [.init(url: shot("shot-20261128-100003-AAAA.png"), bounds: bounds, drawing: .init(),
                                                          mouseCG: CGPoint(x: 1000, y: 700))], autoZoom: true, drawCursor: true)
        let untouched = Raster(source).rgb(1000, 686)
        report("App-Shot-Pipeline: Lupe abschaltbar; nur Blur → keine Lupe, kein Mausring; ohne Markierung Mausring",
               disk(off.imageURL)?.height == 900 && off.zoomPath == nil && quiet.zoomPath == nil && disk(quiet.imageURL)?.height == 900
               && disk(quiet.imageURL).map { $0.rgb(1000, 686) == untouched } == true
               && disk(ring.imageURL)?.isVermilion(1000, 686) == true, "")

        let wrongSize = AppShotPipeline.process(frames: [.init(url: shot("shot-20261128-100004-AAAA.png"),
                                                              bounds: CGRect(x: 0, y: 0, width: 1400, height: 860), drawing: d)],
                                                autoZoom: true, drawCursor: false)
        let noBounds = AppShotPipeline.process(frames: [.init(url: shot("shot-20261128-100005-AAAA.png"), bounds: nil, drawing: d)],
                                               autoZoom: true, drawCursor: false)
        let broken = shots.appendingPathComponent("shot-20261128-100006-AAAA.png")
        try? Data("kein bild".utf8).write(to: broken)
        let unreadable = AppShotPipeline.process(frames: [.init(url: broken, bounds: bounds, drawing: d)], autoZoom: true, drawCursor: false)
        report("App-Shot-Pipeline fail-closed: falsche/fehlende Bezugsfläche → schwarz; unlesbar → gelöscht, nichts verschickt",
               disk(wrongSize.imageURL)?.allBlack == true && disk(noBounds.imageURL)?.allBlack == true
               && unreadable.imageURL == nil && unreadable.pngData == nil && !FileManager.default.fileExists(atPath: broken.path)
               && AppShotPipeline.trustedBounds(bounds, width: 2800, height: 1800) == bounds
               && AppShotPipeline.trustedBounds(bounds, width: 2800, height: 1790) == nil, "")

        let a = shot("shot-20261128-100007-AAAA.png"), b = shot("shot-20261128-100008-BBBB.png")
        var after = AppShotDrawing(); after.marks = [.arrow(start: CGPoint(x: 200, y: 700), end: CGPoint(x: 600, y: 600))]
        let multi = AppShotPipeline.process(frames: [.init(url: a, bounds: bounds, drawing: d), .init(url: b, bounds: bounds, drawing: after)],
                                            autoZoom: true, drawCursor: false)
        let composite = disk(multi.imageURL)
        report("App-Shot-Pipeline Vorher/Nachher: Vergleichsbild -multi.png (0600), Einzelbilder geschwärzt, keine Lupe",
               multi.imageURL?.lastPathComponent == "shot-20261128-100007-AAAA-multi.png" && mode(multi.imageURL) == 0o600
               && multi.framePaths == [a.path, b.path] && multi.zoomPath == nil && multi.files.count == 3
               && (composite?.width ?? 0) > (composite?.height ?? .max) && (disk(a)?.edges(secretArea) ?? .max) < originalEdges / 10
               && disk(b)?.isVermilion(600, 600) == false && disk(b)?.isVermilion(400, 650) == true
               && multi.pngData == multi.imageURL.flatMap { try? Data(contentsOf: $0) },
               "\(composite?.width ?? 0)×\(composite?.height ?? 0)")
        report("App-Shot-Pipeline: Beschriftung 2 Bilder Vorher/Nachher, 3–4 mit Nummern dazwischen",
               AppShotPipeline.labels(count: 2) == ["1 · Vorher", "2 · Nachher"]
               && AppShotPipeline.labels(count: 4) == ["1 · Vorher", "2", "3", "4 · Nachher"], "")
    }

    private static func appShotText(_ dir: URL, _ report: (String, Bool, String) -> Void) {
        let packets = dir.appendingPathComponent("pro-packets", isDirectory: true)
        func body(_ url: URL?) -> String { url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }

        var web = DictationContext(bundleID: "com.google.Chrome", appName: "Google Chrome")
        web.windowTitle = "Board"
        web.fullURL = "https://alex:test-password-placeholder@app.example.com/board?token=test-token-placeholder&auth=SAPISIDHASH_999abc#access_token=zzz"
        let webMsg = T3Bridge.formatMessage(text: "Schau", context: web, screenshotPath: nil)
        let webPacket = body(T3Bridge.writeContextPacket(context: web, screenshotPath: nil, dir: packets))
        let webAll = (T3Bridge.contextHeader(web) ?? "") + webMsg + webPacket
        report("T3-Adresse: Kopf und Paket nur ohne Query, Fragment, Zugangsdaten und Tokens",
               webMsg.hasPrefix("[Kontext: Google Chrome · \"Board\" (https://app.example.com/board)]")
               && webPacket.contains("- **URL:** https://app.example.com/board\n")
               && !["test-token-placeholder", "SAPISIDHASH", "test-password-placeholder", "token=", "zzz"].contains(where: webAll.contains), webMsg)

        var deep = DeepAppSnapshot(kind: "Editor")
        deep.activeFile = "/x/app.swift"
        deep.gitBranch = "master"
        var rich = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        rich.deepContext = deep
        rich.asideDiag = AsideDiagnostics(pageURL: "https://a.de/", consoleErrors: ["Fehler"])
        let richMsg = T3Bridge.formatMessage(text: "Fix das", context: rich, screenshotPath: nil)
        var deepOnly = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        deepOnly.deepContext = deep
        let richPacket = body(T3Bridge.writeContextPacket(context: deepOnly, screenshotPath: "/c/shot-multi.png",
                                                          extraFramePaths: ["/c/shot-a.png", "/c/shot-b.png"],
                                                          zoomPath: "/c/shot-zoom.png", dir: packets))
        var secure = deepOnly; secure.secure = true
        var empty = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        empty.deepContext = DeepAppSnapshot(kind: "Editor")
        report("T3-Paket: Tiefenkontext, Mehrbild-Pfade und Lupe; Badge nach der Aside-Zeile; nie bei Passwortfeld",
               richMsg.contains("[Aside: 1 Console-Error]\n[Kontext-Tiefe: Editor · app.swift (branch master)]\nFix das")
               && richPacket.contains("## App-Tiefenkontext (Editor)")
               && richPacket.contains("## Multi-Frame (Vorher / Nachher)\n\n- `/c/shot-a.png`\n- `/c/shot-b.png`")
               && richPacket.contains("- **Detail-Lupe (2×):** `/c/shot-zoom.png`")
               && T3Bridge.writeContextPacket(context: secure, screenshotPath: nil, extraFramePaths: ["/c/a.png"], dir: packets) == nil
               && T3Bridge.formatMessage(text: "x", context: secure, screenshotPath: nil) == "x"
               && T3Bridge.writeContextPacket(context: empty, screenshotPath: nil, dir: packets) == nil,
               richMsg.replacingOccurrences(of: "\n", with: "⏎"))

        // Instant-Blur Text: derselbe Name steckt in jedem Feld
        let name = "Erika Musterfrau", mail = "erika.musterfrau@kunde.example"
        var ctx = DictationContext(bundleID: "com.apple.Safari", appName: "Safari")
        ctx.screenSnippet = "Kunde · \(name) · \(mail) · Speichern"
        ctx.selectedText = "Vertrag \(name)"
        ctx.before = "an \(name) "; ctx.after = " (\(mail))"
        ctx.windowTitle = "\(name) – Akte"
        ctx.fullURL = "https://crm.example.com/kunde/\(mail)"
        ctx.domain = "crm.example.com"
        ctx.documentPath = "/x/\(name).md"; ctx.repoRoot = "/x/\(name)"
        let target = MouseTarget(cgPoint: .zero, role: "AXStaticText", label: name, parentLabel: "Akte \(name)")
        ctx.mouseTarget = target
        ctx.markedTargets = [MarkedElement(tag: "Pin 1", target: target)]
        ctx.asideDiag = AsideDiagnostics(pageURL: "https://crm.example.com/\(mail)", pageTitle: name, consoleErrors: ["Fehler bei \(name)"],
                                         networkErrors: ["404 https://crm.example.com/\(mail)"], alertBanners: ["\(name) fehlt"])
        var snap = DeepAppSnapshot(kind: "Terminal")
        snap.terminalTail = "grep '\(name)' kunden.csv"; snap.extraNotes = ["Überschriften: # \(name)"]
        ctx.deepContext = snap
        var untouched = ctx
        ContextCapture.redactBlurred(&untouched, secrets: [])
        ContextCapture.redactBlurred(&ctx, secrets: [name, mail])
        let all = "\(ctx)" + T3Bridge.formatMessage(text: "Fix", context: ctx, screenshotPath: nil)
            + body(T3Bridge.writeContextPacket(context: ctx, screenshotPath: nil, dir: packets))
        report("Instant-Blur Text: Auswahl, Fenstertext, Titel, URL, Maus-/Markierungsziele, Aside und Tiefenkontext geschwärzt",
               !all.lowercased().contains("musterfrau") && all.contains(DeepAppContext.redactionMarker)
               && ctx.screenSnippet?.contains("Speichern") == true && ctx.domain == "crm.example.com"
               && untouched.screenSnippet?.contains(name) == true,
               ctx.screenSnippet ?? "-")

        let long = (1...80).map { "wort\($0)" }.joined(separator: " ")          // eine lange Zeile
        var clipped = DictationContext(bundleID: "x", appName: "X")
        clipped.screenSnippet = "Anfang · " + String(long.prefix(200)) + " · Ende"
        clipped.mouseTarget = MouseTarget(cgPoint: .zero, label: String(long.prefix(120)))
        ContextCapture.redactBlurred(&clipped, secrets: ContextCapture.blurTextVariants(long))
        let rect = CGRect(x: 100, y: 200, width: 300, height: 60)
        let points = ContextCapture.blurSamplePoints(rect)
        report("Instant-Blur Text: auch gekürzte Fassungen (120/200/300) verschwinden; 3×3-Raster im Rechteck, Mitte zuerst",
               clipped.screenSnippet == "Anfang · [VERDECKT] · Ende" && clipped.mouseTarget?.label == DeepAppContext.redactionMarker
               && points.count == 9 && Set(points.map { "\($0.x)/\($0.y)" }).count == 9 && points.allSatisfy(rect.contains)
               && points.first == CGPoint(x: 250, y: 230) && ContextCapture.blurSamplePoints(rect, maxCount: 4).count == 4,
               clipped.screenSnippet ?? "-")
    }

    // MARK: Einstellungen

    private static func config(_ report: (String, Bool, String) -> Void) {
        let legacy = #"{"primary": {"trigger": {"mouse": {"button": 3, "modifiers": 0}}, "mode": "toggle"}, "secondary": {"trigger": {"modifierOnly": {"keyCode": 61}}, "mode": "toggle"}, "shiftSends": true, "enterSends": true}"#
        let old = try? JSONDecoder().decode(TriggerConfig.self, from: Data(legacy.utf8))
        let cmd = CGEventFlags.maskCommand.rawValue
        report("T3-Auslöser: alte Einstellungen bekommen ⌘ + Maustaste 3 (Drücken = an/aus), Rest bleibt",
               old?.t3Quick == DictationBinding(trigger: .mouse(button: 3, modifiers: cmd), mode: .toggle)
               && old?.primary.trigger == .mouse(button: 3, modifiers: 0) && old?.secondary?.trigger == .rightOption,
               old?.t3Quick?.trigger.title ?? "nil")
        let cleared = legacy.dropLast() + #", "t3Quick": null}"#
        let c2 = try? JSONDecoder().decode(TriggerConfig.self, from: Data(cleared.utf8))
        var off = old ?? TriggerConfig(); off.t3Quick = nil
        let d = UserDefaults(suiteName: "superwispr.selftest.\(UUID().uuidString)")!
        off.save(d)
        report("T3-Auslöser: entfernt (null) bleibt entfernt, auch nach Speichern/Laden", c2 != nil && c2?.t3Quick == nil
               && TriggerConfig.load(d).t3Quick == nil && TriggerConfig.load(d) == off, "")
        let c = old ?? TriggerConfig()
        report("T3-Auslöser Kollisionen: ⌘M3 neben M3 erlaubt, M3/rechte Option doppelt abgelehnt, ⌘M3 als Diktieren abgelehnt",
               c.collision(.mouse(button: 3, modifiers: cmd), for: .t3Quick) == nil
               && c.collision(.mouse(button: 3, modifiers: 0), for: .t3Quick) != nil
               && c.collision(.rightOption, for: .t3Quick) != nil
               && c.collision(.mouse(button: 3, modifiers: cmd), for: .secondary) != nil
               && c.collision(.key(keyCode: 53, modifiers: 0), for: .t3Quick) != nil, "")
    }
}
