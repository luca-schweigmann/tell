import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Tiefenkontext und App-Shot-Compositor headless: keine Fenster, keine Tasten, nur Temp-Dateien, eigene
/// Unterprozesse und ein eigener Loopback-Socket. `SUPERWISPR_APPSHOT_SAMPLES=<ordner>` legt Beispielbilder ab.
@MainActor
enum DeepAppContextSelfTest {
    typealias Report = (String, Bool, String) -> Void

    static func run(report: Report) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("superwispr-deep-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // `realpath` wie der Kernel (`/private/var/…`); Foundation kürzt `/private` weg
        let root = realpath(dir.path, nil).map { p in
            defer { free(p) }
            return URL(fileURLWithPath: String(cString: p), isDirectory: true)
        } ?? dir
        sensitivePaths(root, report)
        sanitize(report)
        ownRepo(report)
        if let repo = makeFixtureRepo(root, report) {
            gitSafety(repo, report)
            editor(repo, report)
            finder(repo, report)
            localhost(repo, report)
            terminal(repo, report)
        }
        terminalPure(report)
        snapshotFormat(report)
        redaction(report)
        pixelBlur(root, report)
        detailZoom(root, report)
        multiFrame(root, report)
    }

    // MARK: 1 + 2: Sperrliste und Bereinigung

    private static func sensitivePaths(_ dir: URL, _ report: Report) {
        let blocked = [".env", "/p/.env.local", "~/.ssh/id_ed25519", "/Users/x/.ssh/config", "secrets.json", "auth_token.txt", "cert.pem",
                       "a/server.KEY", "dist/app.p12", "x.mobileprovision", "id_rsa.pub", "/h/.aws/config", "/h/.gcp/sa.json",
                       "/h/.gnupg/pubring.kbx", "/h/.netrc", "/h/.npmrc", "/h/.pypirc", "/h/.aws/credentials", "MySecrets.swift",
                       "Passwords.csv", "login.keychain-db", "/repo/secrets/prod.yml", "prod.env", "/h/.zshrc", "/h/.git-credentials",
                       "auth_token.json", "tokens.json", "/p/.token", "api-key.txt", "authToken.json", "/h/.config/ngrok/authtoken",
                       "src/auth_token.ts", "token.swift", "credentials.json", "secrets.yaml"]
        let allowed = ["main.swift", "src/app.ts", "README.md", "/repo/app/Sources/SuperWispr/ContextCapture.swift",
                       "docs/environment.md", "/repo/.envoy/config.yaml", "keyboard.ts", "package.json", "src/monkey.swift",
                       "DesignTokens.swift", "/repo/app/Sources/SuperWispr/DesignTokens.swift", "src/Tokenizer.ts"]
        let missed = blocked.filter { !DeepAppContext.isSensitivePath($0) }
        let wrong = allowed.filter { DeepAppContext.isSensitivePath($0) }
        report("Tiefenkontext: Sperrliste (\(blocked.count) gesperrt, \(allowed.count) erlaubt)", missed.isEmpty && wrong.isEmpty,
               "\(missed.isEmpty ? "" : "durchgelassen: \(missed) ")\(wrong.isEmpty ? "" : "zu Unrecht gesperrt: \(wrong)")")
        let target = dir.appendingPathComponent(".env")
        let link = dir.appendingPathComponent("notes.md")
        try? "HARMLOS=1\n".write(to: target, atomically: true, encoding: .utf8)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        report("Tiefenkontext: Symlink auf gesperrte Datei wird nicht gelesen",
               DeepAppContext.isSensitiveFile(link.path) && DeepAppContext.readTextFile(link.path) == nil, "")
    }

    /// Zusammengesetzt, damit im Quelltext nie ein Muster steht, das Secret-Scanner für echt halten.
    private static func fake(_ prefix: String, _ body: String = "Q7wZr2LmN9xTb4KdVf8sHc3JpY6gAe1U") -> String { prefix + body }

    private static func sanitize(_ report: Report) {
        let cases: [(String, [String])] = [
            ("API_KEY=xyz node server.js", ["xyz"]),
            ("deploy --token abc123 --force", ["abc123"]),
            ("curl -H 'Authorization: Bearer tok123' https://x.dev", ["tok123"]),
            ("echo Bearer tok123", ["tok123"]),
            ("cli --token=s3cr3tvalue --api-key 'with spaces here'", ["s3cr3tvalue", "with spaces here"]),
            ("PASSWORD=\"hunter2 x\" SECRET=zzz9 GH_TOKEN=q1w2e3 ./run", ["hunter2 x", "zzz9", "q1w2e3"]),
            ("psql postgres://admin:pw0rdZZ@db.host:5432/app", ["pw0rdZZ"]),
            ("curl 'https://api.dev/v1?access=QQQ111&sig=WWW222'", ["QQQ111", "WWW222"]),
            ("curl -u alex:geheim99 -H \"x-api-key: kkk777\" -H 'Cookie: sid=ccc888; a=1'", ["geheim99", "kkk777", "ccc888"]),
            ("export X=1; run \(fake("sk-ant-")) \(fake("ghp_")) \(fake("AKIA", "ABCDEFGHIJKLMNOP"))", [fake("sk-ant-"), fake("ghp_"), "ABCDEFGHIJKLMNOP"]),
        ]
        var leaks: [String] = []
        for (input, secrets) in cases {
            let out = DeepAppContext.sanitizeCommand(input)
            if secrets.contains(where: out.contains) || !out.contains("[REDACTED") { leaks.append(out) }
        }
        let harmless = ["swift build -c release", "git push -u origin feat/x", "pnpm run dev --port 3888", "PWD=/Users/x/repo ls", "git log --author Alex"]
        let changed = harmless.filter { DeepAppContext.sanitizeCommand($0) != $0 }
        report("Tiefenkontext: Befehle bereinigt (API_KEY=, --token, Bearer, URL, Header)", leaks.isEmpty && changed.isEmpty,
               "\(leaks.isEmpty ? "" : "Leck: \(leaks) ")\(changed.isEmpty ? "" : "harmlos verändert: \(changed)")")

        let jwt = fake("eyJ", "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abcDEF123456")
        let pem = ["-----BEGIN " + "PRIVATE KEY-----", "MIIEvQIBADANBgkqhkiG", "9w0BAQEFAASCBKcwggSj", "-----END " + "PRIVATE KEY-----"]
        let text = (["let apiKey = \"lit-VALUE-123\"", "  \"client_secret\": \"json-VALUE-456\",", "SUPABASE_SERVICE_KEY=env-VALUE-789",
                     "db_password: yaml-VALUE-000", "Authorization: Bearer \(jwt)"] + pem + ["let tokenCount = items.count", "func load(key: String) {"]).joined(separator: "\n")
        let out = DeepAppContext.scrubSecrets(text)
        let leaked = ["lit-VALUE", "json-VALUE", "env-VALUE", "yaml-VALUE", jwt, "MIIEvQ", "9w0BAQ"].filter(out.contains)
        let cutHead = DeepAppContext.scrubSecrets(pem.dropFirst().joined(separator: "\n"))
        let cutTail = DeepAppContext.scrubSecrets(pem.dropLast().joined(separator: "\n"))
        report("Tiefenkontext: Text/Code bereinigt, Zeilenzahl bleibt, Code lesbar",
               leaked.isEmpty && out.components(separatedBy: "\n").count == text.components(separatedBy: "\n").count
               && out.contains("let tokenCount = items.count") && out.contains("func load(key: String) {")
               && !cutHead.contains("MIIEvQ") && !cutTail.contains("9w0BAQ"),
               leaked.isEmpty ? "" : "Leck: \(leaked)\n\(out)")
        let huge = String(repeating: "A1b2_token", count: 20_000)
        let t0 = Date()
        _ = DeepAppContext.sanitizeCommand(huge)
        _ = DeepAppContext.scrubSecrets(String(huge.prefix(60_000)))
        let s = Date().timeIntervalSince(t0)
        report("Tiefenkontext: Bereinigung ohne Regex-Explosion (200k-Zeile)", s < 1.5, String(format: "%.0f ms", s * 1000))
    }

    // MARK: 3: Git

    private static func sh(_ path: String, _ args: [String]) -> String? {
        guard let r = DeepAppContext.runProcess(path, args, timeout: 5), r.status == 0 else { return nil }
        return r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Gegenprobe am Worktree, aus dem gebaut wurde (auf anderen Maschinen übersprungen).
    private static func ownRepo(_ report: Report) {
        guard let here = SelfTestRepoRoot.sources?.path,
              let branch = sh("/usr/bin/git", ["-C", here, "rev-parse", "--abbrev-ref", "HEAD"]),
              let head = sh("/usr/bin/git", ["-C", here, "rev-parse", "--short=7", "HEAD"]) else {
            print("SKIP Tiefenkontext: Git-Gegenprobe – Quell-Repo nicht vorhanden")
            return
        }
        let t0 = Date()
        let info = DeepAppContext.gitInfo(forDirectory: here)
        let ms = Date().timeIntervalSince(t0) * 1000
        var ok = info?.branch == branch && info?.head?.hasPrefix(head) == true
        if branch == "feat/3.8.0-deep" {   // dieser Branch setzt auf 3.6.0 (f4e67ec) auf
            ok = ok && sh("/usr/bin/git", ["-C", here, "merge-base", "--is-ancestor", "f4e67ec", "HEAD"]) != nil
        }
        report("Tiefenkontext: gitInfo am eigenen Worktree", ok,
               String(format: "branch=%@ head=%@ (%.0f ms)", info?.branch ?? "?", info?.head ?? "?", ms))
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

    // MARK: Capture Ende-zu-Ende

    private static func timed(_ body: () -> DeepAppSnapshot?) -> (DeepAppSnapshot?, Double) {
        let t0 = Date()
        let r = body()
        return (r, Date().timeIntervalSince(t0) * 1000)
    }

    /// Großzügiger als das Ziel von 250 ms, damit eine ausgelastete Maschine den Test nicht kippt.
    private static let timeLimitMs = 400.0

    private static func editor(_ repo: URL, _ report: Report) {
        var ctx = DictationContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode")
        ctx.documentPath = repo.appendingPathComponent("app.swift").path
        ctx.repoRoot = repo.path
        ctx.before = "let value69 = 69\nlet value70 = "
        ctx.after = "70\nlet value71 = 71"
        let (snap, ms) = timed { DeepAppContext.capture(app: nil, ctx: ctx) }
        let lines = snap?.fileSnippet?.components(separatedBy: "\n") ?? []
        // Zeile 50 wurde im Fixture durch zwei Zeilen ersetzt: `value70` steht in Zeile 71
        report("Tiefenkontext: Editor mit Cursorzeile, Ausschnitt und Git",
               snap?.kind == "Editor" && snap?.cursorLine == 71 && lines.count == 35 && lines.contains("71: let value70 = 70")
               && snap?.gitBranch == "fixture-branch" && snap?.gitDiffSnippet != nil && ms < timeLimitMs,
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

    private static func finder(_ repo: URL, _ report: Report) {
        var ctx = DictationContext(bundleID: "com.apple.finder", appName: "Finder")
        ctx.documentPath = repo.path
        let (snap, ms) = timed { DeepAppContext.capture(app: nil, ctx: ctx) }
        report("Tiefenkontext: Finder-Ordner mit Anzahl und Git",
               snap?.kind == "Finder" && snap?.workingDirectory == repo.path && snap?.extraNotes.contains("Ordner enthält 4 Objekte") == true
               && snap?.gitBranch == "fixture-branch" && ms < timeLimitMs, String(format: "%@ (%.0f ms)", "\(snap?.extraNotes ?? [])", ms))
    }

    private static func localhost(_ repo: URL, _ report: Report) {
        let ports: [(String?, String?, Int?)] = [
            ("http://127.0.0.1:3888/a?token=1", nil, 3888), ("http://localhost:5173", nil, 5173), ("http://[::1]:8080/x", nil, 8080),
            ("http://localhost/", nil, 80), (nil, "localhost:4000", 4000), (nil, "localhost", nil),
            ("https://example.com:3000", nil, nil), ("https://localhost.example.com", nil, nil), ("https://x.dev/?u=http://localhost:1", "localhost:1", nil),
        ]
        let wrong = ports.filter { DeepAppContext.localPort(fullURL: $0.0, domain: $0.1) != $0.2 }
        report("Tiefenkontext: Port nur aus lokalen Adressen", wrong.isEmpty, "\(wrong)")

        // Eigener Loopback-Server im Test-Prozess, Arbeitsverzeichnis = Fixture-Repo
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && listen(fd, 4) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard fd >= 0, bound else { report("Tiefenkontext: Loopback-Server", false, "Socket nicht geöffnet"); return }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        let old = FileManager.default.currentDirectoryPath
        _ = FileManager.default.changeCurrentDirectoryPath(repo.path)
        defer { _ = FileManager.default.changeCurrentDirectoryPath(old) }
        var ctx = DictationContext(bundleID: "com.apple.Safari", appName: "Safari")
        ctx.fullURL = "http://127.0.0.1:\(port)/admin?token=url-LEAK"
        // Der erste `lsof`-Aufruf eines frischen Prozesses reißt unter Last gelegentlich die 230-ms-Produktfrist (Ergebnis
        // nil). Die Frist bleibt; der Test prüft die Fähigkeit mit einem zweiten, warmen Versuch.
        var (snap, ms) = timed { DeepAppContext.capture(app: nil, ctx: ctx) }
        if snap == nil { (snap, ms) = timed { DeepAppContext.capture(app: nil, ctx: ctx) } }
        report("Tiefenkontext: localhost → echter Prozess, Ordner und Branch",
               snap?.kind == "Localhost Dev-Server" && snap?.localServerInfo?.hasPrefix("Port \(port) → ") == true
               && snap?.localServerInfo?.contains("(PID \(getpid()))") == true && snap?.workingDirectory == repo.path
               && snap?.gitBranch == "fixture-branch" && !"\(String(describing: snap))".contains("LEAK") && ms < timeLimitMs,
               String(format: "%.0f ms · %@", ms, snap?.compactSummary ?? "-"))
    }

    /// Echtes PTY über `/usr/bin/script` als Kind dieses Prozesses: ps, proc_pidinfo und Git wie bei einem Terminal.
    private static func terminal(_ repo: URL, _ report: Report) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/zsh", "-f", "-c", "API_TOKEN=pty-LEAK /bin/sleep 8; true"]
        p.currentDirectoryURL = repo
        let input = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = input
        p.standardError = input
        do { try p.run() } catch { report("Tiefenkontext: Terminal-PTY", false, "\(error)"); return }
        defer {
            if let r = DeepAppContext.runProcess("/bin/ps", ["-axo", "pid=,ppid=,stat=,tty=,args="], timeout: 2, maxBytes: 4 << 20) {
                let rows = DeepAppContext.parsePS(r.output)
                var parents: Set<pid_t> = [p.processIdentifier]
                for _ in 0..<4 {
                    for row in rows where parents.contains(row.ppid) { parents.insert(row.pid) }
                }
                for pid in parents { kill(pid, SIGKILL) }
            }
            p.waitUntilExit()
        }
        usleep(400_000)
        var ctx = DictationContext(bundleID: "com.mitchellh.ghostty", appName: "Ghostty")
        ctx.screenSnippet = (1...200).map { "log line \($0)" }.joined(separator: "\n") + "\nerror: build failed at the bottom"
        let app = FrontApp(pid: p.processIdentifier, bundleID: "com.mitchellh.ghostty", name: "Ghostty")
        let (snap, ms) = timed { DeepAppContext.capture(app: app, ctx: ctx) }
        report("Tiefenkontext: Terminal (echtes PTY) → Befehl, Ordner, Tail, Git",
               snap?.kind == "Terminal" && snap?.workingDirectory == repo.path && snap?.foregroundCommand?.contains("sleep 8") == true
               && snap?.terminalTail?.hasSuffix("error: build failed at the bottom") == true && snap?.gitBranch == "fixture-branch"
               && !"\(String(describing: snap))".contains("LEAK") && ms < timeLimitMs,
               String(format: "%.0f ms · läuft=%@ · %@", ms, snap?.foregroundCommand ?? "-", snap?.compactSummary ?? "-"))
    }

    private static func terminalPure(_ report: Report) {
        let ps = """
          100     1 S    ??      /Applications/Ghostty.app/Contents/MacOS/ghostty
          110   100 Ss   ttys001 /usr/bin/login -flp alex /bin/bash --noprofile
          111   110 S    ttys001 -/bin/zsh
          112   111 S+   ttys001 claude --resume
          113   112 S+   ttys001 node /opt/mcp/server.js
          120   100 Ss   ttys002 /usr/bin/login -flp alex
          121   120 S+   ttys002 -zsh
          900     1 S+   ttys009 vim fremd.txt
        """
        let sessions = DeepAppContext.terminalSessions(rows: DeepAppContext.parsePS(ps), root: 100)
        report("Tiefenkontext: Prozessbaum je TTY, oberster Vordergrund-Befehl, fremde Prozesse ignoriert",
               sessions.map(\.tty) == ["ttys001", "ttys002"] && sessions.first?.foreground?.pid == 112
               && sessions.first?.shell?.pid == 111 && sessions.last?.foreground == nil && sessions.last?.shell?.pid == 121,
               "\(sessions.map { "\($0.tty):\($0.foreground?.pid ?? 0)/\($0.shell?.pid ?? 0)" })")

        let raw = (1...500).map { "zeile \($0) " + String(repeating: "x", count: 120) }.joined(separator: "\n\n") + "\nFEHLER ganz unten   \n\n"
        let tail = DeepAppContext.terminalTail(from: raw) ?? ""
        let rows = tail.components(separatedBy: "\n")
        report("Tiefenkontext: Tail ≤ 80 Zeilen und ≤ 6000 Zeichen, Ende bleibt",
               rows.count <= 80 && tail.count <= 6_000 && tail.hasSuffix("FEHLER ganz unten") && !tail.contains("zeile 1 ") && !rows.contains(""),
               "\(rows.count) Zeilen, \(tail.count) Zeichen")
        let dump = DeepAppContext.terminalTail(from: "$ ls\napp.swift\n$ cat .env\nHARMLOS_LOOKING=cat-LEAK\n$ echo fertig") ?? ""
        report("Tiefenkontext: Ausgabe nach `cat .env` ausgelassen; `vim ~/.ssh/config` gesperrt",
               dump.contains("app.swift") && !dump.contains("LEAK") && DeepAppContext.touchesSensitivePath("vim /Users/x/.ssh/config")
               && !DeepAppContext.touchesSensitivePath("swift build") && !DeepAppContext.touchesSensitivePath("cat README.md"), dump)
        let slow = Date()
        let timedOut = DeepAppContext.runProcess("/bin/sleep", ["5"], timeout: 0.2)
        let waited = Date().timeIntervalSince(slow)
        report("Tiefenkontext: Unterprozess hält die harte Frist", timedOut == nil && waited < 0.6, String(format: "%.0f ms", waited * 1000))
    }

    private static func snapshotFormat(_ report: Report) {
        var s = DeepAppSnapshot(kind: "Terminal")
        let empty = s.isEmpty && s.compactSummary == nil && s.markdownSection == nil
        s.workingDirectory = "/tmp/example-project"
        s.gitBranch = "master"
        s.gitStatusShort = [" M a", " M b", "?? c"]
        s.foregroundCommand = "swift build " + String(repeating: "--flag ", count: 40)
        s.terminalTail = "vorher\n```\nfremder Zaun"
        let sum = s.compactSummary ?? ""
        let md = s.markdownSection ?? ""
        report("Tiefenkontext: Badge ≤ 160 Zeichen, Markdown mit sicherem Zaun",
               empty && sum.hasPrefix("[Kontext-Tiefe: Terminal · ") && sum.hasSuffix("]") && sum.count <= 160
               && sum.contains("branch master, 3 geändert") && sum.contains("läuft: swift build")
               && md.hasPrefix("## App-Tiefenkontext (Terminal)") && md.contains("````text\nvorher\n```\nfremder Zaun\n````"), sum)
    }

    // MARK: 4: Schwärzung

    private static func redaction(_ report: Report) {
        let text = "Kunde Erika Musterfrau (ERIKA.MUSTERFRAU@kunde.example) bei Acme Fitness GmbH, Max kommt maximal am Montag an."
        let out = DeepAppContext.redact(strings: ["Erika Musterfrau", "erika.musterfrau@kunde.example", "Max", "an", "  "], in: text)
        report("Tiefenkontext: Verdeckte Namen/E-Mails werden [VERDECKT], kurze und fremde Wörter bleiben",
               out == "Kunde [VERDECKT] ([VERDECKT]) bei Acme Fitness GmbH, [VERDECKT] kommt maximal am Montag an.", out ?? "nil")
        let multi = DeepAppContext.redact(strings: ["Jonas Beispielmann\nVertrag K-2024-881\nok"],
                                          in: "BEISPIELMANN hat Vertrag k-2024-881; Jonas  Beispielmann ok")
        report("Tiefenkontext: Mehrzeiliger Fund (Zeilen und markante Wörter), überlappend deterministisch",
               multi == "[VERDECKT] hat [VERDECKT]; [VERDECKT] ok", multi ?? "nil")
        var snap = DeepAppSnapshot(kind: "Editor")
        snap.fileSnippet = "1: name = Erika Musterfrau"
        snap.terminalTail = "mail an erika.musterfrau@kunde.example"
        snap.selectedFiles = ["Erika Musterfrau Vertrag.pdf"]
        snap.extraNotes = ["Überschriften: # Erika Musterfrau"]
        snap.activeFile = "/x/Erika Musterfrau.md"
        let red = DeepAppContext.redactSnapshot(snap, secrets: ["Erika Musterfrau", "erika.musterfrau@kunde.example"])
        report("Tiefenkontext: redactSnapshot erfasst alle Felder inkl. Markdown und Badge",
               !"\(red)\(red.markdownSection ?? "")\(red.compactSummary ?? "")".lowercased().contains("musterfrau")
               && DeepAppContext.redactSnapshot(snap, secrets: []) == snap && DeepAppContext.redact(strings: ["ab"], in: nil) == nil, "")
    }

    // MARK: 5–7: Compositor

    private static func image(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx)
        return ctx.makeImage()!
    }

    /// RGBA-Puffer, Zeile 0 = oberste Bildzeile.
    private struct Pixels {
        let w: Int, h: Int
        var data: [UInt8]
        init(_ img: CGImage) {
            w = img.width; h = img.height
            var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
            buf.withUnsafeMutableBytes { raw in
                let ctx = CGContext(data: raw.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8,
                                    bytesPerRow: img.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            }
            data = buf
        }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * w + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
        func luma(_ x: Int, _ y: Int) -> Int { let c = rgb(x, y); return (c.0 + c.1 + c.2) / 3 }
    }

    /// 2-px-Streifen mit weißem Grund (steht für feinen Text).
    private static func stripes(_ w: Int, _ h: Int) -> CGImage {
        image(w, h) { c in
            c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            for x in stride(from: 0, to: w, by: 4) { c.fill(CGRect(x: x, y: 0, width: 2, height: h)) }
        }
    }

    private static func sample(_ name: String, _ img: CGImage) {
        guard let dir = ProcessInfo.processInfo.environment["SUPERWISPR_APPSHOT_SAMPLES"], !dir.isEmpty else { return }
        _ = AppShotComposer.encodePNG(img, to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private static func pixelBlur(_ dir: URL, _ report: Report) {
        let src = stripes(800, 600)
        // Retina (2×) mit verschobenem Ursprung; Rechteck bewusst oben, damit eine Y-Spiegelung auffiele
        let bounds = CGRect(x: 100, y: 50, width: 400, height: 300)
        let rect = CGRect(x: 150, y: 70, width: 150, height: 60)      // Pixel: x 100…400, y 40…160 (von oben)
        let t0 = Date()
        let out = AppShotComposer.applyPixelBlur(to: src, blurRects: [rect], captureBounds: bounds)
        let ms = Date().timeIntervalSince(t0) * 1000
        let a = Pixels(src), b = Pixels(out)
        let inside = CGRect(x: 100, y: 40, width: 300, height: 120)
        var outsideChanged = 0, insideChanged = 0
        for y in 0..<600 {
            for x in 0..<800 {
                let same = a.rgb(x, y) == b.rgb(x, y)
                if inside.contains(CGPoint(x: x, y: y)) { if !same { insideChanged += 1 } }
                else if !same { outsideChanged += 1 }
            }
        }
        func stats(_ p: Pixels) -> (mean: Double, variance: Double, edges: Int) {
            var values: [Double] = [], edges = 0
            for y in 50..<150 {
                for x in 112..<388 {
                    values.append(Double(p.luma(x, y)))
                    if abs(p.luma(x, y) - p.luma(x + 1, y)) > 40 { edges += 1 }
                }
            }
            let mean = values.reduce(0, +) / Double(values.count)
            return (mean, values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count), edges)
        }
        let before = stats(a), after = stats(b)
        report("Compositor: Verpixelung zerstört Streifen im Rechteck, außen bleibt jedes Pixel gleich",
               out.width == 800 && out.height == 600 && outsideChanged == 0 && insideChanged > 30_000
               && before.mean - after.mean > 20 && after.variance < before.variance / 2 && after.edges * 5 < before.edges,
               String(format: "innen %d geändert, außen %d; Mittel %.0f→%.0f, Varianz %.0f→%.0f, Kanten %d→%d (%.0f ms)",
                      insideChanged, outsideChanged, before.mean, after.mean, before.variance, after.variance, before.edges, after.edges, ms))
        let untouched = AppShotComposer.applyPixelBlur(to: src, blurRects: [CGRect(x: 2000, y: 2000, width: 50, height: 50)], captureBounds: bounds)
        let closed = Pixels(AppShotComposer.applyPixelBlur(to: src, blurRects: [rect], captureBounds: .zero))
        report("Compositor: Rechteck außerhalb ändert nichts; ohne Bezugsrahmen wird alles schwarz (fail-closed)",
               Pixels(untouched).data == a.data && stride(from: 0, to: closed.data.count, by: 4).allSatisfy { closed.data[$0] == 0 }, "")

        let ui = mockUI(1400, 900, title: "Kundenliste")
        sample("blur", AppShotComposer.applyPixelBlur(to: ui, blurRects: [CGRect(x: 90, y: 150, width: 520, height: 110)],
                                                      captureBounds: CGRect(x: 0, y: 0, width: 1400, height: 900)))
    }

    /// Synthetisches Fenster mit Textzeilen für die Sichtprüfung.
    private static func mockUI(_ w: Int, _ h: Int, title: String) -> CGImage {
        image(w, h) { c in
            c.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 40, weight: .bold), .foregroundColor: NSColor.black]
            let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.darkGray]
            (title as NSString).draw(at: NSPoint(x: 100, y: h - 100), withAttributes: big)
            for i in 0..<12 {
                ("Zeile \(i + 1) · Erika Musterfrau · erika@kunde.example · Betrag \(120 + i * 7) €" as NSString)
                    .draw(at: NSPoint(x: 100, y: h - 190 - i * 50), withAttributes: small)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func detailZoom(_ dir: URL, _ report: Report) {
        let bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        // Grünes Quadrat 40×40 oben links im Fokus: in der Lupe muss es etwa viermal so groß sein
        let main = image(1400, 900) { c in
            c.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: 1400, height: 900))
            c.setFillColor(CGColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1))
            c.fill(CGRect(x: 250, y: 900 - 220, width: 40, height: 40))
        }
        // „Rohbild“ mit roter Fläche an derselben Stelle: darf nie in der Lupe auftauchen
        let raw = image(1400, 900) { c in
            c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: 1400, height: 900))
        }
        let zoomURL = dir.appendingPathComponent("zoom.png")
        let circle = CGRect(x: 200, y: 150, width: 160, height: 120)
        let t0 = Date()
        let r = AppShotComposer.makeDetailZoom(from: main, rawImage: raw, focusRects: [circle], captureBounds: bounds, saveZoomTo: zoomURL)
        let ms = Date().timeIntervalSince(t0) * 1000
        let full = Pixels(r.composite), original = Pixels(main)
        let topUnchanged = full.h >= 900 && full.data.prefix(1400 * 900 * 4).elementsEqual(original.data)
        var green = 0, red = 0
        for y in 900..<max(900, full.h) {
            for x in 0..<full.w {
                let c = full.rgb(x, y)
                if c.1 > 160, c.0 < 60, c.2 < 60 { green += 1 }
                if c.0 > 230, c.1 < 30, c.2 < 30 { red += 1 }
            }
        }
        let mode = (try? FileManager.default.attributesOfItem(atPath: zoomURL.path)[.posixPermissions] as? Int) ?? nil
        let stripRep = (try? Data(contentsOf: zoomURL)).flatMap { NSBitmapImageRep(data: $0) }
        report("Compositor: Detail-Lupe 2× unter dem Bild, Original unverdeckt, Zoom-PNG 0600",
               r.composite.width == 1400 && r.composite.height > 900 && topUnchanged && green > 5_800 && green < 7_000 && red == 0
               && r.zoomURL == zoomURL && mode == 0o600 && stripRep?.pixelsWide == 1400 && stripRep?.pixelsHigh == r.composite.height - 900,
               String(format: "%d×%d, grün %d px (1600 × 4 = 6400), %.0f ms", r.composite.width, r.composite.height, green, ms))

        let wide = AppShotComposer.makeDetailZoom(from: main, rawImage: raw, focusRects: [CGRect(x: 40, y: 40, width: 1200, height: 700)],
                                                  captureBounds: bounds, saveZoomTo: dir.appendingPathComponent("nie.png"))
        let small = AppShotComposer.makeDetailZoom(from: stripes(800, 600), rawImage: stripes(800, 600), focusRects: [circle],
                                                   captureBounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        let none = AppShotComposer.makeDetailZoom(from: main, rawImage: raw, focusRects: [CGRect(x: 5000, y: 0, width: 10, height: 10)], captureBounds: bounds)
        report("Compositor: keine Lupe bei großer Markierung (> 50 %), kleinem Bild oder Fokus außerhalb",
               wide.composite.height == 900 && wide.zoomURL == nil && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("nie.png").path)
               && small.composite.height == 600 && none.composite.height == 900, "")
        let pins = [CGRect(x: 100, y: 100, width: 90, height: 90), CGRect(x: 150, y: 130, width: 90, height: 90),
                    CGRect(x: 1100, y: 700, width: 90, height: 90), CGRect(x: 600, y: 400, width: 90, height: 90)]
        let regions = AppShotComposer.zoomRegions(imageWidth: 1400, imageHeight: 900, focusRects: pins, captureBounds: bounds)
        let line = AppShotComposer.zoomRegions(imageWidth: 1400, imageHeight: 900, focusRects: [CGRect(x: 300, y: 300, width: 200, height: 0)], captureBounds: bounds)
        report("Compositor: nahe Fokusbereiche verschmelzen, höchstens zwei; gerade Striche zählen",
               regions.count == 2 && regions[0].contains(CGRect(x: 100, y: 100, width: 140, height: 120)) && line.count == 1, "\(regions)")

        let ui = mockUI(1400, 900, title: "Detail-Lupe")
        sample("zoom", AppShotComposer.makeDetailZoom(from: ui, rawImage: ui, focusRects: [
            CGRect(x: 100, y: 160, width: 260, height: 90), CGRect(x: 420, y: 500, width: 220, height: 90),
        ], captureBounds: bounds).composite)
    }

    private static func multiFrame(_ dir: URL, _ report: Report) {
        let a = mockUI(800, 600, title: "Erstes"), b = mockUI(800, 600, title: "Zweites")
        let t0 = Date()
        let two = AppShotComposer.composeMultiFrame([("1 · Vorher", a), ("2 · Nachher", b)])
        let three = AppShotComposer.composeMultiFrame([("1 · Vorher", a), ("2", b), ("3 · Nachher", a)])
        let four = AppShotComposer.composeMultiFrame([("Vorher", a), ("", b), ("", a), ("Nachher", b)])
        let ms = Date().timeIntervalSince(t0) * 1000
        let url = dir.appendingPathComponent("multi.png")
        let png = two.flatMap { AppShotComposer.encodePNG($0, to: url) }
        let reread = (try? Data(contentsOf: url)).flatMap { NSBitmapImageRep(data: $0) }
        report("Compositor: 2 Bilder nebeneinander, 3–4 als 2×2-Raster",
               two?.width == 1656 && two?.height == 692 && three?.width == 1656 && three?.height == 1360
               && four?.width == 1656 && four?.height == 1360 && png != nil && reread?.pixelsWide == 1656 && reread?.pixelsHigh == 692,
               String(format: "2: %d×%d · 3: %d×%d · %.0f ms", two?.width ?? 0, two?.height ?? 0, three?.width ?? 0, three?.height ?? 0, ms))
        let retina = image(2880, 1800) { $0.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 2880, height: 1800)) }
        let big2 = AppShotComposer.composeMultiFrame([("Vorher", retina), ("Nachher", retina)])
        let big4 = AppShotComposer.composeMultiFrame(Array(repeating: ("x", retina), count: 4))
        report("Compositor: Retina auf höchstens 3200 px Breite; 1 oder 5 Bilder → nil",
               (big2?.width ?? 0) > 3000 && (big2?.width ?? 9999) <= 3200 && (big4?.width ?? 9999) <= 3200 && (big4?.width ?? 0) > 3000
               && AppShotComposer.composeMultiFrame([("a", a)]) == nil
               && AppShotComposer.composeMultiFrame(Array(repeating: ("a", a), count: 5)) == nil,
               "2: \(big2?.width ?? 0)×\(big2?.height ?? 0) · 4: \(big4?.width ?? 0)×\(big4?.height ?? 0)")
        report("Compositor: Bildtitel ohne doppelte Nummer",
               AppShotComposer.frameTitle("1 · Vorher", index: 0, count: 2) == "Vorher" && AppShotComposer.frameTitle("3", index: 2, count: 4).isEmpty
               && AppShotComposer.frameTitle("", index: 3, count: 4) == "Nachher" && AppShotComposer.frameTitle("2026 Plan", index: 1, count: 3) == "2026 Plan", "")
        if let two { sample("multi2", two) }
        if let three { sample("multi3", three) }
    }
}
