@testable import SuperWispr
import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Tiefenkontext und App-Shot-Compositor headless: keine Fenster, keine Tasten, nur Temp-Dateien, eigene
/// Unterprozesse und ein eigener Loopback-Socket. `SUPERWISPR_APPSHOT_SAMPLES=<ordner>` legt Beispielbilder ab.
@MainActor
enum ContextPrivacyContracts {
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
        terminalPure(report)
        redaction(report)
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
            ("curl -u \(fake("alex:", "geheim99")) -H \"x-api-key: kkk777\" -H 'Cookie: sid=ccc888; a=1'", ["geheim99", "kkk777", "ccc888"]),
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
}
