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
        appShotPipeline(dir, report)
        appShotText(dir, report)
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

    private static func appShotPipeline(_ dir: URL, _ report: Report) {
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

    private static func appShotText(_ dir: URL, _ report: Report) {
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
}
