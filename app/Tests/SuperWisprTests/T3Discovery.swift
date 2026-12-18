@testable import SuperWispr
import AppKit
import CoreGraphics
import Foundation
import SQLite3

/// „Direkt an T3“ headless: Chat-Suche nur auf temporären Datenbanken mit T3s Schema, Kurztitel,
/// Nachrichtenformat, Bildschirmfoto-Schutz, Aufräumen und Senden über eine Attrappe der CLI. Nie ein echtes Senden.
@MainActor
enum T3DiscoveryContracts {
    // Nur feste Prüfnamen verlassen die Suite. Auch Fehlerdetails können Titel, IDs oder Nachrichten enthalten.
    private typealias Report = (StaticString, Bool, String) -> Void

    static func run(report emit: (String, Bool, String) -> Void) async {
        func report(_ name: StaticString, _ ok: Bool, _: String) {
            emit(name.description, ok, "")
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("superwispr-t3-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        catch { report("T3: Testverzeichnis anlegen", false, ""); return }
        defer { try? FileManager.default.removeItem(at: dir) }
        discovery(dir, report)
        titles(report)
        format(report)
        await screenshot(dir, report)
        await cli(dir, report)
    }
    // MARK: Chat-Suche

    static let schema = """
        CREATE TABLE orchestration_v2_projection_threads (
          thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL, default_provider TEXT NOT NULL,
          runtime_mode TEXT NOT NULL, interaction_mode TEXT NOT NULL, active_provider_thread_id TEXT,
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL,
          provider_instance_id TEXT, fork_run_ids_json TEXT);
        """

    private typealias Row = (id: String, title: String, updated: String, archived: String?, deleted: String?, payload: String)

    private static func makeDB(_ path: String, rows: [Row]) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK else { return false }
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

    private static func discovery(_ dir: URL, _ report: Report) {
        let path = dir.appendingPathComponent("state v2.sqlite").path   // Leerzeichen: URI-Kodierung mitprüfen
        let root = #"{"lineage":{"parentThreadId":null,"relationshipToParent":null},"settledAt":null,"snoozedUntil":null}"#
        func at(_ m: Int) -> String { String(format: "2026-11-28T10:%02d:00.000Z", m) }
        let rows: [Row] = [
            ("orch", "ORCHESTRATOR", at(1), nil, nil, root),                    // ältester, trotzdem Index 0
            ("a", "T3_SENTINEL Kurz und dann noch viel länger", at(50), nil, nil, root),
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
        // Wie in der App nur lesend öffnen. Zeit nach einem Aufwärmlauf prüfen, auch ohne bevorzugten Chat.
        func check(_ path: String, rows: [Row], expected: [String], name: StaticString) -> [T3Thread] {
            guard makeDB(path, rows: rows), case .success = T3Bridge.openThreads(dbPath: path) else {
                report(name, false, ""); return []
            }
            let start = ContinuousClock.now
            let result = T3Bridge.openThreads(dbPath: path)
            let elapsed = start.duration(to: .now)
            guard case .success(let list) = result else { report(name, false, ""); return [] }
            report(name, list.map(\.id) == expected && list.count <= T3Bridge.maxThreads
                   && list.allSatisfy { $0.shortTitle.count <= T3Bridge.shortTitleMax }
                   && elapsed < .milliseconds(20), "")
            return list
        }

        let list = check(path, rows: rows, expected: ["orch", "a", "woke", "b", "c"],
                         name: "T3-Chats: Priorität, Filter, fünf aktive Ziele, Kurztitel und Abfrage unter 20 ms")
        report("T3-Chats: gekürzter Markertitel aus der Testdatenbank",
               list.dropFirst().first?.shortTitle.hasPrefix("T3_SENTINEL") == true, "")
        report("T3-Chats: letztes offenes Ziel oder Rückfall auf Index 0",
               T3Bridge.initialIndex(list, lastID: "settled") == 0 && T3Bridge.initialIndex(list, lastID: "arch") == 0
               && T3Bridge.initialIndex(list, lastID: nil) == 0 && T3Bridge.initialIndex(list, lastID: "b") == 3, "")
        _ = check(dir.appendingPathComponent("normal.sqlite").path,
                  rows: [("x", "T3_SENTINEL", at(1), nil, nil, root), ("y", "Test", at(5), nil, nil, root)],
                  expected: ["y", "x"], name: "T3-Chats: ohne bevorzugtes Ziel nach Aktivität sortiert")
        _ = check(dir.appendingPathComponent("leer.sqlite").path, rows: [], expected: [],
                  name: "T3-Chats: keine offenen Ziele")

        let missing = dir.appendingPathComponent("fehlt.sqlite").path
        let absent = T3Bridge.openThreads(dbPath: missing)
        if case .failure(.open) = absent {
            report("T3-Chats: fehlende DB bleibt unangetastet", !FileManager.default.fileExists(atPath: missing), "")
        } else { report("T3-Chats: fehlende DB erkennen", false, "") }

        let invalid = dir.appendingPathComponent("ohne-schema.sqlite").path
        let created = FileManager.default.createFile(atPath: invalid, contents: Data())
        if created, case .failure(.query) = T3Bridge.openThreads(dbPath: invalid) {
            report("T3-Chats: fehlendes Schema erkannt", true, "")
        } else { report("T3-Chats: fehlendes Schema erkannt", false, "") }
    }

    private static func titles(_ report: Report) {
        let cases = ["ORCHESTRATOR", "[P1b · ACME] Roadmap 2027, Launch & Strategietage", "[Nachtlauf] SuperWispr v3 & Talk-to-Mac Voice-Stack",
                     "Umfang des 200-Dollar-Plans", "[Ben]", "Superkalifragilistischexpialigetisch-Langwort"]
        let short = cases.map(T3Bridge.shortTitle)
        let ok = short[0] == "ORCHESTRATOR" && short.allSatisfy { $0.count <= 22 } && !short[1].hasPrefix("[")
            && short[1].hasPrefix("Roadmap 2027") && short[1].hasSuffix("…") && short[3] == "Umfang des 200-Dollar…"
            && short[4] == "[Ben]" && !short[2].hasSuffix("&…")
        report("T3-Kurztitel ≤ 22 Zeichen, Klammer-Präfix weg, Kürzen an Wortgrenze", ok, "")
    }

    // MARK: Nachricht

    private static func format(_ report: Report) {
        var t3 = DictationContext(bundleID: "com.t3tools.t3code", appName: "T3 Code"); t3.windowTitle = "ORCHESTRATOR"
        t3.before = "CHATVERLAUF-1"
        let many = (0..<60).map { AppShotOCR.Line(text: "CHATVERLAUF-\($0)", box: CGRect(x: 0, y: Double($0) / 60, width: 0.5, height: 0.01)) }
        let chat = AppShotFixture.handover("Schau hier", AppShotFacts(ctx: t3, text: ["CHATVERLAUF-2"], ocr: many))
        let video = AppShotFixture.handover("Schau hier", AppShotFacts(ctx: t3, ocr: [.init(text: "SZENE 7", box: CGRect(x: 0, y: 0, width: 0.2, height: 0.05))]))
        report("T3 Code vorne: App und Chat-Titel gehen mit, der Chatverlauf nie doppelt, wenig Text im Bild (Video) schon",
               chat.message.contains("T3 Code, Chat „ORCHESTRATOR“") && !(chat.message + chat.document).contains("CHATVERLAUF")
               && video.document.contains("SZENE 7"), "")
        var safari = DictationContext(bundleID: "com.apple.Safari", appName: "Safari")
        safari.windowTitle = String(repeating: "Lang ", count: 40); safari.domain = "localhost"
        let long = AppShotFixture.handover("x", AppShotFacts(ctx: safari)).message
        report("App-Shot-Nachricht: Text zuerst, Titel gekürzt", long.hasPrefix("x\n") && long.contains("…“, localhost") && long.count < 320, "")
    }

    // MARK: Ablage

    private static func screenshot(_ dir: URL, _ report: Report) async {
        let shots = dir.appendingPathComponent("captures", isDirectory: true)
        let denied = await AppShotPhoto.take(.init(), excluded: [], preflight: { false })
        var isDenied = false
        if case .failure(.denied) = denied { isDenied = true }
        report("Foto ohne Freigabe: sofort abgelehnt, kein Dialog, keine Datei", isDenied && !FileManager.default.fileExists(atPath: shots.path), "")
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        for i in 0..<25 {
            let day = String(format: "202611%02d-120000-AAAA", i + 1)
            FileManager.default.createFile(atPath: shots.appendingPathComponent("shot-\(day).png").path, contents: Data())
            try? FileManager.default.createDirectory(at: shots.appendingPathComponent("appshot-\(day)"), withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: shots.appendingPathComponent("anderes.txt").path, contents: Data())
        T3Bridge.prune(dir: shots)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: shots.path)) ?? []
        func kept(_ p: String) -> Bool {
            let l = left.filter { $0.hasPrefix(p) }
            return l.count == 20 && l.contains { $0.contains("20261125") } && !l.contains { $0.contains("20261105") }
        }
        report("App-Shots: nur die neuesten 20 bleiben (auch alte Einzelfotos), fremde Dateien bleiben",
               kept("shot-") && kept("appshot-") && left.contains("anderes.txt"), "")
    }

    // MARK: Senden (Attrappe der CLI)

    private static func script(_ dir: URL, _ name: String, _ body: String) -> String {
        let url = dir.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private static func cli(_ dir: URL, _ report: Report) async {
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
}
