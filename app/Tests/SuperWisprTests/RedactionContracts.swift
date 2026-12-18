@testable import SuperWispr
import AppKit
import Foundation
import TellCore
import TellMeetings
import TellClips

/// Was Tell nie weitergibt: gesperrte Dateien, Secrets im Git-Diff, Tokens, Passwortfelder, geschwärzte Bildbereiche und deren Text.
@MainActor
enum RedactionContracts {
    typealias Report = (String, Bool, String) -> Void

    static func run(report: Report) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tell-contract-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = realpath(base.path, nil).map { p in defer { free(p) }; return URL(fileURLWithPath: String(cString: p), isDirectory: true) } ?? base
        if let repo = makeFixtureRepo(dir, report) {
            gitSafety(repo, report)
            editor(repo, report)
        }
        asideDiagnostics(dir, report)
        appShotRender(dir, report)
        appShotText(report)
    }

    private static func sh(_ path: String, _ args: [String]) -> String? {
        guard let r = DeepAppContext.runProcess(path, args, timeout: 5), r.status == 0 else { return nil }
        return r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeFixtureRepo(_ dir: URL, _ report: Report) -> URL? {
        let repo = dir.appendingPathComponent("fixture-repo", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
        func write(_ name: String, _ s: String) { try? s.write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        func git(_ args: [String]) -> Bool {
            sh("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                                "-c", "core.hooksPath=/dev/null", "-C", repo.path] + args) != nil
        }
        let body = (1...90).map { "let value\($0) = \($0)" }.joined(separator: "\n")
        write("app.swift", body + "\n")
        write(".env", "PLAIN=before\n")
        write("secrets.json", "{\"a\":\"before\"}\n")
        write("README.md", "# Titel\n\n## Abschnitt A\n\n```\n# kein Titel\n```\n\n### Abschnitt B\n")
        guard git(["init", "-q", "-b", "fixture-branch"]), git(["add", "-A"]), git(["commit", "-q", "-m", "fixture start"]) else {
            report("Tiefenkontext: Fixture-Repo", false, "git init/commit fehlgeschlagen")
            return nil
        }
        write("app.swift", body.replacingOccurrences(of: "let value50 = 50", with: "let value50 = 5000\nlet apiKey = \"diff-LEAK-1\"") + "\n")
        write(".env", "PLAIN=dotenv-LEAK-2\n")
        write("secrets.json", "{\"a\":\"json-LEAK-3\"}\n")
        write("neu.txt", "untracked\n")
        return repo
    }

    private static func gitSafety(_ repo: URL, _ report: Report) {
        // Feindliche Repo-Konfiguration: nichts davon darf ausgeführt werden
        let marker = repo.deletingLastPathComponent().appendingPathComponent("ausgefuehrt")
        let evil = repo.deletingLastPathComponent().appendingPathComponent("evil.sh")
        try? "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: evil, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evil.path)
        for key in ["diff.external", "core.fsmonitor"] {
            _ = sh("/usr/bin/git", ["-C", repo.path, "config", key, evil.path])
        }
        let index = repo.appendingPathComponent(".git/index")
        let before = try? Data(contentsOf: index)
        let info = DeepAppContext.gitInfo(forDirectory: repo.path)
        let diff = info?.diffSnippet ?? ""
        let all = "\(String(describing: info))"
        report("Tiefenkontext: Git-Diff ohne gesperrte Dateien und Secrets",
               info?.branch == "fixture-branch" && info?.head?.hasSuffix("fixture start") == true && info?.changedCount == 4
               && diff.contains("+let value50 = 5000") && !all.contains("LEAK") && diff.contains("[REDACTED]")
               && info?.diffStat?.contains("app.swift") == true && diff.components(separatedBy: "\n").count <= 50 && diff.count <= 3_000,
               "changed=\(info?.changedCount ?? -1), diff \(diff.count) Zeichen")
        report("Tiefenkontext: Git nur lesend (kein diff.external/fsmonitor, Index unverändert)",
               !FileManager.default.fileExists(atPath: marker.path) && before != nil && before == (try? Data(contentsOf: index)), "")
        let envOnly = DeepAppContext.gitInfo(forDirectory: repo.path, activeFile: repo.appendingPathComponent(".env").path)
        let scoped = DeepAppContext.gitInfo(forDirectory: repo.path, activeFile: repo.appendingPathComponent("app.swift").path)
        report("Tiefenkontext: Diff folgt aktiver Datei, nie einer gesperrten",
               envOnly?.diffSnippet == nil && scoped?.diffSnippet?.contains("app.swift") == true, "")
        report("Tiefenkontext: Ordner ohne Repo → nil", DeepAppContext.gitInfo(forDirectory: "/") == nil, "")
    }

    private static func timed(_ body: () -> DeepAppSnapshot?) -> (DeepAppSnapshot?, Double) {
        let t0 = Date()
        let r = body()
        return (r, Date().timeIntervalSince(t0) * 1000)
    }

    private static func editor(_ repo: URL, _ report: Report) {
        var ctx = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        ctx.documentPath = repo.appendingPathComponent("app.swift").path
        ctx.repoRoot = repo.path
        ctx.before = "let value69 = 69\nlet value70 = "
        ctx.after = "70\nlet value71 = 71"
        let (snap, ms) = timed { DeepAppContext.capture(app: nil, ctx: ctx) }
        let lines = snap?.fileSnippet?.components(separatedBy: "\n") ?? []
        // Zeile 50 wurde im Fixture durch zwei Zeilen ersetzt: `value70` steht in Zeile 71
        report("Tiefenkontext: Editor mit Cursorzeile und Ausschnitt",
               snap?.kind == "Editor" && snap?.cursorLine == 71 && lines.count == 35 && lines.contains("71: let value70 = 70"),
               String(format: "Zeile %d, %d Zeilen, %.0f ms · %@", snap?.cursorLine ?? -1, lines.count, ms, snap?.compactSummary ?? "-"))

        var env = ctx
        env.documentPath = repo.appendingPathComponent(".env").path
        env.before = nil; env.after = nil
        let locked = DeepAppContext.capture(app: nil, ctx: env)
        report("Tiefenkontext: .env geöffnet → kein Inhalt, kein Diff",
               locked != nil && locked?.fileSnippet == nil && locked?.gitDiffSnippet == nil && !"\(String(describing: locked))".contains("LEAK"), "")

        var md = DictationContext(bundleID: "md.obsidian", appName: "Obsidian")
        md.documentPath = repo.appendingPathComponent("README.md").path
        let note = DeepAppContext.capture(app: nil, ctx: md)
        report("Tiefenkontext: Obsidian mit Überschriften (ohne Code-Block-Zeilen)",
               note?.kind == "Obsidian" && note?.extraNotes.contains("Überschriften: # Titel | ## Abschnitt A | ### Abschnitt B") == true
               && note?.fileSnippet?.hasPrefix("1: # Titel") == true && note?.cursorLine == nil, "\(note?.extraNotes ?? [])")

        var secure = ctx
        secure.secure = true
        report("Tiefenkontext: Passwortfeld und T3 selbst → nil",
               DeepAppContext.capture(app: nil, ctx: secure) == nil
               && DeepAppContext.capture(app: nil, ctx: DictationContext(bundleID: "com.t3tools.t3code")) == nil
               && DeepAppContext.capture(app: nil, ctx: DictationContext(bundleID: "com.apple.mail")) == nil, "")
    }

    /// Nutzdaten wie aus der Seite, absichtlich ungesäubert: Swift muss alles selbst bereinigen.
    private static let asidePayload = #"""
        {"url":"http://127.0.0.1:8080/path?token=abc#frag","title":"Board ?x=1",
         "consoleErrors":["Fetch https://api.example.com/v1/x?token=TOPSECRET1 failed","Authorization: Bearer TOPSECRET2abcdef","Zeile eins\n## Zeile zwei"],
         "networkErrors":["500 https://youtube.com/youtubei/v1/browse?auth=SAPISIDHASH_TOPSECRET3","FAILED /api/bar?sig=TOPSECRET4","500 https://youtube.com/youtubei/v1/browse?auth=TOPSECRET5","kein Netzwerk-Eintrag"],
         "alertBanners":["Speichern fehlgeschlagen (session_id=TOPSECRET6)"]}
        """#

    private static func asideDiagnostics(_ dir: URL, _ report: Report) {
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
        let (msg, body) = AppShotFixture.handover("Fix das", AppShotFacts(ctx: ctx))
        report("Aside: Fehler in der Nachricht, Abschnitt im Dokument, nirgends Query oder Token, Seitentext einzeilig",
               msg.hasPrefix("Fix das\n") && msg.contains("Speichern fehlgeschlagen")
               && body.contains("- 500 https://youtube.com/youtubei/v1/browse\n") == false
               && body.contains("500 https://youtube.com/youtubei/v1/browse") && body.contains("FAILED /api/bar")
               && body.contains("Zeile eins ## Zeile zwei")
               && !(body + msg).contains("TOPSECRET") && !(body + msg).contains("token=abc") && !(body + msg).contains("SAPISIDHASH"),
               msg.replacingOccurrences(of: "\n", with: "⏎"))
        report("Aside: URL/Domain/Titel nachgetragen, AX-Werte haben Vorrang", ctx.fullURL == "http://127.0.0.1:8080/path"
               && ctx.domain == "127.0.0.1" && ctx.windowTitle == "Board ?x=1", "\(ctx.fullURL ?? "-") · \(ctx.domain ?? "-") · \(ctx.windowTitle ?? "-")")

        var secure = ctx; secure.secure = true   // selbst mit gesetzter Diagnose
        var fresh = DictationContext(bundleID: AsideBridge.bundleID, appName: "Aside"); fresh.secure = true
        fresh.adopt(aside: diag)
        let sec = AppShotFixture.handover("Fix das", AppShotFacts(ctx: secure))
        report("Aside: Passwortfeld → keine Diagnose in Nachricht oder Dokument", secure.asideDiag != nil && sec.message == "Fix das"
               && sec.document.isEmpty && fresh.asideDiag == nil && fresh.fullURL == nil, sec.message)

        let many = parse(["url": "chrome://newtab", "consoleErrors": (1...15).map { "Fehler \($0) " + String(repeating: "x", count: 400) },
                          "networkErrors": (1...15).map { "404 https://a.de/\($0)" }, "alertBanners": (1...8).map { "Alert \($0) " + String(repeating: "y", count: 400) }])
        var quiet = DictationContext(bundleID: AsideBridge.bundleID, appName: "Aside")
        quiet.adopt(aside: AsideDiagnostics(pageURL: "https://example.com/"))
        report("Aside: Grenzen 10/10/5 und 240/200 Zeichen (neueste bleiben); ohne Fehler kein Fehler in der Nachricht",
               many?.consoleErrors.count == 10 && many?.consoleErrors.first?.hasPrefix("Fehler 6 ") == true
               && many?.consoleErrors.allSatisfy { $0.count == 240 } == true && many?.networkErrors.count == 10
               && many?.alertBanners.count == 5 && many?.alertBanners.allSatisfy { $0.count == 200 } == true && many?.pageURL == nil
               && quiet.asideDiag?.compactSummary == nil && AsideDiagnostics().isEmpty && AsideDiagnostics().markdownSection == nil
               && !AppShotFixture.handover("x", AppShotFacts(ctx: quiet)).message.contains("Fehler sichtbar"),
               "\(many?.consoleErrors.count ?? -1)/\(many?.networkErrors.count ?? -1)/\(many?.alertBanners.count ?? -1)")
        report("Aside: Bundle-Erkennung", AsideBridge.isAsideBundle("at.studio.AsideBrowser") && !AsideBridge.isAsideBundle("com.apple.Safari")
               && !AsideBridge.isAsideBundle(nil), "")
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

    private static func appShotRender(_ dir: URL, _ report: Report) {
        let bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        let source = striped(1400, 900)
        let secretArea = CGRect(x: 120, y: 120, width: 360, height: 80)
        let photo = AppShotPhoto(image: source, bounds: bounds, isWindow: true)
        func raster(_ f: AppShotRender.File?) -> Raster? { f.flatMap { NSBitmapImageRep(data: $0.data)?.cgImage }.map(Raster.init) }
        func mode(_ url: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue }
        func files(_ d: AppShotDrawing, bounds b: CGRect = CGRect(x: 0, y: 0, width: 1400, height: 900), mouse: CGPoint? = nil, zoom: Bool = true) -> [AppShotRender.File] {
            var p = photo; p.bounds = b
            return AppShotRender.files(number: 1, base: AppShotRender.base(p, blurs: d.blurRects), bounds: b, drawing: d, mouse: mouse, zoom: zoom)
        }
        let blur = AppShotDrawing.Mark.blur(CGRect(x: 100, y: 100, width: 400, height: 120))
        let d = AppShotDrawing(marks: [blur, .rect(CGRect(x: 800, y: 500, width: 160, height: 90))], numbersAll: true)
        let one = files(d)
        let originalEdges = Raster(source).edges(secretArea)
        let main = raster(one.first)
        let folder = AppShotFolder.create(in: dir.appendingPathComponent("captures"))
        let urls = folder.map { f in one.compactMap { AppShotFolder.write($0, to: f) } } ?? []
        report("App-Shot-Bild: verpixelt + markiert in voller Auflösung, Ausschnitt als eigene Datei, Ordner 0700, Dateien 0600",
               one.map(\.name) == ["Bild-1.png", "Bild-1-Ausschnitte.png"] && main?.width == 1400
               && (main?.edges(secretArea) ?? .max) < originalEdges / 10 && main?.isVermilion(880, 500) == true
               && urls.count == 2 && urls.allSatisfy { mode($0) == 0o600 } && folder.map(mode) == 0o700,
               "\(main?.width ?? 0)×\(main?.height ?? 0), Kanten \(originalEdges) → \(main?.edges(secretArea) ?? -1)")

        let mouse = CGPoint(x: 1000, y: 700)
        let quiet = files(AppShotDrawing(marks: [blur], numbersAll: true), mouse: mouse), ring = files(.init(numbersAll: true), mouse: mouse)
        let untouched = Raster(source).rgb(1000, 686)
        report("App-Shot-Bild: Ausschnitt abschaltbar; nur Blur → kein Ausschnitt, kein Mausring; ohne Markierung Mausring",
               files(d, zoom: false).count == 1 && quiet.count == 1 && raster(quiet.first).map { $0.rgb(1000, 686) == untouched } == true
               && raster(ring.first)?.isVermilion(1000, 686) == true, "")

        let wrong = raster(files(d, bounds: CGRect(x: 0, y: 0, width: 1400, height: 860)).first), none = raster(files(d, bounds: .zero).first)
        // Der Streifen „Bild 1“ unter dem Foto ist von Tell und enthält keine Pixel des Fotos
        func blackPhoto(_ r: Raster?) -> Bool {
            guard let r else { return false }
            return stride(from: 0, to: 890 * r.width * 4, by: 4).allSatisfy { r.data[$0] == 0 && r.data[$0 + 1] == 0 && r.data[$0 + 2] == 0 }
        }
        report("App-Shot-Bild fail-closed: falsche/fehlende Bezugsfläche → Foto ganz schwarz",
               blackPhoto(wrong) && blackPhoto(none) && AppShotRender.trustedBounds(bounds, width: 2800, height: 1800) == bounds
               && AppShotRender.trustedBounds(bounds, width: 2800, height: 1790) == nil, "")
    }

    private static func appShotText(_ report: Report) {
        var web = DictationContext(bundleID: "com.google.Chrome", appName: "Google Chrome")
        web.windowTitle = "Board"
        web.fullURL = "https://alex:test-password-placeholder@app.example.com/board?token=test-token-placeholder&auth=SAPISIDHASH_999abc#access_token=zzz"
        let w = AppShotFixture.handover("Schau", AppShotFacts(ctx: web))
        report("App-Shot-Adresse: Nachricht und Dokument nur ohne Query, Fragment, Zugangsdaten und Tokens",
               w.message.contains("Google Chrome, „Board“, https://app.example.com/board\n")
               && w.document.contains("- Adresse: https://app.example.com/board\n")
               && !["test-token-placeholder", "SAPISIDHASH", "test-password-placeholder", "token=", "zzz"].contains(where: (w.message + w.document).contains), w.message)

        var deep = DeepAppSnapshot(kind: "Editor")
        deep.activeFile = "/x/app.swift"; deep.gitBranch = "master"
        var rich = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        rich.deepContext = deep
        var secure = rich; secure.secure = true
        let r = AppShotFixture.handover("Fix das", AppShotFacts(ctx: rich)), s = AppShotFixture.handover("x", AppShotFacts(ctx: secure))
        report("App-Shot-Kontext: Datei und Branch in der Nachricht, Tiefenkontext im Dokument; nie bei Passwortfeld",
               r.message.contains("Xcode, /x/app.swift, Branch master") && r.document.contains("### Aus der App (Editor)")
               && s.message == "x" && s.document.isEmpty, r.message.replacingOccurrences(of: "\n", with: "⏎"))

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
        var facts = AppShotFacts(ctx: ctx, media: ["Video über \(name)"], text: ["Kundin \(name)", "Speichern", mail],
                                 ocr: [.init(text: "Frau \(name)", box: CGRect(x: 0, y: 0, width: 0.1, height: 0.1))])
        facts = AppShotMessage.protect(facts, .init(texts: [name, mail]))
        ctx = facts.ctx
        let h = AppShotFixture.handover("Fix", facts)
        let all = "\(facts)" + h.message + h.document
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
}
