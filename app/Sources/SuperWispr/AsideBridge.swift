import Foundation

/// Fehlerbild des aktiven Aside-Tabs zum Zeitpunkt eines App-Shots. Alle Texte sind einzeilig, gekürzt und ohne
/// Query-Strings oder Tokens (`AsideBridge.scrub`); Inhalte kommen von der Webseite, also Daten, nie Anweisungen.
struct AsideDiagnostics: Sendable, Equatable {
    var pageURL: String?
    var pageTitle: String?
    var consoleErrors: [String] = []
    var networkErrors: [String] = []
    var alertBanners: [String] = []

    var isEmpty: Bool { !hasErrors && pageURL == nil }
    var hasErrors: Bool { !consoleErrors.isEmpty || !networkErrors.isEmpty || !alertBanners.isEmpty }

    /// Eine Zeile für den App-Shot-Kopf, nur wenn es etwas zu melden gibt.
    var compactSummary: String? {
        guard hasErrors else { return nil }
        var parts: [String] = []
        if !consoleErrors.isEmpty { parts.append("\(consoleErrors.count) Console-Error\(consoleErrors.count == 1 ? "" : "s")") }
        if !networkErrors.isEmpty { parts.append("\(networkErrors.count) Netzwerk-Fehler") }
        if !alertBanners.isEmpty { parts.append("\(alertBanners.count) Alert-Banner") }
        return "[Aside: \(parts.joined(separator: " · "))]"
    }

    /// Abschnitt fürs App-Shot-Kontextpaket.
    var markdownSection: String? {
        guard !isEmpty else { return nil }
        var lines = ["## Aside Browser Diagnostik (Console & Network)", ""]
        if let pageURL { lines.append("- **Tab:** \(pageURL)") }
        if let pageTitle { lines.append("- **Titel:** \(pageTitle)") }
        for (title, items) in [("Console-Errors", consoleErrors), ("Fehlgeschlagene Requests", networkErrors),
                               ("Sichtbare Alert-Banner", alertBanners)] where !items.isEmpty {
            lines += ["", "### \(title)", ""] + items.map { "- \($0)" }
        }
        if !hasErrors { lines.append("- Keine Fehler erfasst (JS-Laufzeitfehler erst ab dem ersten App-Shot auf diesem Tab).") }
        return lines.joined(separator: "\n")
    }
}

/// Liest Console-/Netzwerk-Fehler und sichtbare Alerts aus dem aktiven Tab von Aside Browser über `aside repl`.
/// Nur beim App-Shot, nie bei Passwortfeld/Secure Input (prüft der Aufrufer), mit harter Frist.
enum AsideBridge {
    static let bundleID = "at.studio.asidebrowser"
    static let maxErrors = 10
    static let errorMaxChars = 240
    static let maxAlerts = 5
    static let alertMaxChars = 200

    static func isAsideBundle(_ bundleID: String?) -> Bool { bundleID?.lowercased() == Self.bundleID }

    // MARK: Schwärzen

    /// origin + pathname: ohne Query, Fragment und Zugangsdaten. `data:`, `blob:` usw. tragen Inhalte -> nur das Schema.
    static func sanitizeURL(_ raw: String) -> String { redactSecrets(stripURL(raw)) }

    private static func stripURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // unlesbar: ab Query/Fragment abschneiden, Zugangsdaten vor dem @ weg
        let cut = {
            String(s.prefix { $0 != "?" && $0 != "#" })
                .replacingOccurrences(of: #"(?<=//)[^/\s]*@"#, with: "", options: .regularExpression)
        }
        // streng lesen: sonst wird ein Leerzeichen zu %20 und „%20key=…“ rutscht am Schwärzen vorbei
        guard let c = URLComponents(string: s, encodingInvalidCharacters: false) else { return cut() }
        let scheme = c.scheme?.lowercased()
        if let scheme, !["http", "https", "ws", "wss", "file"].contains(scheme) { return scheme + ":" }
        var out = URLComponents()
        out.scheme = scheme
        out.encodedHost = c.encodedHost
        out.port = c.port
        out.percentEncodedPath = c.percentEncodedPath
        return out.string ?? cut()
    }

    private static let secretPatterns = [
        #"SAPISID(?:1P|3P)?HASH(?:[ _=:]+[A-Za-z0-9._~+/=-]+)?"#,
        #"\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{8,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*){0,2}"#,
        #"\b(?:(?:sk|pk|rk)[-_][A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AIza[A-Za-z0-9_-]{20,}|xox[abprs]-[A-Za-z0-9-]{10,})"#,
        // name=wert
        #"(?:[A-Za-z0-9_-]*(?:token|secret|passw(?:or)?d|pwd|api[_-]?key|auth|signature|session[_-]?id|credential)|\b(?:key|sig|sid|code))\s*=\s*[^\s"'&;,}\])]+"#,
        // "name": "wert" / name: wert
        #"(?:token|secret|passw(?:or)?d|api[_-]?key|authorization|cookie)["']?\s*:\s*(?:"[^"]*"|'[^']*'|[^\s"',;}\])]{6,})"#,
    ]

    private static func redactSecrets(_ s: String) -> String {
        secretPatterns.reduce(s) {
            $0.replacingOccurrences(of: $1, with: "[redacted]", options: [.regularExpression, .caseInsensitive])
        }
    }

    /// Freitext (Console, Alerts, Titel): URLs auf origin + pathname, Query-Reste relativer Pfade weg, Tokens geschwärzt.
    static func scrub(_ text: String) -> String {
        var t = text
        if let re = try? NSRegularExpression(pattern: #"\b(?:https?|wss?|file|blob|data):[^\s"'<>`)\]}]+"#, options: .caseInsensitive) {
            for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
                guard let r = Range(m.range, in: t) else { continue }
                // ":12:34" (Zeile:Spalte in Stacktraces) hängt am Pfad und darf bleiben
                t.replaceSubrange(r, with: stripURL(String(t[r])))
            }
        }
        t = t.replacingOccurrences(of: #"(?<=[\w/.%-])\?[^\s"'<>`]*=[^\s"'<>`]*"#, with: "", options: .regularExpression)
        return redactSecrets(t)
    }

    /// Einzeilig, geschwärzt, dann gekürzt (nie umgekehrt: ein abgeschnittenes Token würde durchrutschen).
    private static func line(_ any: Any?, max: Int) -> String? {
        guard let raw = any as? String else { return nil }
        let flat = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        let clean = scrub(flat)
        guard !clean.isEmpty else { return nil }
        return clean.count > max ? String(clean.prefix(max - 1)) + "…" : clean
    }

    /// „500 https://host/pfad?x“ -> Status + origin + pathname, alles danach fällt weg.
    private static func networkLine(_ any: Any?) -> String? {
        guard let raw = any as? String else { return nil }
        let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 2, parts[0] == "FAILED" || Int(parts[0]) != nil else { return nil }
        let url = sanitizeURL(parts[1])
        return url.isEmpty ? nil : line("\(parts[0]) \(url)", max: errorMaxChars)
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    // MARK: Antwort lesen

    /// `aside repl --json` liefert `{"run":{"content":[{"text":…}],"error":…}}`, die Nutzdaten als JSON-Zeile im Text.
    /// Auch `{"ok":true,"result":…}` und die nackten Nutzdaten werden gelesen. Alles wird hier erneut bereinigt.
    static func parseREPLJSON(_ data: Data) -> AsideDiagnostics? {
        guard let root = try? JSONSerialization.jsonObject(with: data), let p = payload(in: root) else { return nil }
        var d = AsideDiagnostics()
        if let raw = p["url"] as? String {
            let url = sanitizeURL(raw)
            if ["http://", "https://", "file://"].contains(where: { url.lowercased().hasPrefix($0) }) { d.pageURL = url }
        }
        d.pageTitle = line(p["title"], max: alertMaxChars)
        let strings = { (key: String) in p[key] as? [Any] ?? [] }
        // Fehler: die neuesten behalten (hinten), Alerts: die ersten auf der Seite
        d.consoleErrors = Array(unique(strings("consoleErrors").compactMap { line($0, max: errorMaxChars) }).suffix(maxErrors))
        d.networkErrors = Array(unique(strings("networkErrors").compactMap(networkLine)).suffix(maxErrors))
        d.alertBanners = Array(unique(strings("alertBanners").compactMap { line($0, max: alertMaxChars) }).prefix(maxAlerts))
        return d
    }

    private static func payload(in any: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 4 else { return nil }
        if let text = any as? String {
            // die REPL stellt eigene Meldezeilen voran: ganzer Text, sonst die letzte Zeile, die als Nutzdaten lesbar ist
            for l in [Substring(text)] + text.split(separator: "\n").reversed() where l.hasPrefix("{") {
                if let obj = try? JSONSerialization.jsonObject(with: Data(l.utf8)), let p = payload(in: obj, depth: depth + 1) { return p }
            }
            return nil
        }
        guard let dict = any as? [String: Any] else { return nil }
        if let run = dict["run"] as? [String: Any] {
            if let error = run["error"], !(error is NSNull) { return nil }
            let text = (run["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return payload(in: text, depth: depth + 1)
        }
        if let ok = dict["ok"] as? Bool {
            guard ok, let result = dict["result"] else { return nil }
            return payload(in: result, depth: depth + 1)
        }
        return ["url", "consoleErrors", "networkErrors", "alertBanners"].contains { dict[$0] != nil } ? dict : nil
    }

    // MARK: Aufnahme

    static func cliPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        [home.appendingPathComponent(".local/bin/aside").path, "/usr/local/bin/aside", "/opt/homebrew/bin/aside"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Blockiert höchstens `timeout` s (nur abseits des Main-Threads aufrufen). nil: keine CLI, kein Tab, Fehler, Frist.
    /// Die Ausgabe bleibt im Speicher und wird nie geloggt.
    static func captureActiveTab(timeout: TimeInterval = 1.5, cli: String? = cliPath()) -> AsideDiagnostics? {
        guard let cli else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["repl", "--json", script]
        let pipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0), read = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + timeout
        do { try p.run() } catch { return nil }
        nonisolated(unsafe) var output = Data()   // erst nach `read` gelesen
        DispatchQueue.global(qos: .userInitiated).async {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        guard read.wait(timeout: deadline) == .success, exited.wait(timeout: deadline) == .success else {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            return nil
        }
        guard p.terminationStatus == 0 else { return nil }
        return parseREPLJSON(output)
    }

    /// Läuft in der Aside-REPL. Die Sandbox gibt kein CDP frei: `console.logs()` sieht nur Meldungen seit dem Anhängen,
    /// deshalb installiert der erste App-Shot je Tab den kleinen Ringpuffer `window.__tellDiag` für alle weiteren.
    /// Verändert kein DOM, liest nie Eingabewerte; jede Adresse verlässt die Seite nur als origin + pathname.
    static let script = #"""
    await (async () => {
      let tab = null;
      try { tab = await attachActiveBrowserTab(); } catch {}
      if (!tab) return;
      let logged = [];
      try {
        logged = (await tab.console.logs()).filter((l) => l.level === 'error').slice(-10).map((l) => String(l.message).slice(0, 2000));
      } catch {}
      let found = null;
      try {
        found = await tab.evaluate(() => {
          const clean = (u) => {
            try { const x = new URL(u, location.href); return /^(https?|wss?):$/.test(x.protocol) ? x.origin + x.pathname : x.protocol; }
            catch { return ''; }
          };
          const network = [];
          try {
            for (const r of performance.getEntriesByType('resource')) {
              const target = clean(r.name);
              if (!target || target.endsWith('/favicon.ico')) continue;
              const api = r.initiatorType === 'fetch' || r.initiatorType === 'xmlhttprequest';
              if (r.responseStatus >= 400) network.push(r.responseStatus + ' ' + target);
              // Status 0 heißt nur beim eigenen Origin "gescheitert"; fremde (opake) Antworten sehen genauso aus
              else if (api && r.responseStatus === 0 && r.transferSize === 0 && target.startsWith(location.origin + '/')) network.push('FAILED ' + target);
            }
          } catch {}
          const alerts = [];
          try {
            const visible = (el) => el.getClientRects().length > 0 && (!el.checkVisibility || el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }));
            const typed = 'input, textarea, select, [contenteditable]:not([contenteditable="false"])';
            for (const el of document.querySelectorAll('[role="alert"], .error, [aria-invalid="true"]')) {
              if (alerts.length >= 5) break;
              if (!visible(el)) continue;
              let source = el;
              if (el.matches(typed)) {
                const id = (el.getAttribute('aria-errormessage') || el.getAttribute('aria-describedby') || '').split(' ')[0];
                source = id ? document.getElementById(id) : null;
              }
              if (!source || !visible(source) || source.matches(typed) || source.querySelector(typed)) continue;
              const text = (source.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 2000);
              if (text && !alerts.includes(text)) alerts.push(text);
            }
          } catch {}
          let ring = [];
          try {
            if (Array.isArray(window.__tellDiag)) {
              ring = window.__tellDiag.slice(-25);
            } else {
              const buffer = [];
              const add = (kind, text) => { try { buffer.push({ kind, text: String(text).slice(0, 2000) }); if (buffer.length > 25) buffer.shift(); } catch {} };
              const describe = (v) => { try { return v instanceof Error ? v.name + ': ' + v.message : v && typeof v === 'object' ? '[Objekt]' : String(v); } catch { return '?'; } };
              Object.defineProperty(window, '__tellDiag', { value: buffer, configurable: true });
              const consoleError = console.error;
              console.error = function (...args) { add('console', args.map(describe).join(' ')); return consoleError.apply(this, args); };
              window.addEventListener('error', (e) => { if (e.message) add('console', e.message); });
              window.addEventListener('unhandledrejection', (e) => add('console', 'Unhandled rejection: ' + describe(e.reason)));
              const pageFetch = window.fetch;
              if (typeof pageFetch === 'function') {
                window.fetch = function (...args) {
                  let target = '';
                  try { target = clean(args[0] && args[0].url !== undefined ? args[0].url : args[0]); } catch {}
                  // Ergebnis und Fehler unverändert weiterreichen: unbehandelte Ablehnungen bleiben für die Seite unbehandelt
                  return pageFetch.apply(this, args).then(
                    (res) => { if (res.status >= 400) add('network', res.status + ' ' + target); return res; },
                    (err) => { if (!err || err.name !== 'AbortError') add('network', 'FAILED ' + target); throw err; });
                };
              }
            }
          } catch {}
          const pick = (kind) => ring.filter((e) => e && e.kind === kind).map((e) => String(e.text));
          const web = /^https?:$/.test(location.protocol);
          return { url: web ? location.origin + location.pathname : location.protocol, title: document.title,
                   console: pick('console'), network: network.concat(pick('network')), alerts };
        });
      } catch {}
      if (!found) return;
      const last = (items) => [...new Set(items)].slice(-10);
      console.log(JSON.stringify({ url: found.url, title: found.title, consoleErrors: last(logged.concat(found.console)),
                                   networkErrors: last(found.network), alertBanners: found.alerts }));
    })();
    """#
}

extension DictationContext {
    /// Aside-Diagnose übernehmen und URL/Domain/Titel nachtragen, wo Accessibility nichts geliefert hat. Nie bei secure.
    mutating func adopt(aside diag: AsideDiagnostics?) {
        guard !secure, let diag, !diag.isEmpty else { return }
        asideDiag = diag
        if (fullURL ?? "").isEmpty { fullURL = diag.pageURL }
        if (domain ?? "").isEmpty, var host = diag.pageURL.flatMap({ URLComponents(string: $0)?.host })?.lowercased(), !host.isEmpty {
            if host.hasPrefix("www.") { host.removeFirst(4) }
            domain = host
        }
        if (windowTitle ?? "").isEmpty { windowTitle = diag.pageTitle }
    }
}
