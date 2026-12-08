import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Tiefenkontext der vorderen App zum Zeitpunkt eines App-Shots (Terminal, Editor, Finder, lokaler Dev-Server, Git).
/// Alle Texte sind bereits von Secrets bereinigt.
struct DeepAppSnapshot: Sendable, Equatable {
    var kind: String
    var workingDirectory: String?
    var foregroundCommand: String?
    var terminalTail: String?
    var activeFile: String?
    var cursorLine: Int?
    var fileSnippet: String?
    var gitBranch: String?
    var gitHead: String?
    var gitStatusShort: [String] = []
    /// Gesamtzahl der `git status`-Einträge (kann größer sein als die gezeigten Zeilen).
    var gitChangedCount: Int?
    var gitDiffStat: String?
    var gitDiffSnippet: String?
    var localServerInfo: String?
    var selectedFiles: [String] = []
    var extraNotes: [String] = []

    static let summaryMaxChars = 160

    init(kind: String) { self.kind = kind }

    var isEmpty: Bool {
        [workingDirectory, foregroundCommand, terminalTail, activeFile, fileSnippet, gitBranch, gitHead,
         gitDiffStat, gitDiffSnippet, localServerInfo].allSatisfy { ($0 ?? "").isEmpty }
            && gitStatusShort.isEmpty && selectedFiles.isEmpty && extraNotes.isEmpty
    }

    /// Einzeiliges Badge für den App-Shot-Kopf, höchstens 160 Zeichen.
    var compactSummary: String? {
        guard !isEmpty else { return nil }
        var parts: [String] = []
        let git: String? = gitBranch.map { branch in
            let n = gitChangedCount ?? gitStatusShort.count
            return n > 0 ? "branch \(branch), \(n) geändert" : "branch \(branch)"
        }
        if let server = localServerInfo {
            // Der Ordner steht ausführlich im Markdown-Abschnitt, das Badge bleibt kurz.
            var short = server
            if let r = short.range(of: " (PID ") { short = String(short[..<r.lowerBound]) }
            parts.append(short)
            if let git { parts.append(git) }
        } else {
            parts.append(kind)
            if let file = activeFile {
                var name = (file as NSString).lastPathComponent
                if let line = cursorLine { name += ":\(line)" }
                parts.append(git.map { "\(name) (\($0))" } ?? name)
            } else if let dir = workingDirectory {
                let short = Self.shortPath(dir)
                parts.append(git.map { "\(short) (\($0))" } ?? short)
            } else if let git {
                parts.append(git)
            }
            if !selectedFiles.isEmpty { parts.append("\(selectedFiles.count) ausgewählt") }
            if let cmd = foregroundCommand { parts.append("läuft: \(cmd)") }
        }
        var body = parts.joined(separator: " · ").components(separatedBy: .newlines).joined(separator: " ")
        let prefix = "[Kontext-Tiefe: "
        let room = Self.summaryMaxChars - prefix.count - 1
        if body.count > room { body = String(body.prefix(room - 1)).trimmingCharacters(in: .whitespaces) + "…" }
        return prefix + body + "]"
    }

    /// Strukturierter Markdown-Abschnitt für das Kontextpaket.
    var markdownSection: String? {
        guard !isEmpty else { return nil }
        func oneLine(_ s: String) -> String { s.components(separatedBy: .newlines).joined(separator: " ") }
        func code(_ s: String) -> String { "`" + oneLine(s).replacingOccurrences(of: "`", with: "'") + "`" }
        var lines = ["## App-Tiefenkontext (\(kind))", ""]
        if let v = workingDirectory { lines.append("- **Arbeitsverzeichnis:** \(code(v))") }
        if let v = foregroundCommand { lines.append("- **Läuft:** \(code(v))") }
        if let v = localServerInfo { lines.append("- **Lokaler Server:** \(oneLine(v))") }
        if let v = activeFile {
            lines.append("- **Aktive Datei:** \(code(v))" + (cursorLine.map { " (Zeile \($0))" } ?? ""))
        }
        if let v = gitBranch { lines.append("- **Git-Branch:** \(code(v))") }
        if let v = gitHead { lines.append("- **HEAD:** \(code(v))") }
        if !selectedFiles.isEmpty {
            lines.append("- **Ausgewählt:** \(selectedFiles.map(code).joined(separator: ", "))")
        }
        for note in extraNotes { lines.append("- \(oneLine(note))") }

        func block(_ title: String, _ lang: String, _ text: String?) {
            guard let text, !text.isEmpty else { return }
            let fence = Self.fence(for: text)
            lines += ["", "### \(title)", "", fence + lang, text, fence]
        }
        block("Terminal (letzte Zeilen)", "text", terminalTail)
        block("Code um den Cursor", "text", fileSnippet)
        block("git status --short", "text", gitStatusShort.joined(separator: "\n"))
        block("git diff --stat", "text", gitDiffStat)
        block("git diff (Ausschnitt)", "diff", gitDiffSnippet)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Zaun, der länger ist als jede Backtick-Folge im Inhalt, damit fremder Text den Block nie schließt.
    private static func fence(for text: String) -> String {
        var longest = 0, run = 0
        for c in text {
            run = c == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        return String(repeating: "`", count: max(3, longest + 1))
    }

    static func shortPath(_ path: String, maxChars: Int = 48) -> String {
        var p = path
        let home = NSHomeDirectory()
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { p = "~" + p.dropFirst(home.count) }
        guard p.count > maxChars else { return p }
        let comps = p.split(separator: "/").map(String.init)
        return "…/" + comps.suffix(2).joined(separator: "/")
    }
}

/// Schneller, rein lokaler und nur lesender Tiefenkontext. Kein AppleScript, keine Automation, kein Netz.
/// Synchron und thread-sicher: gedacht für den Aufruf abseits des Main-Threads.
enum DeepAppContext {
    /// Harte Gesamtfrist für alle Unterprozesse und AX-Abfragen eines Aufrufs.
    static let totalBudget: TimeInterval = 0.23
    static let processTimeout: TimeInterval = 0.4
    static let gitTimeout: TimeInterval = 0.5

    static let tailMaxLines = 80
    static let tailMaxChars = 6_000
    static let maxFileBytes = 512 * 1024
    static let snippetRadius = 17
    static let headLines = 40
    static let snippetMaxChars = 5_000
    static let statusMaxLines = 25
    static let diffStatMaxLines = 20
    static let diffMaxLines = 50
    static let diffMaxChars = 3_000
    static let maxSelected = 20
    static let commandMaxChars = 240
    static let redactionMarker = "[VERDECKT]"

    // MARK: - Einstieg

    static func capture(app: FrontApp?, ctx: DictationContext, axApp: AXUIElement? = nil) -> DeepAppSnapshot? {
        guard !ctx.secure else { return nil }
        let bundle = app?.bundleID ?? ctx.bundleID
        guard !T3Bridge.isT3App(bundle) else { return nil }
        let deadline = Deadline(seconds: totalBudget)
        let id = (bundle ?? "").lowercased()

        let snap: DeepAppSnapshot?
        if isTerminalBundle(id) {
            snap = captureTerminal(app: app, ctx: ctx, axApp: axApp, deadline: deadline)
        } else if let port = localPort(fullURL: ctx.fullURL, domain: ctx.domain) {
            snap = captureLocalhost(port: port, deadline: deadline)
        } else if id == "com.apple.finder" {
            snap = captureFinder(ctx: ctx, axApp: axApp, deadline: deadline)
        } else {
            snap = captureDocument(bundleID: id, ctx: ctx, deadline: deadline)
        }
        guard let snap, !snap.isEmpty else { return nil }
        return snap
    }

    static func isTerminalBundle(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        return ["ghostty", "terminal", "warp", "iterm", "cmux", "kitty", "alacritty"].contains { id.contains($0) }
    }

    // MARK: - Sicherheits-Sperrliste

    private static let sensitiveDirs: Set<String> = [".ssh", ".aws", ".gcp", ".gnupg", ".kube", ".azure", "gcloud", "keychains"]
    private static let sensitiveNames: Set<String> = [
        ".env", ".envrc", ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".htpasswd", ".pgpass",
        ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".bashrc", ".bash_profile", ".profile",
        ".zsh_history", ".bash_history",
    ]
    private static let sensitiveExtensions: Set<String> = [
        "env", "pem", "key", "p12", "pfx", "p8", "ppk", "mobileprovision", "keystore", "jks",
        "keychain", "keychain-db", "kdbx", "gpg", "asc",
    ]
    private static let sensitiveWords = ["credential", "secret", "keychain", "password", "passwd", "apikey", "api_key", "api-key"]
    /// Nur in Quelltext darf `token` Teil eines Wortes sein (`DesignTokens.swift`, `Tokenizer.ts`).
    private static let sourceExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "css", "scss", "sass", "less", "py", "rb", "go", "rs", "java", "kt",
        "c", "h", "m", "mm", "cc", "cpp", "hpp", "cs", "php", "vue", "svelte", "astro",
    ]
    /// `token`/`tokens` als eigenes Wort: am Rand oder zwischen Trennzeichen (`auth_token`, `tokens.json`, `.token`)
    private static let tokenWord = #"(?<![a-z0-9])tokens?(?![a-z0-9])"#
    private static let sensitiveDirWords = ["credential", "secret", "keychain", "password"]

    /// Streng: lieber ein harmloser Treffer als ein gelesenes Geheimnis. Einzige Lockerung: ein zusammengesetztes
    /// Wort mit `token` in Quelltext. In Daten-Dateien (`authtoken.json`, `mytokens`) bleibt jeder Treffer gesperrt.
    static func isSensitivePath(_ path: String) -> Bool {
        let comps = path.lowercased().split(separator: "/").map(String.init)
        guard let name = comps.last else { return false }
        for (i, seg) in comps.enumerated() {
            if sensitiveDirs.contains(seg) { return true }
            if i < comps.count - 1, seg == "token" || seg == "tokens" || sensitiveDirWords.contains(where: seg.contains) { return true }
        }
        if sensitiveNames.contains(name) || name.hasPrefix(".env.") || name.hasPrefix(".netrc") { return true }
        if ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].contains(where: name.hasPrefix) { return true }
        let ext = (name as NSString).pathExtension
        if sensitiveExtensions.contains(ext) { return true }
        if sensitiveWords.contains(where: name.contains) { return true }
        guard name.contains("token") else { return false }
        return !sourceExtensions.contains(ext) || name.range(of: tokenWord, options: .regularExpression) != nil
    }

    /// Wie `isSensitivePath`, prüft zusätzlich das Symlink-Ziel (`notes.md -> ~/.ssh/id_ed25519`).
    static func isSensitiveFile(_ path: String) -> Bool {
        isSensitivePath(path) || isSensitivePath(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
    }

    // MARK: Secret-Bereinigung

    private struct Rule: Sendable {
        let regex: NSRegularExpression
        let template: String
        init(_ pattern: String, _ template: String) {
            regex = try! NSRegularExpression(pattern: pattern)
            self.template = template
        }
    }

    // Alle Regeln bleiben innerhalb einer Zeile (Zeilennummern bleiben gültig). Quantoren sind begrenzt und
    // Namen an einer Wortgrenze verankert, damit lange Base64-Zeilen nie zu quadratischem Backtracking führen.
    private static let value = #"(?:\\?"[^"\n]*"|'[^'\n]*'|[^\s"'&;|]+)"#

    private static let commonRules: [Rule] = [
        // Ganze Header-Werte: Authorization, API-Key, Cookie
        Rule(#"(?i)((?:proxy-)?authorization["']?[ \t]{0,4}[:=][ \t]{0,4}["']?)(?!\[REDACTED\])(?:(?:bearer|basic|token|apikey|digest)[ \t]+)?[^\s"',;\\]+"#, "$1[REDACTED]"),
        Rule(#"(?i)((?:x-api-key|x-auth-token|api-key|apikey|set-cookie|cookie)["']?[ \t]{0,4}:[ \t]{0,4})(?![ \t"'\[])[^"'\n]+"#, "$1[REDACTED]"),
        Rule(#"(?i)\b(bearer)[ \t]+(?!\[REDACTED\])[A-Za-z0-9._~+/=-]{3,}"#, "$1 [REDACTED]"),
        // Kommandozeilen-Schalter
        Rule(#"(?i)(?<![A-Za-z0-9-])(--?(?:[a-z0-9]{1,20}-){0,4}(?:token|secret|password|passwd|passphrase|api-?key|apikey|secret-key|private-key|access-key|auth-key|auth|credentials?|cookie)(?:-key|-id|-value)?|--key|--pat)([ \t]+|=)(?!-)"# + value, "$1$2[REDACTED]"),
        Rule(#"((?<=\s)(?:-u|--user)(?:[ \t]+|=)["']?)[^\s"':]+:[^\s"']+"#, "$1[REDACTED]"),
        Rule(#"(\b(?:mysql|mysqldump|mariadb)\b[^\n]{0,200}?[ \t]-p)(?=\S)\S+"#, "$1[REDACTED]"),
        Rule(#"(\bsshpass[ \t]+-p[ \t]*)"# + value, "$1[REDACTED]"),
        // URLs: Zugangsdaten, Query-Strings, Token-Fragmente, Webhooks
        Rule(#"(?<![A-Za-z0-9+.-])([A-Za-z][A-Za-z0-9+.-]{1,20}://)[^\s/"'@]{1,200}@"#, "$1[REDACTED]@"),
        Rule(#"((?:https?|wss?)://[^\s?#"'<>`]{1,500})\?(?!\[REDACTED\])[^\s"'<>`]+"#, "$1?[REDACTED]"),
        Rule(#"((?:https?|wss?)://[^\s#"'<>`]{1,500})#(?=[^\s"'<>`]*=)[^\s"'<>`]+"#, "$1#[REDACTED]"),
        Rule(#"(?<![\w])((?:localhost|127\.0\.0\.1)(?::\d{1,5})?/[^\s?"'<>`]{0,300})\?(?!\[REDACTED\])[^\s"'<>`]+"#, "$1?[REDACTED]"),
        Rule(#"(hooks\.slack\.com/services/|discord(?:app)?\.com/api/webhooks/)[A-Za-z0-9_/-]+"#, "$1[REDACTED]"),
        // Bekannte Token-Formate
        Rule(#"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{16,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{8,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])(?:whsec_|sb_secret_|sbp_|glpat-|npm_|hf_|gsk_|xai-)[A-Za-z0-9_-]{16,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])re_(?=[A-Za-z0-9_]{0,12}[0-9])[A-Za-z0-9_]{20,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{16,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{20,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])xox[abeoprs]-[A-Za-z0-9-]{10,}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])(?:AIza[0-9A-Za-z_-]{30,}|ya29\.[0-9A-Za-z_-]{20,})"#, "[REDACTED]"),
        Rule(#"(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}"#, "[REDACTED]"),
        Rule(#"(?<![0-9])\d{8,10}:[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])"#, "[REDACTED]"),
    ]

    /// Aggressiv für Befehlszeilen: jeder `…TOKEN=`, `…KEY=`, `…SECRET=`, `…PASSWORD=`-Wert verschwindet.
    private static let commandRules: [Rule] = [
        Rule(#"(?i)(?<![A-Za-z0-9_.-])([A-Za-z0-9_.-]{0,60}?(?:token|secret|password|passwd|passphrase|key|credentials?|auth(?!or)|cookie|dsn|_pwd|_pass)[A-Za-z0-9_-]{0,60}=)(?!\[REDACTED\])"# + value, "$1[REDACTED]"),
    ]

    /// Für Terminal-Ausgabe, Code und Diffs: Literale und env-artige Zuweisungen, Code bleibt sonst lesbar.
    private static let textRules: [Rule] = [
        // password = "…", "apiKey": "…", let token: String = "…"
        Rule(#"(?i)(?<![A-Za-z0-9_])([A-Za-z0-9_.-]{0,60}?(?:token|secret|password|passwd|passphrase|api[_-]?key|private[_-]?key|access[_-]?key|_key|credential|auth(?!or)|cookie|dsn|_pwd|_pass)[A-Za-z0-9_-]{0,60}["']?(?:[ \t]{0,4}:[ \t]{0,4}[A-Za-z?]{1,30})?[ \t]{0,8}(?::=|=>|=|:)[ \t]{0,8})(?:"[^"\n]{3,}"|'[^'\n]{3,}'|`[^`\n]{3,}`)"#, "$1\"[REDACTED]\""),
        // ENV-Stil: STRIPE_SECRET_KEY=…, export API_KEY=…
        Rule(#"(?<![A-Za-z0-9_])([A-Z0-9_]{0,60}?(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|KEY|CREDENTIALS?|AUTH(?!OR)|COOKIE|DSN|_PWD|_PASS)[A-Z0-9_]{0,60}[ \t]{0,4}=[ \t]{0,4})(?!\[REDACTED\])[^\s"'`]+"#, "$1[REDACTED]"),
        // YAML/INI: ganze Zeile `api_key: abc123def`
        Rule(#"(?im)^([+\- \t]{0,12}(?:\d{1,6}:[ \t]{1,12})?[a-z0-9_.-]{0,60}?(?:token|secret|password|passwd|api[_-]?key|private[_-]?key|access[_-]?key|client[_-]?secret)[a-z0-9_-]{0,40}[ \t]{0,4}[:=][ \t]{0,4})(?!\[REDACTED\])[^\s"'(){}\[\],;<>]{6,}[ \t]*$"#, "$1[REDACTED]"),
        // Beliebige GROSS_VARIABLE mit langem Zufallswert
        Rule(#"(?<![A-Za-z0-9_])([A-Z][A-Z0-9_]{2,60}=)(?=[A-Za-z0-9+_-]{0,80}[0-9])(?=[A-Za-z0-9+_-]{0,80}[a-z])[A-Za-z0-9+_-]{32,}"#, "$1[REDACTED]"),
    ]

    private static func apply(_ rules: [Rule], to text: String) -> String {
        var out = text
        for rule in rules {
            out = rule.regex.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length),
                                                      withTemplate: rule.template)
        }
        return out
    }

    static func sanitizeCommand(_ cmd: String) -> String {
        apply(commandRules, to: apply(commonRules, to: redactKeyBlocks(cmd)))
    }

    /// Mehrzeilige Variante; die Zeilenzahl bleibt exakt erhalten.
    static func scrubSecrets(_ text: String) -> String {
        apply(textRules, to: apply(commonRules, to: redactKeyBlocks(text)))
    }

    /// Private-Key-Blöcke zeilenweise ersetzen, auch wenn Anfang oder Ende abgeschnitten ist.
    private static func redactKeyBlocks(_ text: String) -> String {
        guard text.contains("PRIVATE KEY") else { return text }
        var lines = text.components(separatedBy: "\n")
        var inside = false
        for i in lines.indices {
            let line = lines[i]
            let isMarker = line.contains("-----") && line.contains("PRIVATE KEY")
            if isMarker, line.contains("-----BEGIN") {
                inside = !line.contains("-----END")
                lines[i] = "[REDACTED PRIVATE KEY]"
            } else if isMarker, line.contains("-----END") {
                if !inside {   // BEGIN lag vor dem Ausschnitt: alles davor gehört zum Schlüssel
                    for j in 0..<i { lines[j] = "[REDACTED]" }
                }
                inside = false
                lines[i] = "[REDACTED PRIVATE KEY]"
            } else if inside {
                lines[i] = "[REDACTED]"
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Terminal

    struct ProcRow: Sendable, Equatable {
        var pid: pid_t
        var ppid: pid_t
        var stat: String
        var tty: String
        var args: String

        var name: String {
            let first = args.split(separator: " ", maxSplits: 1).first.map(String.init) ?? args
            var base = (first as NSString).lastPathComponent
            if base.hasPrefix("-") { base.removeFirst() }
            return base
        }
        var isForeground: Bool { stat.contains("+") }
    }

    struct TerminalSession: Sendable, Equatable {
        var tty: String
        var shell: ProcRow?
        var foreground: ProcRow?
        var depth: Int
    }

    private static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "nu", "tcsh", "ksh"]
    private static let wrappers: Set<String> = ["login", "tmux", "screen"]

    static func parsePS(_ output: String) -> [ProcRow] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard f.count == 5, let pid = pid_t(f[0]), let ppid = pid_t(f[1]) else { return nil }
            return ProcRow(pid: pid, ppid: ppid, stat: String(f[2]), tty: String(f[3]),
                           args: String(f[4]).trimmingCharacters(in: .whitespaces))
        }
    }

    /// Eine Sitzung je TTY unter `root`: tiefste Shell und der oberste Vordergrund-Befehl (z. B. `claude`, nicht dessen Kinder).
    static func terminalSessions(rows: [ProcRow], root: pid_t) -> [TerminalSession] {
        var children: [pid_t: [ProcRow]] = [:]
        for r in rows where r.pid != r.ppid { children[r.ppid, default: []].append(r) }
        var queue: [(pid_t, Int)] = [(root, 0)], head = 0
        var seen: Set<pid_t> = [root]
        var sessions: [String: TerminalSession] = [:]
        var shellDepth: [String: Int] = [:]
        while head < queue.count {
            let (pid, depth) = queue[head]; head += 1
            for child in (children[pid] ?? []).sorted(by: { $0.pid < $1.pid }) where seen.insert(child.pid).inserted {
                queue.append((child.pid, depth + 1))
                guard child.tty != "??", child.tty != "-" else { continue }
                var s = sessions[child.tty] ?? TerminalSession(tty: child.tty, depth: 0)
                s.depth = max(s.depth, depth + 1)
                if shells.contains(child.name) {
                    if depth + 1 >= (shellDepth[child.tty] ?? 0) { s.shell = child; shellDepth[child.tty] = depth + 1 }
                } else if child.isForeground, !wrappers.contains(child.name), s.foreground == nil {
                    s.foreground = child   // Breitensuche: der erste Treffer ist der oberste
                }
                sessions[child.tty] = s
            }
        }
        return sessions.values.filter { $0.shell != nil || $0.foreground != nil }.sorted { $0.tty < $1.tty }
    }

    /// Welcher Tab ist vorne? ps weiß das nicht: Fenstertitel schlägt letzte Tastatureingabe (atime des TTY).
    private static func pickSession(_ sessions: [TerminalSession], title: String?) -> (TerminalSession, String?, Bool)? {
        let t = (title ?? "").lowercased()
        let scored = sessions.map { s -> (TerminalSession, String?, Int, Double) in
            let dir = s.foreground.flatMap { workingDirectory(of: $0.pid) } ?? s.shell.flatMap { workingDirectory(of: $0.pid) }
            var score = 0
            if !t.isEmpty {
                // `/` und der Home-Ordner stehen in fast jedem Titel und unterscheiden nichts
                if let dir, dir != "/", dir != NSHomeDirectory() {
                    let base = (dir as NSString).lastPathComponent.lowercased()
                    if t.contains(dir.lowercased()) || t.contains(DeepAppSnapshot.shortPath(dir, maxChars: 500).lowercased()) {
                        score += 4
                    } else if base.count >= 3, t.contains(base) {
                        score += 2
                    }
                }
                if let name = s.foreground?.name.lowercased(), name.count >= 3, t.contains(name) { score += 1 }
            }
            var st = stat()
            let lastInput = fstatat(AT_FDCWD, "/dev/" + s.tty, &st, 0) == 0
                ? Double(st.st_atimespec.tv_sec) + Double(st.st_atimespec.tv_nsec) / 1e9 : 0
            return (s, dir, score, lastInput)
        }
        guard let best = scored.max(by: { ($0.2, $0.3, $0.0.depth) < ($1.2, $1.3, $1.0.depth) }) else { return nil }
        return (best.0, best.1, best.2 > 0)
    }

    private static func captureTerminal(app: FrontApp?, ctx: DictationContext, axApp: AXUIElement?, deadline: Deadline) -> DeepAppSnapshot? {
        // AX zuerst: kostet wenig und darf nie hinter langsamen Unterprozessen verhungern.
        var rawText: String?
        switch focusedTerminalText(app: app, axApp: axApp) {
        case .secure: return nil
        case .text(let t): rawText = t
        case .none: break
        }
        if rawText == nil { rawText = ctx.screenSnippet.map { $0.replacingOccurrences(of: " · ", with: "\n") } }

        var snap = DeepAppSnapshot(kind: "Terminal")
        var command: String?
        if let pid = app?.pid, pid > 1,
           let ps = runProcess("/bin/ps", ["-axww", "-o", "pid=,ppid=,stat=,tty=,args="],
                               timeout: min(processTimeout, deadline.remaining), maxBytes: 4 << 20), ps.status == 0 {
            let sessions = terminalSessions(rows: parsePS(ps.output), root: pid)
            if let (session, dir, byTitle) = pickSession(sessions, title: ctx.windowTitle) {
                snap.workingDirectory = dir
                command = session.foreground?.args
                if sessions.count > 1 {
                    snap.extraNotes.append("\(sessions.count) Terminal-Sitzungen offen, gewählt nach \(byTitle ? "Fenstertitel" : "letzter Eingabe") (Tab nicht sicher bestimmbar)")
                }
            }
        }
        if let command {
            snap.foregroundCommand = clip(sanitizeCommand(command), commandMaxChars)
        }

        let sensitiveDir = snap.workingDirectory.map { isSensitivePath($0 + "/x") } ?? false
        if sensitiveDir || command.map(touchesSensitivePath) == true {
            snap.extraNotes.append("Terminal-Inhalt ausgelassen: sensibler Ordner oder Befehl")
        } else if let rawText {
            snap.terminalTail = terminalTail(from: rawText)
        }
        if let dir = snap.workingDirectory, !sensitiveDir, let git = gitInfo(forDirectory: dir, deadline: deadline) {
            snap.apply(git)
        }
        return snap
    }

    /// Nennt der Befehl eine gesperrte Datei (`vim .env`, `less ~/.aws/credentials`)?
    static func touchesSensitivePath(_ command: String) -> Bool {
        command.split(whereSeparator: { " \t=<>|;&()\"'".contains($0) }).dropFirst().contains { word in
            let w = String(word)
            guard !w.hasPrefix("-"), w.contains("/") || w.contains(".") || w.hasPrefix("id_") else { return false }
            return !w.contains("://") && isSensitivePath(w)
        }
    }

    private static let fileViewers = try! NSRegularExpression(
        pattern: #"(?:^|[\s;&|$%\x{276F}>#])(?:cat|bat|less|more|head|tail|nl|grep|rg|awk|sed|vim|nvim|vi|nano|strings|xxd|base64)[ \t]+[^\n]*"#)

    /// Die letzten Zeilen (Fehler stehen unten): erst bereinigen, dann von vorne kürzen, nie hinten.
    static func terminalTail(from raw: String, maxLines: Int = tailMaxLines, maxChars: Int = tailMaxChars) -> String? {
        let window = String(raw.suffix(60_000)).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = scrubSecrets(window).components(separatedBy: "\n").compactMap { line -> String? in
            var l = Substring(line)
            while let last = l.last, last.isWhitespace || last == "\0" { l.removeLast() }
            return l.isEmpty ? nil : String(l)
        }
        // Wurde gerade eine gesperrte Datei ausgegeben (`cat .env`), endet der Ausschnitt an diesem Befehl.
        if let i = lines.indices.first(where: { i in
            let ns = lines[i] as NSString
            guard let m = fileViewers.firstMatch(in: lines[i], range: NSRange(location: 0, length: ns.length)) else { return false }
            return touchesSensitivePath(ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: " \t;&|$%\u{276F}>#")))
        }) {
            lines = Array(lines[...i]) + ["[Ausgabe ausgelassen: sensible Datei]"]
        }
        var tail = Array(lines.suffix(maxLines))
        var total = tail.reduce(0) { $0 + $1.count + 1 }
        while tail.count > 1, total - 1 > maxChars {
            total -= tail.removeFirst().count + 1
        }
        guard !tail.isEmpty else { return nil }
        let joined = tail.joined(separator: "\n")
        return joined.count > maxChars ? "…" + String(joined.suffix(maxChars - 1)) : joined
    }

    private enum AXText { case secure, text(String), none }

    private static func focusedTerminalText(app: FrontApp?, axApp: AXUIElement?) -> AXText {
        guard AXIsProcessTrusted() else { return .none }
        let root: AXUIElement
        if let axApp { root = axApp }
        else if let pid = app?.pid, pid > 1 { root = AXUIElementCreateApplication(pid) }
        else { return .none }
        AXUIElementSetMessagingTimeout(root, 0.04)
        // `axApp` darf App-Element oder bereits das fokussierte Element sein.
        let element = axElement(root, kAXFocusedUIElementAttribute) ?? root
        if ContextCapture.isSecure(element) { return .secure }
        AXUIElementSetMessagingTimeout(element, 0.05)
        guard axValue(element, kAXRoleAttribute) as? String == "AXTextArea",
              let text = axValue(element, kAXValueAttribute) as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        return .text(text)
    }

    // MARK: - Lokaler Dev-Server

    /// Port einer lokalen Adresse (`localhost`, `127.0.0.1`, `[::1]`), sonst nil.
    static func localPort(fullURL: String?, domain: String?) -> Int? {
        func isLocal(_ host: String) -> Bool {
            let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "0.0.0.0" || h.hasSuffix(".localhost")
        }
        if let fullURL, !fullURL.isEmpty {
            guard let c = URLComponents(string: fullURL), let scheme = c.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", let host = c.host, isLocal(host) else { return nil }
            let port = c.port ?? (scheme == "https" ? 443 : 80)
            return (1...65535).contains(port) ? port : nil
        }
        // Nur die Domain: ohne ausdrücklichen Port wäre jede Zuordnung geraten.
        guard let domain, let c = URLComponents(string: "http://" + domain), let host = c.host, isLocal(host),
              let port = c.port, (1...65535).contains(port) else { return nil }
        return port
    }

    /// `lsof -Fpc`: `p<PID>` gefolgt von `c<Befehl>`.
    static func parseLsof(_ output: String) -> [(pid: pid_t, command: String)] {
        var out: [(pid_t, String)] = []
        var pid: pid_t?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") { pid = pid_t(line.dropFirst()) }
            else if line.hasPrefix("c"), let p = pid {
                if !out.contains(where: { $0.0 == p }) { out.append((p, String(line.dropFirst()))) }
            }
        }
        return out
    }

    private static func captureLocalhost(port: Int, deadline: Deadline) -> DeepAppSnapshot? {
        guard let r = runProcess("/usr/sbin/lsof", ["-nP", "-b", "-w", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"],
                                 timeout: min(processTimeout, deadline.remaining)) else { return nil }
        let listeners = parseLsof(r.output)
        guard !listeners.isEmpty else { return nil }
        let resolved = listeners.prefix(4).map { ($0, workingDirectory(of: $0.pid, deadline: deadline)) }
        // Bevorzugt den Prozess mit echtem Projektordner (Proxys und Daemons laufen in `/`).
        let best = resolved.first { ($0.1 ?? "/") != "/" } ?? resolved[0]
        var snap = DeepAppSnapshot(kind: "Localhost Dev-Server")
        var info = "Port \(port) → \(best.0.command) (PID \(best.0.pid))"
        if let dir = best.1, dir != "/" {
            snap.workingDirectory = dir
            info += " in \(dir)"
        }
        snap.localServerInfo = info
        if let dir = snap.workingDirectory, !isSensitivePath(dir + "/x"), let git = gitInfo(forDirectory: dir, deadline: deadline) {
            snap.apply(git)
        }
        return snap
    }

    /// Arbeitsverzeichnis direkt vom Kernel (kein Unterprozess); `lsof` nur als Rückfall innerhalb einer Frist.
    static func workingDirectory(of pid: pid_t, deadline: Deadline? = nil) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size {
            let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty { return path }
        }
        guard let deadline, deadline.remaining > 0.02,
              let r = runProcess("/usr/sbin/lsof", ["-a", "-p", "\(pid)", "-d", "cwd", "-Fn"],
                                 timeout: min(processTimeout, deadline.remaining)) else { return nil }
        return r.output.split(separator: "\n").first { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
    }

    // MARK: - Editor & Wissens-Apps

    private static let editorMarkers = ["xcode", "antigravity", "cursor", "todesktop.230313mzl4w4u92", "vscode", "zed", "textedit", "zettlr", "sublime"]

    private static func captureDocument(bundleID: String, ctx: DictationContext, deadline: Deadline) -> DeepAppSnapshot? {
        let isObsidian = bundleID.contains("obsidian") || bundleID == "md.obsidian"
        let isEditor = editorMarkers.contains { bundleID.contains($0) }
        let doc = ctx.documentPath.flatMap { $0.isEmpty ? nil : $0 }
        guard doc != nil || !(ctx.repoRoot ?? "").isEmpty else { return nil }

        var snap = DeepAppSnapshot(kind: isObsidian ? "Obsidian" : (isEditor || doc != nil ? "Editor" : "Git-Repo"))
        var isDirectory: ObjCBool = false
        let exists = doc.map { FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) } ?? false
        var activeFile: String?
        if let doc, exists, !isDirectory.boolValue {
            activeFile = doc
            snap.activeFile = doc
            if isSensitiveFile(doc) {
                snap.extraNotes.append("Dateiinhalt gesperrt (sensible Datei)")
            } else if let content = readTextFile(doc) {
                let lines = content.components(separatedBy: "\n")
                let match = cursorLine(in: content, before: ctx.before, selected: ctx.selectedText, after: ctx.after)
                snap.cursorLine = match?.line
                snap.fileSnippet = snippet(lines: scrubSecrets(content).components(separatedBy: "\n"), cursor: match?.line)
                if match?.ambiguous == true { snap.extraNotes.append("Cursorzeile mehrdeutig (Textstelle kommt mehrfach vor)") }
                if isObsidian || ["md", "markdown"].contains((doc as NSString).pathExtension.lowercased()) {
                    let headings = markdownHeadings(lines)
                    if !headings.isEmpty { snap.extraNotes.append("Überschriften: " + clip(scrubSecrets(headings.joined(separator: " | ")), 400)) }
                }
            }
        }
        let parent = doc.map { exists && isDirectory.boolValue ? $0 : ($0 as NSString).deletingLastPathComponent }
        if let dir = (ctx.repoRoot.flatMap { $0.isEmpty ? nil : $0 }) ?? parent, !isSensitivePath(dir + "/x"),
           let git = gitInfo(forDirectory: dir, activeFile: activeFile, deadline: deadline) {
            snap.workingDirectory = git.root
            snap.apply(git)
        }
        return snap
    }

    /// Nur reguläre Textdateien bis 512 KB; Binärdateien (NUL-Byte, kein UTF-8) werden ignoriert.
    static func readTextFile(_ path: String) -> String? {
        guard !isSensitiveFile(path) else { return nil }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var st = stat()
        guard fstatat(AT_FDCWD, resolved, &st, 0) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(maxFileBytes),
              st.st_flags & UInt32(SF_DATALESS) == 0,   // iCloud-Platzhalter nie nachladen
              let data = FileManager.default.contents(atPath: resolved), data.count <= maxFileBytes,
              !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// 1-basierte Cursorzeile aus dem AX-Text rund um den Cursor bzw. der Auswahl.
    static func cursorLine(in content: String, before: String?, selected: String?, after: String?) -> (line: Int, ambiguous: Bool)? {
        let ns = content as NSString
        let b = (before ?? "").replacingOccurrences(of: "\r\n", with: "\n")
        let s = (selected ?? "").replacingOccurrences(of: "\r\n", with: "\n")
        let a = (after ?? "").replacingOccurrences(of: "\r\n", with: "\n")
        let bShort = String(b.suffix(80)), aShort = String(a.prefix(40))
        // (Suchtext, Versatz des Cursors darin), vom genauesten zum gröbsten
        var candidates: [(String, Int)] = []
        if !s.isEmpty {
            candidates.append((bShort + s + aShort, (bShort as NSString).length))
            candidates.append((s, 0))
        } else {
            candidates.append((b + a, (b as NSString).length))
            candidates.append((bShort + aShort, (bShort as NSString).length))
            candidates.append((b, (b as NSString).length))
            candidates.append((bShort, (bShort as NSString).length))
        }
        var firstAmbiguous: Int?
        for (needle, offset) in candidates where needle.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 {
            let first = ns.range(of: needle, options: .literal)
            guard first.location != NSNotFound else { continue }
            let rest = NSRange(location: first.location + 1, length: ns.length - first.location - 1)
            let again = rest.length > 0 && ns.range(of: needle, options: .literal, range: rest).location != NSNotFound
            let line = ns.substring(to: min(ns.length, first.location + offset)).utf8.reduce(1) { $0 + ($1 == 10 ? 1 : 0) }
            if !again { return (line, false) }
            if firstAmbiguous == nil { firstAmbiguous = line }
        }
        return firstAmbiguous.map { ($0, true) }
    }

    /// ~35 Zeilen um den Cursor, sonst die ersten 40, im Format `12: Inhalt`.
    static func snippet(lines: [String], cursor: Int?) -> String? {
        var all = lines
        if all.last?.isEmpty == true { all.removeLast() }
        guard !all.isEmpty else { return nil }
        let focus = cursor.map { min(max($0, 1), all.count) }
        var lo = focus.map { max(1, $0 - snippetRadius) } ?? 1
        var hi = focus.map { min(all.count, $0 + snippetRadius) } ?? min(all.count, headLines)
        func row(_ n: Int) -> String { "\(n): \(clip(all[n - 1], 220))" }
        var total = (lo...hi).reduce(0) { $0 + row($1).count + 1 }
        // Zu lang: von der Seite kürzen, die weiter vom Cursor weg ist
        while hi > lo, total > snippetMaxChars {
            if let focus, focus - lo > hi - focus { total -= row(lo).count + 1; lo += 1 }
            else { total -= row(hi).count + 1; hi -= 1 }
        }
        return (lo...hi).map(row).joined(separator: "\n")
    }

    static func markdownHeadings(_ lines: [String], limit: Int = 12) -> [String] {
        var out: [String] = [], inFence = false
        for line in lines {
            if line.hasPrefix("```") { inFence.toggle(); continue }
            guard !inFence, line.hasPrefix("#") else { continue }
            let level = line.prefix { $0 == "#" }.count
            guard level <= 6, line.dropFirst(level).first == " " else { continue }
            out.append(clip(line.trimmingCharacters(in: .whitespaces), 80))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: - Finder

    private static func captureFinder(ctx: DictationContext, axApp: AXUIElement?, deadline: Deadline) -> DeepAppSnapshot? {
        var snap = DeepAppSnapshot(kind: "Finder")
        if let axApp { snap.selectedFiles = finderSelection(axApp, deadline: deadline) }
        if let folder = ctx.documentPath, !folder.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue {
                let dir = folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
                snap.workingDirectory = dir
                if !isSensitivePath(dir + "/x") {
                    if let n = visibleItemCount(dir) { snap.extraNotes.append("Ordner enthält \(n.count)\(n.capped ? "+" : "") Objekte") }
                    if let git = gitInfo(forDirectory: dir, deadline: deadline) { snap.apply(git) }
                }
            }
        }
        return snap
    }

    private static func visibleItemCount(_ dir: String, cap: Int = 5_000) -> (count: Int, capped: Bool)? {
        guard let handle = opendir(dir) else { return nil }
        defer { closedir(handle) }
        var n = 0
        while let entry = readdir(handle) {
            if withUnsafeBytes(of: entry.pointee.d_name, { $0.first == UInt8(ascii: ".") }) { continue }
            n += 1
            if n >= cap { return (n, true) }
        }
        return (n, false)
    }

    /// Ausgewählte Namen aus `AXSelectedRows`/`AXSelectedChildren` (Liste, Spalten, Symbole), begrenzte Breitensuche.
    private static func finderSelection(_ axApp: AXUIElement, deadline: Deadline) -> [String] {
        let limit = Deadline(seconds: min(0.07, deadline.remaining))
        AXUIElementSetMessagingTimeout(axApp, 0.03)
        guard let window = axElement(axApp, kAXFocusedWindowAttribute) else { return [] }
        var queue = [window], head = 0, names: [String] = []
        while head < queue.count, head < 160, limit.remaining > 0, names.isEmpty {
            let el = queue[head]; head += 1
            AXUIElementSetMessagingTimeout(el, 0.02)
            for attr in [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute] {
                guard let selected = axValue(el, attr) as? [AXUIElement] else { continue }
                for item in selected.prefix(maxSelected) where limit.remaining > 0 {
                    if let name = itemName(item, depth: 0), !names.contains(name) { names.append(name) }
                }
                if !names.isEmpty { break }
            }
            if queue.count < 400, let kids = axValue(el, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: kids.prefix(30))
            }
        }
        return Array(names.prefix(maxSelected))
    }

    private static func itemName(_ el: AXUIElement, depth: Int) -> String? {
        AXUIElementSetMessagingTimeout(el, 0.02)
        for attr in ["AXFilename", kAXTitleAttribute, kAXValueAttribute] {
            if let s = axValue(el, attr) as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty {
                return clip(scrubSecrets(s.components(separatedBy: .newlines).joined(separator: " ")), 160)
            }
        }
        if let url = axValue(el, kAXURLAttribute) as? URL, url.isFileURL { return url.lastPathComponent }
        guard depth < 3, let kids = axValue(el, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for kid in kids.prefix(6) {
            if let name = itemName(kid, depth: depth + 1) { return name }
        }
        return nil
    }

    private static func axValue(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &out) == .success else { return nil }
        return out
    }

    private static func axElement(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let raw = axValue(element, attr), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    // MARK: - Git

    struct GitInfo: Sendable, Equatable {
        var root: String
        var branch: String?
        var head: String?
        var statusShort: [String] = []
        var changedCount = 0
        var diffStat: String?
        var diffSnippet: String?
        /// Ein Aufruf lief in die Frist: fehlende Angaben heißen dann nicht „sauber“.
        var incomplete = false
    }

    /// Nur lesend und gehärtet: keine Index-Schreibzugriffe, keine Hooks, kein fsmonitor, kein externer Diff/Textconv,
    /// keine Signaturprüfung, nie eine Passwortabfrage. Jeder Aufruf hat eine harte Frist (höchstens 0,5 s).
    private static func git(_ dir: String, _ args: [String], deadline: Deadline?) -> String? {
        let timeout = min(gitTimeout, deadline?.remaining ?? gitTimeout)
        let base = ["--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                    "-c", "core.quotepath=false", "-c", "color.ui=false", "-c", "log.showSignature=false", "-C", dir]
        guard let r = runProcess("/usr/bin/git", base + args, timeout: timeout), r.status == 0 || r.truncated else { return nil }
        return r.output
    }

    static func gitInfo(forDirectory dir: String, activeFile: String? = nil, deadline: Deadline? = nil) -> GitInfo? {
        guard !dir.isEmpty,
              let top = git(dir, ["rev-parse", "--show-toplevel"], deadline: deadline)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !top.isEmpty else { return nil }
        var info = GitInfo(root: top)

        let diffFlags = ["--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=all"]
        let calls: [[String]] = [
            ["rev-parse", "--abbrev-ref", "HEAD"],
            ["log", "-1", "--oneline", "--no-show-signature", "--no-decorate"],
            ["status", "--short", "--untracked-files=normal", "--ignore-submodules=all"],
            ["diff", "--stat=100"] + diffFlags + ["HEAD", "--"],
            ["diff", "--name-only", "-z"] + diffFlags + ["HEAD", "--"],
        ]
        let results = ResultBox(count: calls.count)
        let group = DispatchGroup()
        for (i, args) in calls.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                results.set(i, git(top, args, deadline: deadline))
            }
        }
        group.wait()   // jeder Aufruf ist durch seine eigene Frist begrenzt

        info.branch = results.get(0)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if info.branch == nil {   // Repo ohne Commit
            info.branch = git(top, ["symbolic-ref", "--short", "-q", "HEAD"], deadline: deadline)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let head = results.get(1)?.trimmingCharacters(in: .whitespacesAndNewlines), !head.isEmpty {
            info.head = clip(scrubSecrets(head), 160)
        }
        info.incomplete = results.get(2) == nil || (info.head != nil && (results.get(3) == nil || results.get(4) == nil))
        let status = (results.get(2) ?? "").split(separator: "\n").map(String.init)
        info.changedCount = status.count
        info.statusShort = status.prefix(statusMaxLines).map { clip(scrubSecrets($0), 200) }

        var stat = (results.get(3) ?? "").split(separator: "\n").map(String.init)
        if stat.count > diffStatMaxLines {   // die Summenzeile am Ende bleibt erhalten
            stat = Array(stat.prefix(diffStatMaxLines - 1)) + [stat[stat.count - 1]]
        }
        if !stat.isEmpty { info.diffStat = scrubSecrets(stat.joined(separator: "\n")) }

        // Diff nur für ausdrücklich erlaubte Pfade: erst Namen holen, sperren, dann gezielt diffen.
        let changed = (results.get(4) ?? "").split(separator: "\0").map(String.init)
        var targets = changed.filter { !isSensitivePath($0) && !isSensitiveFile(top + "/" + $0) }
        if let activeFile {
            let file = URL(fileURLWithPath: activeFile).resolvingSymlinksInPath().path
            let root = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
            if file.hasPrefix(root + "/") {
                let rel = String(file.dropFirst(root.count + 1))
                if isSensitivePath(activeFile) || isSensitivePath(rel) { targets = [] }
                else if targets.contains(rel) { targets = [rel] }
            }
        }
        if !targets.isEmpty {
            let specs = targets.prefix(40).map { ":(top,literal)" + $0 }
            if let diff = git(top, ["diff", "--unified=2"] + diffFlags + ["HEAD", "--"] + specs, deadline: deadline) {
                info.diffSnippet = compactDiff(diff)
            } else {
                info.incomplete = true
            }
        }
        return info
    }

    private static func compactDiff(_ diff: String) -> String? {
        var lines = scrubSecrets(diff).components(separatedBy: "\n").filter { !$0.hasPrefix("index ") }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return nil }
        var out: [String] = [], chars = 0
        for line in lines {
            let l = clip(line, 220)
            if out.count >= diffMaxLines - 1 || chars + l.count + 1 > diffMaxChars - 40 {
                out.append("… (\(lines.count - out.count) weitere Zeilen)")
                break
            }
            out.append(l)
            chars += l.count + 1
        }
        return out.joined(separator: "\n")
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String?]
        init(count: Int) { values = Array(repeating: nil, count: count) }
        func set(_ i: Int, _ v: String?) { lock.withLock { values[i] = v } }
        func get(_ i: Int) -> String? { lock.withLock { values[i] } }
    }

    // MARK: - Unterprozesse

    struct Deadline: Sendable {
        private let end: UInt64
        init(seconds: TimeInterval) { end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1e9) }
        var remaining: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= end ? 0 : Double(end - now) / 1e9
        }
    }

    struct ProcessOutput: Sendable {
        var status: Int32
        var output: String
        var truncated: Bool
    }

    /// Synchron mit harter Frist und Ausgabe-Obergrenze. nil bei Startfehler oder Zeitüberschreitung (Prozess wird beendet).
    static func runProcess(_ path: String, _ args: [String], timeout: TimeInterval, maxBytes: Int = 512 * 1024) -> ProcessOutput? {
        guard timeout > 0.005 else { return nil }
        let deadline = Deadline(seconds: timeout)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["GIT_OPTIONAL_LOCKS"] = "0"      // `status` schreibt nie den Index (keine Kollision mit laufenden Agenten)
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "en_US.UTF-8"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }

        func abort() {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            _ = done.wait(timeout: .now() + 0.1)
        }
        let fd = pipe.fileHandleForReading.fileDescriptor
        defer { try? pipe.fileHandleForReading.close() }
        var data = Data(), truncated = false
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let left = deadline.remaining
            guard left > 0 else { abort(); return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(max(1, (left * 1000).rounded(.up))))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { abort(); return nil }
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.count >= maxBytes { truncated = true; break }
        }
        if truncated {
            abort()
            return ProcessOutput(status: -1, output: String(decoding: data, as: UTF8.self), truncated: true)
        }
        guard done.wait(timeout: .now() + max(0.02, deadline.remaining)) == .success else { abort(); return nil }
        return ProcessOutput(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self), truncated: false)
    }

    private static func clip(_ s: String, _ max: Int) -> String {
        s.count > max ? String(s.prefix(max - 1)) + "…" : s
    }

    // MARK: - Instant-Blur: Text-Schwärzung

    /// Suchbegriffe aus den unter den Blur-Rechtecken gelesenen UI-Texten.
    static func redactionNeedles(from strings: [String]) -> [String] {
        var needles = Set<String>()
        for raw in strings {
            let lines = raw.precomposedStringWithCanonicalMapping.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let multiline = lines.count > 1
            for line in lines where line.count >= (multiline ? 4 : 3) {
                needles.insert(line.lowercased())
                for word in line.split(whereSeparator: { $0.isWhitespace || "·|<>()[]{}\"'„“,;".contains($0) }) {
                    let token = word.trimmingCharacters(in: CharacterSet(charactersIn: ".:!?-–—"))
                    let identifier = (token.contains("@") && token.count >= 4)
                        || (token.count >= 6 && token.contains(where: \.isNumber))
                    // Bei mehrzeiligen Funden auch einzelne markante Wörter (Namen, Kennungen)
                    if identifier || (multiline && token.count >= 6) { needles.insert(token.lowercased()) }
                }
            }
        }
        return needles.sorted { ($0.count, $1) > ($1.count, $0) }
    }

    /// Ersetzt jedes Vorkommen (ohne Groß-/Kleinschreibung) durch `[VERDECKT]`. Treffer werden zuerst gesammelt und
    /// überlappende Bereiche vereinigt, damit das Ergebnis deterministisch ist. Kurze Begriffe nur als ganzes Wort.
    static func redact(strings: [String], in text: String?) -> String? {
        guard let text else { return nil }
        let needles = redactionNeedles(from: strings)
        guard !needles.isEmpty, !text.isEmpty else { return text }
        let normalized = text.precomposedStringWithCanonicalMapping
        let ns = normalized as NSString
        var ranges: [NSRange] = []
        for needle in needles {
            var pattern = needle.split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
            if needle.count < 5 { pattern = #"(?<![\p{L}\p{N}])"# + pattern + #"(?![\p{L}\p{N}])"# }
            guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            ranges += re.matches(in: normalized, range: NSRange(location: 0, length: ns.length)).map(\.range)
        }
        guard !ranges.isEmpty else { return text }
        ranges.sort { ($0.location, $0.length) < ($1.location, $1.length) }
        var merged: [NSRange] = []
        for r in ranges {
            if let last = merged.last, r.location < NSMaxRange(last) {
                merged[merged.count - 1].length = max(NSMaxRange(last), NSMaxRange(r)) - last.location
            } else {
                merged.append(r)
            }
        }
        let out = NSMutableString(string: normalized)
        for r in merged.reversed() { out.replaceCharacters(in: r, with: redactionMarker) }
        return out as String
    }

    static func redactSnapshot(_ snap: DeepAppSnapshot, secrets: [String]) -> DeepAppSnapshot {
        guard !redactionNeedles(from: secrets).isEmpty else { return snap }
        func r(_ s: String?) -> String? { redact(strings: secrets, in: s) }
        func rr(_ list: [String]) -> [String] { list.map { r($0) ?? $0 } }
        var out = snap
        out.workingDirectory = r(snap.workingDirectory)
        out.foregroundCommand = r(snap.foregroundCommand)
        out.terminalTail = r(snap.terminalTail)
        out.activeFile = r(snap.activeFile)
        out.fileSnippet = r(snap.fileSnippet)
        out.gitBranch = r(snap.gitBranch)
        out.gitHead = r(snap.gitHead)
        out.gitStatusShort = rr(snap.gitStatusShort)
        out.gitDiffStat = r(snap.gitDiffStat)
        out.gitDiffSnippet = r(snap.gitDiffSnippet)
        out.localServerInfo = r(snap.localServerInfo)
        out.selectedFiles = rr(snap.selectedFiles)
        out.extraNotes = rr(snap.extraNotes)
        return out
    }
}

extension DeepAppSnapshot {
    mutating func apply(_ git: DeepAppContext.GitInfo) {
        gitBranch = git.branch
        gitHead = git.head
        gitStatusShort = git.statusShort
        gitChangedCount = git.changedCount
        gitDiffStat = git.diffStat
        gitDiffSnippet = git.diffSnippet
        if git.incomplete { extraNotes.append("Git-Angaben unvollständig (Zeitbudget oder git-Fehler)") }
        if git.changedCount > git.statusShort.count {
            extraNotes.append("git status: \(git.changedCount) Einträge, \(git.statusShort.count) gezeigt")
        }
    }
}
