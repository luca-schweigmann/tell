import AppKit
import CoreGraphics
import Foundation
import SQLite3

/// Ein offener T3-Code-Chat als Ziel für „Direkt an T3“.
struct T3Thread: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var shortTitle: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
        self.shortTitle = T3Bridge.shortTitle(title)
    }
}

/// „Direkt an T3“ ohne UI: Chats lesen (nur lesend aus T3s SQLite), Nachricht formatieren, Bildschirmfoto, Senden per `t3`-CLI.
/// Alles außer `capture`/`send` ist rein und im Selftest prüfbar.
enum T3Bridge {
    static let orchestratorTitle = "ORCHESTRATOR"
    static let maxThreads = 5
    static let shortTitleMax = 22
    static let lastThreadKey = "t3LastThreadID"

    static var defaultDBPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/statev2.sqlite").path
    }
    static let appPaths = ["/Applications/T3 Code (Nightly).app", "/Applications/T3 Code.app"]
    /// T3 Code auf diesem Mac? (App installiert oder Chat-Datenbank vorhanden)
    static var isT3Installed: Bool { isInstalled(appPaths: appPaths, dbPath: defaultDBPath) }
    static func isInstalled(appPaths: [String], dbPath: String) -> Bool {
        (appPaths + [dbPath]).contains { FileManager.default.fileExists(atPath: $0) }
    }
    static var defaultEnvIDPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/environment-id").path
    }
    /// T3 Code prüft Prompt-Links auf höchstens 8.000 Zeichen; etwas Puffer lassen.
    static let composerMaxPromptChars = 7_900

    // MARK: Chats (read-only SQLite)

    enum DiscoveryError: Error, Equatable, CustomStringConvertible {
        case open(String), query(String)
        var description: String {
            switch self {
            case .open(let m): return "T3-Datenbank nicht lesbar: \(m)"
            case .query(let m): return "T3-Abfrage fehlgeschlagen: \(m)"
            }
        }
    }

    /// Offene Haupt-Chats: nicht archiviert/gelöscht, keine Subagenten/Delegationen/Kind-Chats, nicht erledigt, nicht schlummernd.
    /// ORCHESTRATOR immer zuerst (auch wenn erledigt/schlummernd, nie wenn archiviert), dann die zuletzt aktiven; höchstens 5.
    static let discoverySQL = """
        SELECT thread_id, title FROM (
          SELECT thread_id, title, updated_at,
                 CASE WHEN json_valid(payload_json) THEN payload_json ELSE '{}' END AS p
          FROM orchestration_v2_projection_threads
          WHERE archived_at IS NULL AND deleted_at IS NULL
            AND thread_id NOT LIKE 'thread:delegated-task:%' AND thread_id NOT LIKE 'thread:subagent:%'
        )
        WHERE json_extract(p, '$.parentThreadId') IS NULL
          AND json_extract(p, '$.lineage.parentThreadId') IS NULL
          AND (title = 'ORCHESTRATOR' OR (
                json_extract(p, '$.settledAt') IS NULL
            AND (json_extract(p, '$.snoozedUntil') IS NULL
                 OR json_extract(p, '$.snoozedUntil') <= strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))))
        ORDER BY (title = 'ORCHESTRATOR') DESC, updated_at DESC
        LIMIT 5
        """

    /// Nur lesend (`mode=ro`, Busy-Timeout 150 ms); WAL-Inhalte werden mitgelesen.
    static func openThreads(dbPath: String = defaultDBPath) -> Result<[T3Thread], DiscoveryError> {
        guard FileManager.default.fileExists(atPath: dbPath) else { return .failure(.open("nicht gefunden")) }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        let encoded = dbPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? dbPath
        var db: OpaquePointer?
        let rc = sqlite3_open_v2("file:\(encoded)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close_v2(db) }
        guard rc == SQLITE_OK, let db else {
            return .failure(.open(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Code \(rc)"))
        }
        sqlite3_busy_timeout(db, 150)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, discoverySQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return .failure(.query(String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [T3Thread] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return .failure(.query(String(cString: sqlite3_errmsg(db)))) }
            guard let idC = sqlite3_column_text(stmt, 0), let titleC = sqlite3_column_text(stmt, 1) else { continue }
            let title = String(cString: titleC)
            // nur ein ORCHESTRATOR (der zuletzt aktive), Rest nach Aktivität
            if title == orchestratorTitle, out.contains(where: { $0.title == orchestratorTitle }) { continue }
            out.append(T3Thread(id: String(cString: idC), title: title))
        }
        return .success(Array(out.prefix(maxThreads)))
    }

    /// Start-Ziel: zuletzt gewählter Chat, wenn er noch offen ist, sonst ORCHESTRATOR (Index 0).
    static func initialIndex(_ threads: [T3Thread], lastID: String?) -> Int {
        guard let lastID, let i = threads.firstIndex(where: { $0.id == lastID }) else { return 0 }
        return i
    }

    /// Kurztitel für den Chip (≤ 22 Zeichen): Klammer-Präfix wie „[P1 · ACME]“ weg, dann an Wortgrenze kürzen.
    static func shortTitle(_ title: String) -> String {
        var t = title.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
            let rest = t[t.index(after: close)...].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { t = rest }
        }
        if t.isEmpty { return "Chat" }
        guard t.count > shortTitleMax else { return t }
        var cut = String(t.prefix(shortTitleMax - 1))
        let boundary: (Character) -> Bool = { $0 == " " || $0 == "-" }
        let next = t[t.index(t.startIndex, offsetBy: shortTitleMax - 1)]
        // mitten im Wort: bis zur letzten Wortgrenze zurück (nicht zu kurz)
        if !boundary(next), let sp = cut.lastIndex(where: boundary), cut.distance(from: cut.startIndex, to: sp) >= 8 {
            cut = String(cut[..<sp])
        }
        cut = cut.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:·&-–—/|+"))
        return cut + "…"
    }

    // MARK: Nachricht (Option 2: App-/Fenster-Kontext)

    static func isT3App(_ bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased() else { return false }
        return b.contains("t3code") || b.contains("t3-code")
    }

    /// Einzeiliger Kontext-Kopf, z. B. `[Kontext: Safari · "Dashboard" (localhost)]`.
    /// nil: kein Kontext, Passwortfeld/Secure Input, oder T3 Code selbst ist vorne.
    static func contextHeader(_ ctx: DictationContext?) -> String? {
        guard let ctx, !ctx.secure, !isT3App(ctx.bundleID) else { return nil }
        let app = clean(ctx.appName ?? "")
        guard !app.isEmpty else { return nil }
        var parts = app
        if let title = ctx.windowTitle.map(clean), !title.isEmpty, title != app {
            let t = title.count > 80 ? String(title.prefix(79)).trimmingCharacters(in: .whitespaces) + "…" : title
            parts += " · \"\(t)\""
        }
        if let u = safeURL(ctx).map(clean), !u.isEmpty {
            let short = u.count > 120 ? String(u.prefix(119)) + "…" : u
            parts += " (\(short))"
        } else if let d = ctx.domain.map(clean), !d.isEmpty {
            parts += " (\(d))"
        } else if let doc = ctx.documentPath, !doc.isEmpty {
            let name = URL(fileURLWithPath: doc).lastPathComponent
            if !name.isEmpty, !(ctx.windowTitle ?? "").contains(name) { parts += " (\(name))" }
        }
        return "[Kontext: \(parts)]"
    }

    static func formatMessage(text: String, context: DictationContext?, screenshotPath: String?,
                              contextPacketPath: String? = nil) -> String {
        var blocks: [String] = []
        if let h = contextHeader(context) { blocks.append(h) }
        if let ctx = context, !ctx.secure, !isT3App(ctx.bundleID) {
            if !ctx.markedTargets.isEmpty {
                let list = ctx.markedTargets.compactMap { m in m.target.summary.map { "\(m.tag) = \($0)" } }
                if !list.isEmpty { blocks.append("[Markiert im Bild: \(list.joined(separator: " · "))]") }
            } else if let mouse = ctx.mouseTarget?.summary {
                blocks.append("[Maus: \(mouse)]")
            }
            if let asideSummary = ctx.asideDiag?.compactSummary { blocks.append(asideSummary) }
            if let deepSummary = ctx.deepContext?.compactSummary { blocks.append(deepSummary) }
        }
        if let ctx = context, !ctx.secure, !isT3App(ctx.bundleID),
           let sel = ctx.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            let clipped = sel.count > 800 ? String(sel.prefix(799)).trimmingCharacters(in: .whitespacesAndNewlines) + "…" : sel
            blocks.append("[Auswahl]\n\(clipped)\n[/Auswahl]")
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { blocks.append(body) }
        var msg = blocks.joined(separator: "\n")
        if let cp = contextPacketPath, !cp.isEmpty {
            msg += "\n\nApp-Shot-Kontext (URL/Datei/Maus/Fenstertext, bei Bedarf mit read_file): \(cp)"
        }
        if let p = screenshotPath, !p.isEmpty { msg += "\n\nScreenshot (bitte mit read_file ansehen): \(p)" }
        return msg
    }

    /// Schreibt das strukturierte App-Shot-Kontextpaket (URL, geöffnete Datei/Repo, Mausziel, Auswahl, AX-Fenstertext) lokal
    /// nach `captures/appshot-*.md` (0600, max. 20 behalten). Nie für Passwortfelder oder T3 Code selbst.
    static func writeContextPacket(context: DictationContext?, screenshotPath: String?, extraFramePaths: [String] = [],
                                   zoomPath: String? = nil, dir: URL = capturesDir) -> URL? {
        guard let ctx = context, !ctx.secure, !isT3App(ctx.bundleID) else { return nil }
        let hasRich = !(ctx.fullURL ?? "").isEmpty || !(ctx.documentPath ?? "").isEmpty
            || !(ctx.screenSnippet ?? "").isEmpty || !(ctx.selectedText ?? "").isEmpty
            || ctx.mouseTarget?.summary != nil || !ctx.markedTargets.isEmpty || ctx.asideDiag?.isEmpty == false
            || ctx.deepContext?.isEmpty == false || !extraFramePaths.isEmpty || zoomPath != nil
        guard hasRich else { return nil }
        var lines = ["# App-Shot-Kontext", ""]
        if let app = ctx.appName, !app.isEmpty { lines.append("- **App:** \(clean(app))") }
        if let bid = ctx.bundleID, !bid.isEmpty { lines.append("- **Bundle-ID:** `\(bid)`") }
        if let title = ctx.windowTitle, !title.isEmpty { lines.append("- **Fenster:** \(clean(title))") }
        if let url = safeURL(ctx), !url.isEmpty { lines.append("- **URL:** \(url)") }
        else if let dom = ctx.domain, !dom.isEmpty { lines.append("- **Domain:** \(dom)") }
        if let doc = ctx.documentPath, !doc.isEmpty { lines.append("- **Geöffnete Datei:** `\(doc)`") }
        if let repo = ctx.repoRoot, !repo.isEmpty { lines.append("- **Git-Repo:** `\(repo)`") }
        if let mt = ctx.mouseTarget {
            if let s = mt.summary { lines.append("- **Maus beim Start:** \(s)") }
            lines.append("- **Maus-Koordinaten (global):** x=\(Int(mt.cgPoint.x.rounded())), y=\(Int(mt.cgPoint.y.rounded()))")
        }
        if let shot = screenshotPath, !shot.isEmpty { lines.append("- **Screenshot:** `\(shot)`") }
        if let zoomPath { lines.append("- **Detail-Lupe (2×):** `\(zoomPath)`") }
        if !extraFramePaths.isEmpty {
            lines += ["", "## Multi-Frame (Vorher / Nachher)", ""]
            lines += extraFramePaths.map { "- `\($0)`" }
        }
        if !ctx.markedTargets.isEmpty {
            lines += ["", "## Im Bild markierte Elemente (Live-Stift & Pins)", ""]
            for m in ctx.markedTargets {
                if let s = m.target.summary { lines.append("- **\(m.tag):** \(s)") }
            }
        }
        if let sel = ctx.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            lines += ["", "## Markierter Text", "", sel]
        }
        if let snip = ctx.screenSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snip.isEmpty {
            lines += ["", "## Sichtbarer Fenster- & Seiten-Text (Accessibility)", "", snip]
        }
        if let aside = ctx.asideDiag?.markdownSection { lines += ["", aside] }
        if let deep = ctx.deepContext?.markdownSection { lines += ["", deep] }
        let content = lines.joined(separator: "\n") + "\n"
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let url = dir.appendingPathComponent(packetName())
            try content.write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            prune(dir: dir)
            return url
        } catch {
            return nil
        }
    }

    /// Browser-Adressen verlassen die App nur ohne Query, Fragment, Zugangsdaten und Tokens.
    private static func safeURL(_ ctx: DictationContext) -> String? {
        ctx.fullURL.map(AsideBridge.sanitizeURL)
    }

    static func packetName(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "appshot-\(f.string(from: date))-\(String(format: "%04X", UInt16.random(in: 0...UInt16.max))).md"
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "'").components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Bildschirmfoto (Option 2)

    enum ShotResult: Equatable, Sendable {
        case saved(URL)
        /// Bildschirmaufnahme nicht erlaubt: nie mitten im Diktat einen Systemdialog auslösen
        case screenRecordingDenied
        case failed(String)
    }

    static let keepShots = 20

    static var capturesDir: URL { SuperWisprHome.url.appendingPathComponent("data/captures", isDirectory: true) }

    static func shotName(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "shot-\(f.string(from: date))-\(String(format: "%04X", UInt16.random(in: 0...UInt16.max))).png"
    }

    /// Bildschirm mit der Maus (dort schaut Luca hin), in globalen CG-Koordinaten (oben links) für `screencapture -R`.
    @MainActor static func activeDisplayRect(mouse: NSPoint = NSEvent.mouseLocation) -> CGRect? {
        let screens = NSScreen.screens
        let screen = screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let n = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDisplayBounds(CGDirectDisplayID(n.uint32Value))
    }

    /// Aktives Fenster (`-l <windowID> -o -x`) oder Bildschirm (`-x -R ...`), still, ~60 ms.
    /// Schlägt das Fensterfoto fehl (Fenster geschlossen/verdeckt), automatischer Rückfall auf den aktiven Monitor.
    /// Ohne Freigabe sofort `.screenRecordingDenied` (kein Systemdialog mitten im Diktat).
    /// `onWindowFallback`: wird gerufen, wenn statt des Fensters doch `rect` aufgenommen wird (andere Bezugsfläche).
    static func capture(rect: CGRect?, windowID: CGWindowID? = nil, dir: URL = capturesDir,
                        preflight: @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
                        onWindowFallback: (@Sendable () -> Void)? = nil) async -> ShotResult {
        guard preflight() else { return .screenRecordingDenied }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        } catch { return .failed("Ordner: \(error.localizedDescription)") }
        let url = dir.appendingPathComponent(shotName())
        if let windowID {
            let wr = await run("/usr/sbin/screencapture", ["-l", "\(windowID)", "-o", "-x", "-t", "png", url.path], stdin: nil, timeout: 5)
            if wr.status == 0, fm.fileExists(atPath: url.path) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                prune(dir: dir)
                return .saved(url)
            }
            try? fm.removeItem(at: url)
            onWindowFallback?()
        }
        var args = ["-x", "-t", "png"]
        if let r = rect?.integral, r.width > 0, r.height > 0 {
            args += ["-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))"]
        } else {
            args += ["-m"]   // Hauptbildschirm statt aller Bildschirme
        }
        args.append(url.path)
        let r = await run("/usr/sbin/screencapture", args, stdin: nil, timeout: 5)
        guard r.status == 0, fm.fileExists(atPath: url.path) else {
            try? fm.removeItem(at: url)
            return .failed(r.stderr.isEmpty ? "screencapture \(r.status)" : r.stderr)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        prune(dir: dir)
        return .saved(url)
    }

    /// Zeichnet einen dezenten Vermilion-Fokusring an der exakten Mausposition in das aufgenommene PNG,
    /// damit sowohl Luca als auch der Agent sofort sehen, worauf gezeigt wurde.
    static func annotateCursor(pngURL: URL, captureBounds: CGRect?, mouseCG: CGPoint?) -> Data? {
        guard let raw = try? Data(contentsOf: pngURL) else { return nil }
        guard let bounds = captureBounds, let mouse = mouseCG,
              bounds.width > 0, bounds.height > 0, bounds.contains(mouse),
              let rep = NSBitmapImageRep(data: raw), let cgImg = rep.cgImage else { return raw }
        let pw = CGFloat(cgImg.width), ph = CGFloat(cgImg.height)
        let sx = pw / bounds.width, sy = ph / bounds.height
        let cx = (mouse.x - bounds.minX) * sx
        // CGContext hat Ursprung unten links, CG-Screen-Koordinaten oben links
        let cy = ph - (mouse.y - bounds.minY) * sy
        let scale = max(1, min(sx, sy))
        guard let ctx = CGContext(data: nil, width: cgImg.width, height: cgImg.height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return raw }
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        // Weicher Halo
        let rHalo = 18 * scale
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.34, blue: 0.20, alpha: 0.18))
        ctx.fillEllipse(in: CGRect(x: cx - rHalo, y: cy - rHalo, width: rHalo * 2, height: rHalo * 2))
        // Klarer Ring + weißer Kontrast-Außenrand (auf hellen und dunklen UIs sofort lesbar)
        let rRing = 14 * scale
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.90))
        ctx.setLineWidth(4.0 * scale)
        ctx.strokeEllipse(in: CGRect(x: cx - rRing, y: cy - rRing, width: rRing * 2, height: rRing * 2))
        ctx.setStrokeColor(CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.96))
        ctx.setLineWidth(2.4 * scale)
        ctx.strokeEllipse(in: CGRect(x: cx - rRing, y: cy - rRing, width: rRing * 2, height: rRing * 2))
        // Feiner Mittelpunkt
        let rDot = 3.2 * scale
        ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: cx - rDot, y: cy - rDot, width: rDot * 2, height: rDot * 2))
        guard let outImg = ctx.makeImage(),
              let png = NSBitmapImageRep(cgImage: outImg).representation(using: .png, properties: [:]) else { return raw }
        try? png.write(to: pngURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pngURL.path)
        return png
    }

    /// Nur die neuesten 20 Bildschirmfotos und 20 Kontextpakete bleiben.
    static func prune(dir: URL = capturesDir, keep: Int = keepShots) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let shots = files.filter { $0.lastPathComponent.hasPrefix("shot-") && $0.pathExtension == "png" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }   // Name enthält Datum+Uhrzeit
        for f in shots.dropFirst(keep) { try? fm.removeItem(at: f) }
        let packets = files.filter { $0.lastPathComponent.hasPrefix("appshot-") && $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for f in packets.dropFirst(keep) { try? fm.removeItem(at: f) }
    }

    // MARK: In den T3-Composer legen (offizieller t3code://-Deep-Link, sendet nicht)

    enum ComposerResult: Equatable, Sendable {
        case opened
        case openedClipboardOnly
        case error(String)
    }

    static func environmentID(path: String = defaultEnvIDPath) -> String? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// Baut `t3code://threads/<envID>/<threadID>?prompt=<encoded>`.
    /// Kodiert `+` explizit als `%2B`, da T3 Codes JS-`URLSearchParams` ein rohes `+` sonst als Leerzeichen liest.
    static func composerURL(envID: String, threadID: String, prompt: String?) -> URL? {
        guard !envID.isEmpty, !threadID.isEmpty else { return nil }
        var pathAllowed = CharacterSet.urlPathAllowed
        pathAllowed.remove(charactersIn: "/?#")
        guard let encEnv = envID.addingPercentEncoding(withAllowedCharacters: pathAllowed),
              let encThread = threadID.addingPercentEncoding(withAllowedCharacters: pathAllowed) else { return nil }
        var comps = URLComponents()
        comps.scheme = "t3code"
        comps.host = "threads"
        comps.percentEncodedPath = "/\(encEnv)/\(encThread)"
        if let prompt, !prompt.isEmpty {
            var qAllowed = CharacterSet.urlQueryAllowed
            qAllowed.remove(charactersIn: "+&=#%")
            guard let encPrompt = prompt.addingPercentEncoding(withAllowedCharacters: qAllowed) else { return nil }
            comps.percentEncodedQuery = "prompt=\(encPrompt)"
        }
        return comps.url
    }

    @MainActor
    static func openInComposer(threadID: String, message: String, envID: String? = environmentID(),
                               openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> ComposerResult {
        guard let envID, !envID.isEmpty else { return .error("T3-Environment-ID nicht gefunden") }
        let tooLong = message.count > composerMaxPromptChars
        guard let url = composerURL(envID: envID, threadID: threadID, prompt: tooLong ? nil : message) else {
            return .error("T3-Link konnte nicht gebaut werden")
        }
        guard openURL(url) else { return .error("T3 Code konnte den Link nicht öffnen") }
        return tooLong ? .openedClipboardOnly : .opened
    }

    /// Wartet kurz, bis T3 Code nach dem Deep-Link vorne ist + Composer bereit steht, und fügt das PNG per ⌘V
    /// als sichtbares Bild-Attachment in den Composer ein. Danach landet `restoreText` (falls gesetzt) ohne
    /// Transient-Marker auf dem Pasteboard für Raycast Clipboard History.
    @MainActor
    @discardableResult
    static func pasteImageIntoT3Composer(pngURL: URL, restoreText: String?) async -> Bool {
        guard Paster.accessibilityTrusted, let png = try? Data(contentsOf: pngURL), !png.isEmpty else {
            if let restoreText { _ = Paster.write(restoreText, to: NSPasteboard.general, transient: false) }
            return false
        }
        // Bis zu 1,0 s warten, bis T3 Code wirklich vorne ist
        let deadline = Date().addingTimeInterval(1.0)
        var t3Front = isT3App(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        while !t3Front, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(40))
            t3Front = isT3App(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        }
        guard t3Front else {
            if let restoreText { _ = Paster.write(restoreText, to: NSPasteboard.general, transient: false) }
            return false
        }
        // Kurz setzen lassen, damit React/TipTap den Thread geladen & den Composer fokussiert hat
        try? await Task.sleep(for: .milliseconds(280))
        let pb = NSPasteboard.general
        let initial = pb.changeCount
        let snap = restoreText == nil ? Paster.originalSnapshot(pb, count: initial) : nil
        guard isT3App(NSWorkspace.shared.frontmostApplication?.bundleIdentifier), pb.changeCount == initial else { return false }
        let ours = Paster.writeImage(png, to: pb, transient: true)
        guard ours >= 0, pb.changeCount == ours else { return false }
        Paster.sendCommandV()
        if let restoreText {
            try? await Task.sleep(for: .milliseconds(240))
            if pb.changeCount == ours { _ = Paster.write(restoreText, to: pb, transient: false) }
        } else if let snap {
            _ = await Paster.scheduleRestore(snap, to: pb, ours: ours, delayMs: 240).value
        }
        return true
    }

    // MARK: Senden über die offizielle T3-CLI

    enum SendResult: Equatable, Sendable {
        case ok
        case error(String)
    }

    static func cliPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let candidates = [home.appendingPathComponent(".local/bin/t3").path, home.appendingPathComponent(".t3/bin/t3").path,
                          "/opt/homebrew/bin/t3"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `t3 thread send <id> -`, Nachricht per stdin (UTF-8), Frist 15 s. Läuft nie auf dem Main-Thread.
    static func send(threadID: String, message: String, cli: String? = cliPath(), timeout: TimeInterval = 15) async -> SendResult {
        guard let cli else { return .error("t3-CLI nicht gefunden") }
        let r = await run(cli, ["thread", "send", threadID, "-"], stdin: Data(message.utf8), timeout: timeout)
        if r.timedOut { return .error("Zeitüberschreitung nach \(Int(timeout.rounded(.up))) s") }
        if r.status == 0 { return .ok }
        let last = r.stderr.split(separator: "\n").last.map(String.init) ?? ""
        return .error(last.isEmpty ? "t3 beendet mit \(r.status)" : String(last.prefix(200)))
    }

    struct RunResult: Sendable { var status: Int32; var stderr: String; var timedOut: Bool }

    /// Prozess abseits des Main-Actors starten, stdin schreiben + schließen, auf Ende oder Frist warten.
    static func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) async -> RunResult {
        await withCheckedContinuation { (cont: CheckedContinuation<RunResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                let errPipe = Pipe()
                p.standardError = errPipe
                p.standardOutput = FileHandle.nullDevice
                let inPipe = Pipe()
                p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
                let done = DispatchSemaphore(value: 0)
                p.terminationHandler = { _ in done.signal() }
                do { try p.run() } catch {
                    cont.resume(returning: RunResult(status: -1, stderr: error.localizedDescription, timedOut: false)); return
                }
                if let stdin {
                    // Asynchron schreiben: ein hängendes Kind blockiert so nie vor der Timeout-Frist.
                    let wh = inPipe.fileHandleForWriting
                    DispatchQueue.global(qos: .userInitiated).async {
                        try? wh.write(contentsOf: stdin)
                        try? wh.close()
                    }
                }
                // stderr parallel lesen, damit ein volles Pipe-Puffer den Prozess nie blockiert
                nonisolated(unsafe) var errData = Data()
                let reader = DispatchGroup()
                reader.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    reader.leave()
                }
                var timedOut = false
                if done.wait(timeout: .now() + timeout) == .timedOut {
                    timedOut = true
                    if stdin != nil { try? inPipe.fileHandleForWriting.close() }
                    p.terminate()
                    _ = done.wait(timeout: .now() + 1)
                }
                _ = reader.wait(timeout: .now() + 1)
                let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                cont.resume(returning: RunResult(status: timedOut ? -2 : p.terminationStatus, stderr: err, timedOut: timedOut))
            }
        }
    }
}
