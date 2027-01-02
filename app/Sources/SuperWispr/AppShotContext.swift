import AppKit
import ApplicationServices
import Vision

/// Was ein Agent zu EINEM Bild wissen muss: App, Fenster, Adresse, Datei, sichtbarer Text, Fehler. Abseits des Main-Threads
/// gelesen, mit harter Frist. Quellen, die nicht antworten, stehen in `missing`, statt still zu fehlen.
struct AppShotFacts: Sendable {
    var ctx: DictationContext
    var appVersion: String?
    var windowSize: CGSize?
    var scale: CGFloat?
    var dark = false
    var scrollPercent: Int?
    /// Laufendes Video/Audio: Titel und Abspielzeit
    var media: [String] = []
    /// Sichtbarer Text in Lesereihenfolge (Bedienungshilfen)
    var text: [String] = []
    var textClipped = false
    /// Erkannter Text des fertig verpixelten Bildes
    var ocr: [AppShotOCR.Line] = []
    var missing: [String] = []

    var isT3: Bool { T3Bridge.isT3App(ctx.bundleID) }
    /// Aus den Bedienungshilfen kam kaum etwas (Video, Canvas, Bild): dann trägt die Texterkennung
    var textIsThin: Bool { text.reduce(0) { $0 + $1.count } < 200 && (ctx.deepContext?.terminalTail ?? "").isEmpty }

    mutating func redact(_ secrets: [String]) {
        guard !DeepAppContext.redactionNeedles(from: secrets).isEmpty else { return }
        ContextCapture.redactBlurred(&ctx, secrets: secrets)
        // Zeilenweise und im Ganzen: ein Name kann über zwei Textknoten laufen
        if !text.isEmpty {
            let whole = DeepAppContext.redact(strings: secrets, in: text.joined(separator: "\n")) ?? ""
            text = whole.components(separatedBy: "\n")
        }
        media = media.map { DeepAppContext.redact(strings: secrets, in: $0) ?? $0 }
        ocr = ocr.map { var l = $0; l.text = DeepAppContext.redact(strings: secrets, in: l.text) ?? l.text; return l }
    }

    private static let errorPattern = try? NSRegularExpression(
        pattern: #"\b(?:[A-Za-z]*(?:Error|Exception)|error|fehler|failed|failure|fehlgeschlagen|fatal|panic|traceback|undefined|not found|nicht gefunden|denied|verweigert|timed? ?out|(?:HTTP|Status|Code|Fehler)\s*[45]\d\d)\b"#,
        options: .caseInsensitive)

    /// Der eigentliche Fehler, nicht nur die Zusammenfassung („1 failed“)
    private static let causePattern = try? NSRegularExpression(pattern: #"\b[A-Za-z]*(?:Error|Exception)\b|\b(?:panic|fatal)\b"#)

    /// Eine Fehlerzeile und woher sie stammt. Konsole und Netzwerk sieht man auf dem Bild nicht.
    struct Issue: Sendable, Equatable {
        enum Place: String, Sendable { case screen = "Fehler sichtbar", console = "Fehler in der Konsole", network = "Fehler im Netzwerk" }
        var text: String
        var place: Place
    }

    /// Die eigentliche Ursache zuerst, dann das Übrige
    var issues: [Issue] {
        func hits(_ re: NSRegularExpression?, _ s: String) -> Bool { re?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        let terminal = (ctx.deepContext?.terminalTail ?? "").components(separatedBy: "\n")
        var pool: [Issue] = []
        if !isT3 {
            let seen = terminal.reversed() + text + (textIsThin ? ocr.map(\.text) : [])
            let found = ((ctx.asideDiag?.alertBanners ?? []) + seen.filter { $0.count >= 6 && hits(Self.errorPattern, $0) })
            pool = found.map { Issue(text: $0.trimmingCharacters(in: .whitespaces), place: .screen) }
        }
        pool += (ctx.asideDiag?.consoleErrors ?? []).map { Issue(text: $0.trimmingCharacters(in: .whitespaces), place: .console) }
        pool += (ctx.asideDiag?.networkErrors ?? []).map { Issue(text: $0.trimmingCharacters(in: .whitespaces), place: .network) }
        pool = pool.filter { hits(Self.causePattern, $0.text) } + pool.filter { !hits(Self.causePattern, $0.text) }
        var out: [Issue] = []
        for var i in pool where !i.text.isEmpty && !out.contains(where: { $0.text == i.text || $0.text.hasPrefix(i.text + " in ") }) {
            if let at = Self.codePlace(after: i.text, in: terminal) { i.text += " in \(at)" }
            out.append(i)
        }
        return Array(out.prefix(8))
    }

    private static let placePattern = try? NSRegularExpression(pattern: #"[\w@./~-]+\.[A-Za-z]{1,6}:\d+(?::\d+)?"#)

    /// Erste Stelle im eigenen Code unter einer Fehlerzeile des Terminals („src/kasse.ts:15:27“)
    static func codePlace(after line: String, in terminal: [String]) -> String? {
        guard causePattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil,
              let k = terminal.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == line }) else { return nil }
        for l in terminal.dropFirst(k + 1).prefix(8) where !l.contains("node_modules") && !l.contains("node:internal") {
            if let m = placePattern?.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)), let r = Range(m.range, in: l) { return String(l[r]) }
        }
        return nil
    }

    /// Abspielzeit aus dem Bild („0:31 / 1:20“), wo die App sie nicht meldet
    var playhead: String? {
        for l in ocr {
            if let r = l.text.range(of: #"\b\d{1,2}(?::\d{2}){1,2}\s*/\s*\d{1,2}(?::\d{2}){1,2}\b"#, options: .regularExpression) {
                let p = l.text[r].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                return "\(p[0]) von \(p[1])"
            }
        }
        return nil
    }
}

enum AppShotContext {
    static let budgetMs: Double = 1_900

    /// Bei Tell selbst darf ohne abgeschlossene Passwortprüfung auch das Bild nicht mit.
    static func read(app: FrontApp?, mouse: CGPoint?, bounds: CGRect?, isDark: Bool, windowID: CGWindowID? = nil) async -> AppShotFacts {
        var empty = AppShotFacts(ctx: DictationContext(bundleID: app?.bundleID, appName: app?.name), dark: isDark,
                                 missing: ["Bedienungshilfen antworten nicht"])
        empty.ctx.secure = app?.pid == getpid()
        guard case .done(let f) = await LocalSTT.withBudget(ms: budgetMs, { await collect(app: app, mouse: mouse, bounds: bounds, isDark: isDark, windowID: windowID) })
        else { return empty }
        return f
    }

    private static func collect(app: FrontApp?, mouse: CGPoint?, bounds: CGRect?, isDark: Bool, windowID: CGWindowID?) async -> AppShotFacts {
        let t3 = T3Bridge.isT3App(app?.bundleID)
        var (ctx, _) = await ContextCapture.captureWithElement(app: app, appShot: true, windowID: windowID)
        var f = AppShotFacts(ctx: ctx, windowSize: bounds?.size, dark: isDark)
        guard ctx.fieldSafety == .safe else { return f }
        if let url = app?.bundleURL, let b = Bundle(url: url) { f.appVersion = b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
        guard app?.pid == getpid() || AXIsProcessTrusted() else {
            f.missing.append("Fenstertext und Elemente (Bedienungshilfen nicht erlaubt)")
            return f
        }
        async let walked = AppShotAX.walk(pid: app?.pid, visible: bounds, wantsText: !t3, windowID: windowID)
        let seen = ctx
        async let deep = Task.detached(priority: .userInitiated) {
            DeepAppContext.capture(app: app, ctx: seen)
        }.value
        if AsideBridge.isAsideBundle(ctx.bundleID) {
            let d = AsideBridge.captureActiveTab(timeout: 1.5)
            if d == nil { f.missing.append("Browser-Konsole") }
            ctx.adopt(aside: d)
        }
        ctx.deepContext = await deep
        let w = await walked
        if let mouse, let pid = await ContextCapture.windowOwnerPID(at: mouse), pid == app?.pid {
            ctx.mouseTarget = await ContextCapture.captureMouseTarget(cgPoint: mouse, referenceBounds: bounds, pid: pid, windowID: windowID)
        }
        if ctx.fullURL == nil, !t3 { ctx.fullURL = w.url }
        if (ctx.windowTitle ?? "").isEmpty || t3 { ctx.windowTitle = w.pageTitle ?? ctx.windowTitle }
        f.scrollPercent = w.scroll; f.media = w.media; f.text = w.text; f.textClipped = w.clipped
        if w.secure { ctx = DictationContext(bundleID: ctx.bundleID, appName: ctx.appName); ctx.secure = true }
        // Der eigene Chat steht schon im Thread. Er ginge sonst mit jeder Nachricht noch einmal mit.
        if t3 { ctx.before = nil; ctx.after = nil; ctx.fullURL = nil; ctx.domain = nil }
        ctx.screenSnippet = nil   // ersetzt durch `text`
        if app?.pid == getpid() {
            ctx.windowTitle = ctx.windowTitle.map(DeepAppContext.scrubSecrets)
            ctx.before = ctx.before.map(DeepAppContext.scrubSecrets)
            ctx.after = ctx.after.map(DeepAppContext.scrubSecrets)
        }
        ctx.selectedText = ctx.selectedText.map(DeepAppContext.scrubSecrets)
        f.ctx = ctx
        return f
    }
}

/// Ein Gang durch das sichtbare Fenster: Text in Lesereihenfolge, Seitentitel, Adresse, Scrollposition, Video.
enum AppShotAX {
    struct Walk: Sendable {
        var text: [String] = []
        var clipped = false
        var pageTitle: String?
        var url: String?
        var scroll: Int?
        var media: [String] = []
        var secure = false
    }
    static let budget: TimeInterval = 0.45
    static let maxNodes = 2_500
    static let maxChars = 12_000

    private static let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                               kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXValueDescriptionAttribute]

    static func walk(pid: pid_t?, visible: CGRect?, wantsText: Bool, windowID: CGWindowID? = nil) async -> Walk {
        guard let pid else { return Walk() }
        var out: Walk
        if pid == getpid() {
            out = await ContextCapture.OwnWindows.walk(visible: visible, wantsText: wantsText, windowID: windowID)
            out.pageTitle = out.pageTitle.map(DeepAppContext.scrubSecrets)
        } else {
            out = walkExternal(pid: pid, visible: visible, wantsText: wantsText)
        }
        out.text = DeepAppContext.scrubSecrets(out.text.joined(separator: "\n")).components(separatedBy: "\n")
        if out.url != nil { out.text = AsideBridge.scrub(out.text.joined(separator: "\n")).components(separatedBy: "\n") }
        out.text.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        return out
    }

    private static func walkExternal(pid: pid_t, visible: CGRect?, wantsText: Bool) -> Walk {
        var out = Walk()
        guard let app = ContextCapture.externalApplication(pid) else { return out }
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) else { return out }
        let end = Date().addingTimeInterval(budget)
        var stack = [window], nodes = 0, chars = 0, seen = Set<String>()
        while let el = stack.popLast() {
            guard nodes < maxNodes, Date() < end, chars < maxChars else { out.clipped = true; break }
            nodes += 1
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, keys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                  let v = raw as? [AnyObject], v.count == 9, let role = v[0] as? String else { continue }
            if ContextCapture.isSecure(role: role, subrole: v[1] as? String) { continue }   // samt Unterbaum
            let frame = rect(v[5], v[6])
            if let frame, let visible, role != kAXWindowRole as String, frame.width > 1, frame.height > 1, !frame.intersects(visible) { continue }
            func str(_ i: Int) -> String { ((v[i] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            switch role {
            case "AXWebArea":
                if out.pageTitle == nil {
                    let t = str(3).isEmpty ? str(4) : str(3)
                    if !t.isEmpty { out.pageTitle = String(t.prefix(200)) }
                    if let u = copy(el, kAXURLAttribute) as? URL, ["http", "https"].contains(u.scheme ?? "") { out.url = u.absoluteString }
                }
            case kAXScrollAreaRole as String:
                // die größte Fläche gibt den Ton an: die erste mit Leiste genügt
                if out.scroll == nil, let bar = element(el, kAXVerticalScrollBarAttribute), let n = copy(bar, kAXValueAttribute) as? NSNumber {
                    out.scroll = Int((n.doubleValue * 100).rounded())
                }
            case "AXVideo", "AXAudio":
                let t = str(3).isEmpty ? str(4) : str(3)
                if !t.isEmpty, out.media.count < 4 { out.media.append(String(t.prefix(160))) }
            case kAXSliderRole as String, "AXTimeField", kAXProgressIndicatorRole as String:
                // Abspielleisten melden „0:34 von 2:10“ als Beschreibung ihres Werts
                let d = [str(8), str(4), str(3)].filter { !$0.isEmpty }
                if d.contains(where: { $0.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression) != nil }), out.media.count < 4 {
                    out.media.append(d.joined(separator: ", "))
                }
            default: break
            }
            if wantsText, ["AXStaticText", "AXHeading", "AXLink", "AXTextArea", "AXTextField", "AXCell"].contains(role) {
                var t = str(2)
                if t.isEmpty, role != "AXCell" { t = str(3) }
                if role == "AXTextArea", let part = visibleText(el) { t = part }
                if t.count >= 2, role != "AXLink" || (v[7] as? [AXUIElement])?.isEmpty != false {
                    if t.count > 6_000 { t = String(t.prefix(6_000)); out.clipped = true }
                    if seen.insert(t).inserted { out.text.append(t); chars += t.count }
                }
                if role == "AXStaticText" || role == "AXTextArea" || role == "AXTextField" { continue }
            }
            if let kids = v[7] as? [AXUIElement] { stack.append(contentsOf: kids.prefix(600).reversed()) }
        }
        return out
    }

    /// Nur der sichtbare Ausschnitt eines großen Textfelds (Editor, Terminal)
    private static func visibleText(_ el: AXUIElement) -> String? {
        guard let r = copy(el, kAXVisibleCharacterRangeAttribute) else { return nil }
        var s: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, r, &s) == .success else { return nil }
        let t = (s as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return t?.isEmpty == false ? t : nil
    }

    private static func rect(_ p: AnyObject, _ s: AnyObject) -> CGRect? {
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var o = CGPoint.zero, z = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &z) else { return nil }
        return CGRect(origin: o, size: z)
    }
    private static func copy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }
    private static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = copy(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
}

/// Texterkennung auf dem Gerät (Vision). Für die Ausgabe immer nur auf dem schon verpixelten Bild.
enum AppShotOCR {
    struct Line: Sendable, Equatable {
        var text: String
        /// im Bild, 0…1, Ursprung oben links
        var box: CGRect
        /// Zeile in der geöffneten Datei, wenn eindeutig
        var fileLine: Int?
    }

    static func lines(_ image: CGImage) -> [Line] {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = false   // Kennungen und Code nicht „verbessern“
        r.recognitionLanguages = ["de-DE", "en-US"]
        guard (try? VNImageRequestHandler(cgImage: image).perform([r])) != nil else { return [] }
        return (r.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first, t.confidence >= 0.3 else { return nil }
            let b = o.boundingBox
            return Line(text: t.string, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
        }
        .sorted { abs($0.box.midY - $1.box.midY) > 0.008 ? $0.box.midY < $1.box.midY : $0.box.minX < $1.box.minX }
    }

    /// Was unter einer Schwärzung stand. Bleibt im Speicher und dient nur dazu, denselben Text überall sonst zu entfernen.
    static func hidden(_ photo: AppShotPhoto, under rects: [CGRect]) -> [String] {
        let sx = CGFloat(photo.image.width) / max(1, photo.bounds.width), sy = CGFloat(photo.image.height) / max(1, photo.bounds.height)
        return rects.flatMap { r -> [String] in
            let px = CGRect(x: (r.minX - photo.bounds.minX) * sx, y: (r.minY - photo.bounds.minY) * sy, width: r.width * sx, height: r.height * sy)
                .insetBy(dx: -6 * sx, dy: -3 * sy).integral.intersection(CGRect(x: 0, y: 0, width: photo.image.width, height: photo.image.height))
            guard !px.isNull, px.width >= 8, px.height >= 8, let crop = photo.image.cropping(to: px) else { return [] }
            let found = lines(crop).map(\.text)
            return found.flatMap(ContextCapture.blurTextVariants)
        }
    }
}
