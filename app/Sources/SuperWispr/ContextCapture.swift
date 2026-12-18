import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import IOKit
import os

/// Mausposition + UI-Element direkt unter dem Mauszeiger zum Zeitpunkt des App-Shots („wo habe ich hingezeigt?“).
struct MouseTarget: Sendable, Equatable {
    var cgPoint: CGPoint
    /// Relative Position im Zielbereich (Fenster oder Bildschirm), 0...100 %
    var relX: Int?
    var relY: Int?
    var role: String?
    var label: String?
    var parentLabel: String?
    /// Inhalt eines Felds (nie Passwort), DOM-Kennung bzw. AX-Kennung und Linkziel ohne Query
    var value: String?
    var selector: String?
    var link: String?

    /// Kompakte einzeilige Beschreibung für den App-Shot-Kopf, z. B. `Button "Speichern" (64 %, 42 %)`.
    var summary: String? {
        var parts: [String] = []
        let r = Self.friendlyRole(role)
        if let label, !label.isEmpty {
            let short = label.count > 70 ? String(label.prefix(69)).trimmingCharacters(in: .whitespaces) + "…" : label
            parts.append(r.isEmpty ? "\"\(short)\"" : "\(r) \"\(short)\"")
        } else if !r.isEmpty {
            parts.append(r)
        }
        if let parent = parentLabel, !parent.isEmpty, parent != label {
            let shortP = parent.count > 50 ? String(parent.prefix(49)).trimmingCharacters(in: .whitespaces) + "…" : parent
            parts.append("in \"\(shortP)\"")
        }
        if let x = relX, let y = relY {
            parts.append("(\(x) %, \(y) %)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func friendlyRole(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        switch raw {
        case "AXButton": return "Button"
        case "AXLink": return "Link"
        case "AXStaticText": return "Text"
        case "AXHeading": return "Überschrift"
        case "AXTextField", "AXTextArea": return "Eingabefeld"
        case "AXImage": return "Bild"
        case "AXCheckBox": return "Checkbox"
        case "AXPopUpButton", "AXMenuButton": return "Menü"
        case "AXTab", "AXRadioButton": return "Tab"
        case "AXWebArea": return "Webseite"
        case "AXGroup": return "Bereich"
        default: return raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw
        }
    }
}

/// Ein vom Nutzer im App-Shot markiertes UI-Element (Pin ①②③ oder eingekreister Bereich).
struct MarkedElement: Sendable, Equatable {
    var tag: String
    var target: MouseTarget
}

/// Kontext zum Diktat-Start. Rein lokal, nur Accessibility-Attribute (kein Netz, keine Screenshots).
struct DictationContext: Sendable {
    var bundleID: String?
    var appName: String?
    var domain: String?          // nur Browser, z. B. "mail.google.com"
    var fullURL: String?         // volle Browser-URL inkl. Pfad (nie bei secure)
    var documentPath: String?    // geöffnete Datei via AXDocument (z. B. Editor, Vorschau, Finder; nie bei secure)
    var repoRoot: String?        // erkannter Git-Repo-Ordner zu documentPath
    var mouseTarget: MouseTarget? // Mausposition + UI-Element unter dem Zeiger (nur App-Shots; nie Passwortfeld)
    var markedTargets: [MarkedElement] = [] // Stroke-/Pin-aware UI-Elemente, die Luca während des App-Shots markiert hat
    var secure: Bool = false     // Passwortfeld oder Secure Input -> Text-Felder bleiben nil
    var selectedText: String?    // nicht leere Auswahl, max. 4000 Zeichen
    /// Auswahl liegt in einem editierbaren Textfeld (Textrolle und `AXSelectedText` setzbar). Nur dann gibt es
    /// Voice-Edit; eine Markierung in Lesetext (Chatverlauf, Webseite, Zitat) bleibt reiner Kontext.
    var selectionEditable = false
    var before: String?          // bis 300 Zeichen vor Cursor/Auswahl
    var after: String?           // bis 120 Zeichen nach Cursor/Auswahl
    var windowTitle: String?     // Titel des fokussierten Fensters (nie bei secure)
    var screenSnippet: String?   // sichtbare Texte nahe dem Fokus (normal bis 1500, App-Shot bis 6000 Zeichen; nie bei secure)
    /// Feldform laut AX-Rolle: true = einzeilig (Suche, URL-Leiste, Betreff), false = mehrzeilig, nil = unbekannt
    var singleLineField: Bool?
    var asideDiag: AsideDiagnostics? = nil // Console-/Netzwerk-Fehler aus Aside Browser (nur App-Shots; nie bei secure)
    var deepContext: DeepAppSnapshot? = nil // Terminal/Editor/Finder/Dev-Server/Git (nur App-Shots; nie bei secure)

    var hasContext: Bool { before != nil || after != nil || domain != nil }
    var hasSelection: Bool { !(selectedText ?? "").isEmpty }
    /// Voice-Edit nur auf eine Auswahl, die Tell danach auch ersetzen darf (Live-Bug 29.11.: markiertes Zitat in T3 Code
    /// wurde „umgeschrieben“ und statt des Diktats ins Eingabefeld eingefügt)
    var canVoiceEdit: Bool { hasSelection && selectionEditable }

    /// Text steht mitten im Satz -> einzufuegender Text beginnt klein.
    var midSentence: Bool {
        guard let before else { return false }
        let trimmed = before.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{00A0}"))
        guard let last = trimmed.last else { return false }
        return !(".!?:".contains(last) || last.isNewline)
    }

    /// Direkt vor dem Cursor steht ein Zeichen, das kein Leerraum/Klammer-auf/Anfuehrungszeichen ist.
    var needsLeadingSpace: Bool {
        guard let last = before?.last else { return false }
        if last.isWhitespace || last.isNewline { return false }
        return !"([{<\"'„“‚‘«‹".contains(last)
    }

    init(bundleID: String? = nil, appName: String? = nil) {
        self.bundleID = bundleID
        self.appName = appName
    }
}

/// Vordere App, auf dem Main-Actor gelesen und an die Kontext-Erfassung (beliebiger Thread) übergeben.
/// Thread-sicherer Speicher-Cache `Schlüssel → Bool` (Ergebnis einmal berechnen, danach nur nachschlagen)
final class BoolCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Bool] = [:]
    private var computed = 0
    /// wie oft wirklich berechnet wurde (Selftest)
    var misses: Int { lock.withLock { computed } }

    func value(_ key: String, compute: () -> Bool) -> Bool {
        if let v = lock.withLock({ values[key] }) { return v }
        let v = compute()
        lock.withLock { values[key] = v; computed += 1 }
        return v
    }

    func contains(_ key: String) -> Bool { lock.withLock { values[key] != nil } }
}

struct FrontApp: Sendable {
    var pid: pid_t
    var bundleID: String?
    var name: String?
    var bundleURL: URL?

    @MainActor static func current() -> FrontApp? {
        guard let a = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontApp(pid: a.processIdentifier, bundleID: a.bundleIdentifier, name: a.localizedName, bundleURL: a.bundleURL)
    }
}

/// AX-Element über Thread-Grenzen (AX-Aufrufe sind thread-sicher; das Element wird nur gelesen).
struct AXRef: @unchecked Sendable { let element: AXUIElement }

/// Nur Accessibility-Lesen, kein UI: läuft auch abseits des Main-Threads (Diktat-Start zeigt die Pille vorher).
enum ContextCapture {
    static let timeout: Float = 0.05
    private static let beforeMax = 300
    private static let afterMax = 120
    private static let selectionMax = 4000
    private static let hugeValue = 200_000
    private static let maxParents = 25
    private static let domainBudget: TimeInterval = 0.025
    /// Bildschirm-Ausschnitt: harte Grenzen für Zeit, Knoten und Text
    static let screenBudget: TimeInterval = 0.025
    static let screenMaxNodes = 120
    static let screenMaxChars = 1_500
    /// App-Shot (T3 Code): etwas tieferer AX-Read für sichtbaren Seiten-/Fenster-Kontext (immer noch < 80 ms, abseits Main-Thread)
    static let appShotBudget: TimeInterval = 0.085
    static let appShotMaxNodes = 360
    static let appShotMaxChars = 6_000
    private static let titleMax = 200

    private static let browsers: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview",
        "com.google.chrome", "com.google.chrome.canary", "com.google.chrome.beta",
        "company.thebrowser.browser", "company.thebrowser.dia",
        "com.brave.browser", "com.brave.browser.beta", "com.brave.browser.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.beta",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.operasoftware.opera", "com.vivaldi.vivaldi", "app.zen-browser.zen", AsideBridge.bundleID,
    ]
    private static let nonChromium: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "app.zen-browser.zen",
    ]
    private static let systemAuthBundles: Set<String> = [
        "com.apple.securityagent", "com.apple.loginwindow",
        "com.apple.localauthenticationuiagent", "com.apple.coreauthentication.daemon",
        "com.apple.usernotificationcenter",
    ]
    nonisolated(unsafe) private static var enabledPids: Set<pid_t> = []
    private static let pidLock = NSLock()

    // MARK: Oeffentliche API

    nonisolated static func isBrowser(_ bundleID: String?) -> Bool {
        bundleID.map { browsers.contains($0.lowercased()) } ?? false
    }

    /// PID des Prozesses, der macOS Secure Event Input hält (`IOConsoleUsers` → `kCGSSessionSecureInputPID`).
    static func secureInputOwnerPID() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [[String: Any]], !users.isEmpty else { return nil }
        let active = users.first { ($0["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue == true } ?? users.first
        guard let num = active?["kCGSSessionSecureInputPID"] as? NSNumber else { return nil }
        let pid = pid_t(num.int32Value)
        return pid > 0 ? pid : nil
    }

    /// Schnelle Prüfung ohne AX-Abfrage (~0,05 ms) ab dem ersten Frame: blockiert nur, wenn die vordere App selbst
    /// (oder ein unbekannter/System-Auth-Prozess) Secure Event Input hält – nicht bei einem fremden Fenster im Hintergrund.
    static func isSecureInputRelevantNow(pid: pid_t?, bundleID: String? = nil) -> Bool {
        guard IsSecureEventInputEnabled() else { return false }
        guard let ownerPID = secureInputOwnerPID() else { return true }
        let ownerBundle = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
        if let b = ownerBundle?.lowercased(), systemAuthBundles.contains(b) { return true }
        guard let pid else { return true }
        return ownerPID == pid
    }

    /// Rein & testbar: Blockiert nur, wenn der aktive Fokus wirklich in einem Passwortfeld liegt oder die vordere App
    /// (bzw. ein System-Auth-Dialog) selbst Secure Event Input ohne sicheres Nicht-Passwort-Textfeld hält.
    nonisolated static func evaluateSecure(
        focusedRole: String?,
        focusedSubrole: String?,
        secureInputEnabled: Bool,
        secureInputOwnerPID: pid_t?,
        secureInputOwnerBundleID: String? = nil,
        frontPID: pid_t?,
        frontBundleID: String?
    ) -> Bool {
        if isSecure(role: focusedRole, subrole: focusedSubrole) { return true }
        guard secureInputEnabled else { return false }
        if let ownerBundle = secureInputOwnerBundleID?.lowercased(), systemAuthBundles.contains(ownerBundle) {
            return true
        }
        if let ownerPID = secureInputOwnerPID, let frontPID, ownerPID != frontPID {
            return false
        }
        if let ownerPID = secureInputOwnerPID, let frontPID, ownerPID == frontPID,
           isBrowser(frontBundleID),
           let role = focusedRole, editableRoles.contains(role) {
            return false
        }
        return true
    }

    struct FieldAttributes {
        var role: String
        var subrole: String?
        var secure: Bool
    }

    /// AX meldet optionale Attribute als CFNull oder als AXValue mit Fehler.
    /// Nur „nicht unterstützt“/„kein Wert“ sind regulär, Zeitüberschreitungen sperren.
    private static func absent(_ value: AnyObject) -> Bool {
        if value is NSNull { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let v = value as! AXValue
        var error = AXError.success
        return AXValueGetValue(v, .axError, &error) && (error == .attributeUnsupported || error == .noValue)
    }

    static func decodeField(_ values: [AnyObject]) -> FieldAttributes? {
        guard values.count >= 3, let role = values[0] as? String, !role.isEmpty else { return nil }
        let subrole = values[1] as? String
        guard subrole != nil || absent(values[1]) else { return nil }
        let secure = values[2] as? Bool
        guard secure != nil || absent(values[2]) else { return nil }
        return FieldAttributes(role: role, subrole: subrole,
                               secure: secure == true || isSecure(role: role, subrole: subrole))
    }

    private static let fieldKeys = [kAXRoleAttribute, kAXSubroleAttribute, "AXSecure"]

    private static func field(_ element: AXUIElement) -> FieldAttributes? {
        // Träge Electron-/Chromium-Fenster antworten direkt nach AX-Aktivierung mitunter knapp über 50 ms:
        // einmal mit 150 ms nachfragen, bevor fail-closed gesperrt wird (0 ms Zusatzkosten im Normalfall).
        for wait in [timeout, Float(0.15)] {
            AXUIElementSetMessagingTimeout(element, wait)
            var raw: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(element, fieldKeys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            if err == .success, let values = raw as? [AnyObject], values.count == fieldKeys.count {
                return decodeField(values)
            }
            guard err == .cannotComplete else { return nil }
        }
        return nil
    }

    private static func isSecureNow(field: FieldAttributes?, frontPID: pid_t?, frontBundleID: String?) -> Bool {
        if field?.secure == true { return true }
        let enabled = IsSecureEventInputEnabled()
        let ownerPID = enabled ? secureInputOwnerPID() : nil
        let ownerBundle = ownerPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        return evaluateSecure(
            focusedRole: field?.role,
            focusedSubrole: field?.subrole,
            secureInputEnabled: enabled,
            secureInputOwnerPID: ownerPID,
            secureInputOwnerBundleID: ownerBundle,
            frontPID: frontPID,
            frontBundleID: frontBundleID
        )
    }

    /// Für AX-Element-Leser (Mausziel/Blur), die jedes gelesene Element ohnehin einzeln mit `isSecure(el)` prüfen.
    private static func isSecureInputBlockingTarget(pid: pid_t?) -> Bool {
        guard IsSecureEventInputEnabled() else { return false }
        guard let ownerPID = secureInputOwnerPID() else { return true }
        let ownerBundle = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
        if let b = ownerBundle?.lowercased(), systemAuthBundles.contains(b) { return true }
        guard let pid else { return true }
        if ownerPID != pid { return false }
        return !isBrowser(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    @MainActor static func capture() -> DictationContext { captureWithElement().0 }

    @MainActor static func captureWithElement() -> (DictationContext, AXUIElement?) {
        let (ctx, ref) = captureWithElement(app: FrontApp.current())
        return (ctx, ref?.element)
    }

    /// Kontext + fokussiertes Element (fuer den AutoLearnWatcher). Element ist nil bei secure/ohne Fokus.
    /// `deep`: zusätzlich Fenstertitel und sichtbare Texte, auch bei leerem Eingabefeld.
    /// `appShot`: größeres AX-Budget (bis 6000 Zeichen, volle URL, Dateipfad/Repo) für T3-App-Shots.
    static func captureWithElement(app: FrontApp?, deep: Bool = true, appShot: Bool = false) -> (DictationContext, AXRef?) {
        var ctx = DictationContext(bundleID: app?.bundleID, appName: app?.name)
        guard AXIsProcessTrusted() else { return (ctx, nil) }

        if let app { enableAccessibilityIfNeeded(app) }
        let element = focusedElement(pid: app?.pid)

        let attributes = element.flatMap(field)
        if (element != nil && attributes == nil) || isSecureNow(field: attributes, frontPID: app?.pid, frontBundleID: app?.bundleID) {
            ctx.secure = true
            return (ctx, nil)
        }
        guard let element, let attributes else {
            if appShot, let pid = app?.pid { readWindowFallback(pid: pid, into: &ctx) }
            return (ctx, nil)
        }

        if let id = ctx.bundleID?.lowercased(), browsers.contains(id) {
            let u = browserURL(from: element)
            ctx.fullURL = u?.absoluteString
            ctx.domain = host(from: u)
        }
        readText(of: element, field: attributes, into: &ctx)
        if deep { readScreen(around: element, pid: app?.pid, appShot: appShot, into: &ctx) }
        return (ctx, AXRef(element: element))
    }

    /// Frontmost normales Fenster (Layer 0) einer App für `screencapture -l <windowID>` samt globalen CG-Bounds.
    static func frontWindowInfo(pid: pid_t?) -> (id: CGWindowID, bounds: CGRect)? {
        guard let pid else { return nil }
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width >= 80, height >= 80,
                  let num = w[kCGWindowNumber as String] as? UInt32 else { continue }
            return (CGWindowID(num), CGRect(x: x, y: y, width: width, height: height))
        }
        return nil
    }

    static func frontWindowID(pid: pid_t?) -> CGWindowID? { frontWindowInfo(pid: pid)?.id }

    /// Konvertiert `NSEvent.mouseLocation` (unten links am Hauptbildschirm) in globale CoreGraphics-Koordinaten (oben links).
    @MainActor static func currentMouseCGPoint() -> CGPoint {
        let p = NSEvent.mouseLocation
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x, y: mainH - p.y)
    }

    /// Liest das UI-Element unter der Maus (`AXUIElementCopyElementAtPosition`) plus relative Position im Bezugsrahmen.
    /// Zielt direkt auf das echte Fenster unter `cgPoint` (ohne Tell-eigene Overlays/Pille) und nie auf Passwortfelder.
    static func captureMouseTarget(cgPoint: CGPoint, referenceBounds: CGRect?, pid: pid_t? = nil) -> MouseTarget? {
        guard AXIsProcessTrusted() else { return nil }
        var relX: Int?
        var relY: Int?
        if let r = referenceBounds, r.width > 0, r.height > 0, r.contains(cgPoint) {
            relX = max(0, min(100, Int(((cgPoint.x - r.minX) / r.width * 100).rounded())))
            relY = max(0, min(100, Int(((cgPoint.y - r.minY) / r.height * 100).rounded())))
        }
        let ownPID = getpid()
        let targetPID = (pid != nil && pid != ownPID) ? pid : windowOwnerPID(at: cgPoint)
        guard !isSecureInputBlockingTarget(pid: targetPID) else { return nil }
        var hit: AXUIElement?
        if let targetPID {
            let appEl = AXUIElementCreateApplication(targetPID)
            AXUIElementSetMessagingTimeout(appEl, timeout)
            _ = AXUIElementCopyElementAtPosition(appEl, Float(cgPoint.x), Float(cgPoint.y), &hit)
        }
        if hit == nil {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, timeout)
            _ = AXUIElementCopyElementAtPosition(system, Float(cgPoint.x), Float(cgPoint.y), &hit)
        }
        guard let el = hit else {
            return MouseTarget(cgPoint: cgPoint, relX: relX, relY: relY)
        }
        var hitPID: pid_t = 0
        if AXUIElementGetPid(el, &hitPID) == .success, hitPID == ownPID {
            return MouseTarget(cgPoint: cgPoint, relX: relX, relY: relY)
        }
        guard let attributes = field(el), !attributes.secure else { return nil }
        let role = attributes.role
        let label = readableLabel(of: el)
        var parentLabel: String?
        var cur: AXUIElement? = el
        for _ in 0..<3 {
            guard let p = cur.flatMap({ copyElement($0, kAXParentAttribute) }) else { break }
            if isSecure(p) { return nil }
            if let pl = readableLabel(of: p), !pl.isEmpty, pl != label {
                parentLabel = pl; break
            }
            cur = p
        }
        var out = MouseTarget(cgPoint: cgPoint, relX: relX, relY: relY, role: role, label: label, parentLabel: parentLabel)
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXPopUpButton", "AXSlider"].contains(role), let v = copy(el, kAXValueAttribute) {
            let s = ((v as? String) ?? (v as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty, s != label { out.value = DeepAppContext.scrubSecrets(String(s.prefix(300))) }
        }
        if let id = (copy(el, "AXDOMIdentifier") as? String), !id.isEmpty { out.selector = "#" + id }
        else if let cls = copy(el, "AXDOMClassList") as? [String], !cls.isEmpty { out.selector = "." + cls.prefix(3).joined(separator: ".") }
        else if let id = copy(el, kAXIdentifierAttribute) as? String, !id.isEmpty, !id.hasPrefix("_NS:") { out.selector = id }
        if let u = parseURL(copy(el, kAXURLAttribute)) { out.link = AsideBridge.sanitizeURL(u.absoluteString) }
        return out
    }

    // MARK: - Instant-Blur: Text unter den Schwärzungen

    /// Harte Grenzen für das Mitlesen unter allen Blur-Rechtecken
    private static let blurBudget: TimeInterval = 0.6
    private static let blurMaxNodes = 160
    private static let blurMaxValue = 20_000
    /// So lang kürzen die übrigen Leser (Mausziel 120, Fenstertext 200/300): gekürzte Fassungen mit schwärzen.
    private static let blurClipLengths = [120, 200, 300]
    private static let titleBarHeight: CGFloat = 40

    /// Raster (bis 3×3) innerhalb eines Rechtecks, Mitte zuerst.
    static func blurSamplePoints(_ rect: CGRect, maxCount: Int = 9) -> [CGPoint] {
        let r = rect.standardized
        let steps: [CGFloat] = [0.5, 1.0 / 6, 5.0 / 6]
        let points = steps.flatMap { fy in steps.map { fx in CGPoint(x: r.minX + r.width * fx, y: r.minY + r.height * fy) } }
        return Array(points.prefix(max(0, maxCount)))
    }

    /// Ein gefundener Text samt der Fassungen, in denen er anderswo gekürzt auftaucht.
    static func blurTextVariants(_ raw: String) -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        var out = [text]
        for length in blurClipLengths where text.count > length {
            out.append(String(text.prefix(length)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }

    /// Fenster, das an diesem Punkt vorne liegt (ohne eigene Fenster): so trifft der AX-Hit-Test auch dann die App
    /// darunter, wenn das Zeichen-Overlay noch offen ist.
    static func windowOwnerPID(at point: CGPoint) -> pid_t? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  CGRect(x: x, y: y, width: width, height: height).contains(point) else { continue }
            return pid
        }
        return nil
    }

    /// Alle sichtbaren Texte unter den Rechtecken (nur lesend, abseits des Main-Threads aufrufen): 3×3-Hit-Test je
    /// Rechteck, von dort begrenzt in die Kinder, die das Rechteck berühren. Passwortfelder werden nie gelesen.
    /// `pid`: nur in dieser App testen (nötig, solange ein eigenes Fenster darüber liegt).
    static func captureTextsInRects(_ rects: [CGRect], maxPerRect: Int = 9, pid: pid_t? = nil) -> [String] {
        guard AXIsProcessTrusted(), !rects.isEmpty else { return [] }
        let targetPID = pid ?? rects.first.flatMap { windowOwnerPID(at: CGPoint(x: $0.midX, y: $0.midY)) }
        guard !isSecureInputBlockingTarget(pid: targetPID) else { return [] }
        let root = pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, timeout)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(blurBudget * 1_000_000_000)
        func expired() -> Bool { DispatchTime.now().uptimeNanoseconds >= deadline }
        var out: [String] = [], seen = Set<String>()
        func add(_ s: String) {
            for v in blurTextVariants(s) where seen.insert(v).inserted { out.append(v) }
        }
        for rect in rects {
            // erst alle Treffer lesen, dann in die Kinder: bei knapper Zeit ist das Wichtigste schon da
            var queue: [AXUIElement] = [], head = 0
            for point in blurSamplePoints(rect, maxCount: maxPerRect) where !expired() {
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success, let el = hit,
                      !queue.contains(where: { CFEqual($0, el) }) else { continue }
                queue.append(el)
            }
            while head < queue.count, head < blurMaxNodes, !expired() {
                let el = queue[head]; head += 1
                guard let attributes = field(el), !attributes.secure else { continue }
                let frame = axFrame(el)
                if let frame, !touches(rect, frame) { continue }
                let role = attributes.role
                if role == kAXApplicationRole as String { continue }
                // Titel von Fenster und Webseite stehen nicht im Inhalt: nur eine Schwärzung der Titelleiste meint sie
                let isWindow = role == kAXWindowRole as String
                let titleBarHit = isWindow && frame.map { rect.minY < $0.minY + titleBarHeight } == true
                if isWindow {
                    if titleBarHit, let t = copy(el, kAXTitleAttribute) as? String { add(t) }
                } else if role != "AXWebArea" {
                    for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXSelectedTextAttribute] {
                        guard let s = copy(el, attr) as? String, !s.isEmpty else { continue }
                        // Großes Textfeld (Editor, Terminal): möglichst nur die Zeilen unter dem Rechteck. Geht das
                        // nicht, lieber alles schwärzen als etwas durchlassen.
                        if attr == kAXValueAttribute, s.contains("\n"), let frame,
                           frame.width * frame.height > 3 * rect.width * rect.height,
                           let lines = textLines(of: el, under: rect.intersection(frame)) {
                            add(lines)
                        } else {
                            add(String(s.suffix(blurMaxValue)))
                        }
                    }
                }
                if queue.count < blurMaxNodes * 2, let kids = copy(el, kAXChildrenAttribute) as? [AXUIElement] {
                    queue.append(contentsOf: kids.prefix(blurMaxNodes * 2 - queue.count))
                }
            }
        }
        return out
    }

    /// Berührt das Element die Schwärzung spürbar (nicht nur eine angeschnittene Nachbarzeile)?
    private static func touches(_ rect: CGRect, _ frame: CGRect) -> Bool {
        let i = rect.intersection(frame)
        return !i.isNull && i.width >= min(4, frame.width) && i.height >= min(6, frame.height * 0.35)
    }

    private static func axFrame(_ el: AXUIElement) -> CGRect? {
        guard let p = copy(el, kAXPositionAttribute), let s = copy(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Textzeilen eines Textfelds unter `rect` (alle 8 pt eine Probe); nil, wenn die App das nicht beantwortet.
    private static func textLines(of el: AXUIElement, under rect: CGRect) -> String? {
        var from: Int?, to: Int?
        let rows = min(60, max(2, Int(rect.height / 8) + 1))
        for row in 0..<rows {
            let y = rect.minY + 1 + (rect.height - 2) * CGFloat(row) / CGFloat(rows - 1)
            for x in [rect.minX + 1, rect.maxX - 1] {
                var point = CGPoint(x: x, y: y)
                guard let param = AXValueCreate(.cgPoint, &point) else { return nil }
                var raw: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForPositionParameterizedAttribute as CFString, param, &raw) == .success,
                      let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                var range = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
                var lineRaw: CFTypeRef?, lineRangeRaw: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(el, kAXLineForIndexParameterizedAttribute as CFString,
                                                                 range.location as CFNumber, &lineRaw) == .success,
                      let lineRaw,
                      AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForLineParameterizedAttribute as CFString,
                                                                 lineRaw, &lineRangeRaw) == .success,
                      let lineRangeRaw, CFGetTypeID(lineRangeRaw) == AXValueGetTypeID() else { return nil }
                var line = CFRange()
                guard AXValueGetValue(lineRangeRaw as! AXValue, .cfRange, &line), line.location >= 0, line.length >= 0 else { return nil }
                from = min(from ?? line.location, line.location)
                to = max(to ?? 0, line.location + line.length)
            }
        }
        guard let from, let to, to > from, to - from <= blurMaxValue else { return nil }
        return string(for: el, CFRange(location: from, length: to - from))
    }

    /// Schwärzt die unter den Blur-Rechtecken gelesenen Texte in allem, was als Text mitgeschickt wird.
    static func redactBlurred(_ ctx: inout DictationContext, secrets: [String]) {
        guard !DeepAppContext.redactionNeedles(from: secrets).isEmpty else { return }
        func r(_ s: String?) -> String? { DeepAppContext.redact(strings: secrets, in: s) }
        func rr(_ list: [String]) -> [String] { list.map { r($0) ?? $0 } }
        func target(_ t: MouseTarget) -> MouseTarget {
            var out = t
            out.label = r(t.label)
            out.parentLabel = r(t.parentLabel)
            out.value = r(t.value)
            out.selector = r(t.selector)
            out.link = r(t.link)
            return out
        }
        ctx.screenSnippet = r(ctx.screenSnippet)
        ctx.selectedText = r(ctx.selectedText)
        ctx.before = r(ctx.before)
        ctx.after = r(ctx.after)
        ctx.windowTitle = r(ctx.windowTitle)
        ctx.fullURL = r(ctx.fullURL)
        ctx.domain = r(ctx.domain)
        ctx.documentPath = r(ctx.documentPath)
        ctx.repoRoot = r(ctx.repoRoot)
        ctx.mouseTarget = ctx.mouseTarget.map(target)
        ctx.markedTargets = ctx.markedTargets.map { MarkedElement(tag: $0.tag, target: target($0.target)) }
        if var aside = ctx.asideDiag {
            aside.pageURL = r(aside.pageURL)
            aside.pageTitle = r(aside.pageTitle)
            aside.consoleErrors = rr(aside.consoleErrors)
            aside.networkErrors = rr(aside.networkErrors)
            aside.alertBanners = rr(aside.alertBanners)
            ctx.asideDiag = aside
        }
        ctx.deepContext = ctx.deepContext.map { DeepAppContext.redactSnapshot($0, secrets: secrets) }
    }

    private static func readableLabel(of el: AXUIElement) -> String? {
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s = copy(el, attr) as? String {
                let clean = normalizeWhitespace(s)
                if clean.count >= 2 { return String(clean.prefix(120)) }
            }
        }
        return nil
    }

    /// Jetzt gerade Passwortfeld oder aktives Secure Input in der vorderen App?
    @MainActor static func secureNow() -> Bool {
        let app = NSWorkspace.shared.frontmostApplication
        return secureNow(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier)
    }

    static func secureNow(pid: pid_t?, bundleID: String? = nil) -> Bool {
        let resolvedBundle = bundleID ?? pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        if let pid, let resolvedBundle, AXIsProcessTrusted() {
            enableAccessibilityIfNeeded(FrontApp(pid: pid, bundleID: resolvedBundle, name: nil, bundleURL: nil))
        }
        let element = AXIsProcessTrusted() ? focusedElement(pid: pid) : nil
        let attributes = element.flatMap(field)
        return (element != nil && attributes == nil) || isSecureNow(field: attributes, frontPID: pid, frontBundleID: resolvedBundle)
    }

    @MainActor static func focusedElement() -> AXUIElement? {
        focusedElement(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    /// Voller Wert (nur String-Werte). Eigenes Timeout, weil der Watcher auch groessere Felder liest.
    static func value(of element: AXUIElement, timeout: Float = ContextCapture.timeout) -> String? {
        AXUIElementSetMessagingTimeout(element, timeout)
        return copy(element, kAXValueAttribute) as? String
    }

    /// Feldform aus der AX-Rolle (rein, testbar): Textfeld/Suche/Combo = einzeilig, Textbereich = mehrzeilig.
    /// Textrollen, in denen eine Auswahl ersetzt werden kann
    nonisolated static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Rein, testbar: Auswahl ist editierbar, wenn das Element eine Textrolle hat **und** `AXSelectedText` setzbar ist.
    /// Chromium/Electron melden Markierungen in Lesetext über `AXWebArea`/`AXStaticText`/`AXGroup` (nicht setzbar).
    nonisolated static func selectionEditable(role: String?, selectedTextSettable: Bool) -> Bool {
        guard let role, editableRoles.contains(role) else { return false }
        return selectedTextSettable
    }

    nonisolated static func singleLine(role: String?, subrole: String?) -> Bool? {
        if subrole == "AXSearchField" { return true }
        switch role {
        case "AXTextField", "AXSearchField", "AXComboBox": return true
        case "AXTextArea": return false
        default: return nil
        }
    }

    /// Cursor/Auswahl (UTF-16) und Wert eines Felds – für Rücknahme und Markieren nach dem Einfügen.
    static func cursorState(of element: AXUIElement) -> (value: String?, range: CFRange?) {
        AXUIElementSetMessagingTimeout(element, timeout)
        let v = copy(element, kAXValueAttribute) as? String
        return (v.flatMap { $0.utf16.count <= hugeValue ? $0 : nil }, selectedRange(of: element))
    }

    /// Auswahl setzen (UTF-16-Bereich). true = das Feld hat sie angenommen.
    static func setSelectedRange(_ element: AXUIElement, _ range: CFRange) -> Bool {
        var r = range
        guard let v = AXValueCreate(.cfRange, &r) else { return false }
        AXUIElementSetMessagingTimeout(element, timeout)
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, v) == .success
    }

    static func isSecure(_ element: AXUIElement) -> Bool {
        field(element)?.secure ?? true
    }

    static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    // MARK: Fokus

    private static func focusedElement(pid: pid_t?) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        if let el = copyElement(system, kAXFocusedUIElementAttribute) {
            if let pid {
                var elPID: pid_t = 0
                if AXUIElementGetPid(el, &elPID) == .success, elPID != pid, !isSecure(el) {
                    let appEl = AXUIElementCreateApplication(pid)
                    AXUIElementSetMessagingTimeout(appEl, timeout)
                    if let appFocused = copyElement(appEl, kAXFocusedUIElementAttribute) { return appFocused }
                }
            }
            return el
        }
        guard let pid else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, timeout)
        return copyElement(appEl, kAXFocusedUIElementAttribute)
    }

    /// Chromium/Electron bauen den AX-Baum erst nach diesem Flag auf. Einmal pro pid.
    private static func enableAccessibilityIfNeeded(_ app: FrontApp) {
        let pid = app.pid
        let fresh = pidLock.withLock { enabledPids.insert(pid).inserted }
        guard fresh, isChromiumBased(app) else { return }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, timeout)
        let set = AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if set != .success {
            _ = AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    static func isChromiumBased(_ app: FrontApp) -> Bool {
        if let id = app.bundleID?.lowercased() {
            if browsers.contains(id) { return !nonChromium.contains(id) }
        }
        guard let bundle = app.bundleURL else { return false }
        return frameworkCache.value(bundle.path) { bundleHasChromiumFramework(bundle) }
    }

    /// Blick in `Contents/Frameworks` je App-Bundle einmal (Einfügen läuft auf dem Main-Thread, nie jedes Mal Disk-I/O)
    static let frameworkCache = BoolCache()

    static func bundleHasChromiumFramework(_ bundle: URL) -> Bool {
        let url = bundle.appendingPathComponent("Contents/Frameworks")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
        return names.contains { $0.hasPrefix("Electron Framework") || $0.contains("Chromium Embedded") || $0.hasSuffix("Browser Framework.framework") }
    }

    // MARK: Text

    private static func readText(of element: AXUIElement, field: FieldAttributes, into ctx: inout DictationContext) {
        AXUIElementSetMessagingTimeout(element, timeout)
        ctx.singleLineField = singleLine(role: field.role, subrole: field.subrole)

        if let sel = copy(element, kAXSelectedTextAttribute) as? String, !sel.isEmpty, sel.utf16.count <= selectionMax {
            ctx.selectedText = sel
            var settable: DarwinBoolean = false
            let canSet = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success && settable.boolValue
            ctx.selectionEditable = Self.selectionEditable(role: field.role, selectedTextSettable: canSet)
        }
        guard let range = selectedRange(of: element) else { return }

        let count = (copy(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
        var ns: NSString?
        if count == nil || count! <= hugeValue {
            if let v = copy(element, kAXValueAttribute) as? String, v.utf16.count <= hugeValue { ns = v as NSString }
        }

        let beforeStart = max(0, range.location - beforeMax)
        let afterStart = range.location + range.length
        if let ns {
            guard range.location <= ns.length else { return }
            let afterEnd = min(ns.length, afterStart + afterMax)
            ctx.before = slice(ns, beforeStart, range.location)
            ctx.after = afterStart <= ns.length ? slice(ns, afterStart, afterEnd) : nil
        } else {
            // Riesiger/fehlender Wert: nur Fenster um den Cursor per Parameter-Attribut holen.
            ctx.before = string(for: element, CFRange(location: beforeStart, length: range.location - beforeStart))
            var afterLen = afterMax
            if let count { afterLen = max(0, min(afterMax, count - afterStart)) }
            if afterLen > 0 { ctx.after = string(for: element, CFRange(location: afterStart, length: afterLen)) }
        }
        if ctx.before?.isEmpty == true { ctx.before = nil }
        if ctx.after?.isEmpty == true { ctx.after = nil }
    }

    /// UTF-16-Ausschnitt ohne zerrissene Zeichen (Surrogate/Grapheme-Raender).
    private static func slice(_ ns: NSString, _ from: Int, _ to: Int) -> String? {
        guard from >= 0, to <= ns.length, from < to else { return nil }
        var start = from, end = to
        if start > 0, start < ns.length { start = ns.rangeOfComposedCharacterSequence(at: start).location }
        if end < ns.length, end > 0 {
            let r = ns.rangeOfComposedCharacterSequence(at: end - 1)
            end = r.location + r.length
        }
        guard start < end else { return nil }
        return ns.substring(with: NSRange(location: start, length: end - start))
    }

    static func selectedRange(of element: AXUIElement) -> CFRange? {
        guard let raw = copy(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let v = raw as! AXValue
        var r = CFRange()
        guard AXValueGetType(v) == .cfRange, AXValueGetValue(v, .cfRange, &r), r.location >= 0, r.length >= 0 else { return nil }
        return r
    }

    private static func string(for element: AXUIElement, _ range: CFRange) -> String? {
        guard range.length > 0 else { return nil }
        var r = range
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, param, &out)
        guard err == .success else { return nil }
        return out as? String
    }

    // MARK: Bildschirm (Fenstertitel + sichtbare Texte)

    /// Titel des Fensters + bis 1500 Zeichen sichtbarer Text: erst rund um den Fokus (5 Ebenen hoch), dann ab dem
    /// Fenster. Harte Frist 25 ms (jede AX-Nachricht bekommt nur die Restzeit), höchstens 120 Knoten,
    /// ein IPC-Aufruf je Knoten. Passwortfelder werden nie gelesen, ihre Unterbäume nie betreten.
    private static func readScreen(around element: AXUIElement, pid: pid_t?, appShot: Bool = false, into ctx: inout DictationContext) {
        guard !ctx.secure else { return }
        let budget = appShot ? appShotBudget : screenBudget
        let maxNodes = appShot ? appShotMaxNodes : screenMaxNodes
        let maxChars = appShot ? appShotMaxChars : screenMaxChars
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(budget * 1_000_000_000)
        func remaining() -> Float {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= deadline ? 0 : Float(deadline - now) / 1_000_000_000
        }
        var window = copyElement(element, kAXWindowAttribute)
        if window == nil, let pid {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, min(timeout, max(0.002, remaining())))
            window = copyElement(appEl, kAXFocusedWindowAttribute)
        }
        if let window {
            readWindowMetadata(window, remaining: remaining, into: &ctx)
        }
        // Nachbarschaft des Fokus zuerst: Chat-Verlauf, Betreff/An-Felder, Überschriften derselben Ansicht
        var anchor = element
        for _ in 0..<5 {
            guard remaining() > 0 else { break }
            AXUIElementSetMessagingTimeout(anchor, min(timeout, max(0.002, remaining())))
            guard let p = copyElement(anchor, kAXParentAttribute) else { break }
            if let role = copy(p, kAXRoleAttribute) as? String, role == kAXWindowRole as String || role == kAXApplicationRole as String { break }
            anchor = p
        }
        var roots = [anchor]
        if let window { roots.append(window) }
        let snippet = collectTexts(roots: roots, skip: element, maxNodes: maxNodes, maxChars: maxChars, remaining: remaining)
        if !snippet.isEmpty { ctx.screenSnippet = snippet }
    }

    /// Fallback wenn kein Eingabefeld fokussiert ist (z. B. Safari-Seite lesen, Finder, Vorschau): Fenster + AX-Text lesen.
    private static func readWindowFallback(pid: pid_t, into ctx: inout DictationContext) {
        guard !ctx.secure else { return }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(appShotBudget * 1_000_000_000)
        func remaining() -> Float {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= deadline ? 0 : Float(deadline - now) / 1_000_000_000
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, min(timeout, max(0.005, remaining())))
        guard let window = copyElement(appEl, kAXFocusedWindowAttribute) else { return }
        readWindowMetadata(window, remaining: remaining, into: &ctx)
        let snippet = collectTexts(roots: [window], skip: nil, maxNodes: appShotMaxNodes, maxChars: appShotMaxChars, remaining: remaining)
        if !snippet.isEmpty { ctx.screenSnippet = snippet }
    }

    private static func readWindowMetadata(_ window: AXUIElement, remaining: () -> Float, into ctx: inout DictationContext) {
        AXUIElementSetMessagingTimeout(window, min(timeout, max(0.002, remaining())))
        if let t = copy(window, kAXTitleAttribute) as? String {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { ctx.windowTitle = String(clean.prefix(titleMax)) }
        }
        if let doc = parseURL(copy(window, kAXDocumentAttribute)) {
            if doc.isFileURL {
                let path = doc.path
                if !path.isEmpty {
                    ctx.documentPath = path
                    ctx.repoRoot = gitRepoRoot(for: path)
                }
            } else if ctx.fullURL == nil, let scheme = doc.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                ctx.fullURL = doc.absoluteString
                ctx.domain = host(from: doc)
            }
        }
    }

    /// Begrenzter, kurzlebiger Cache für `gitRepoRoot` (vermeidet bis zu 9 `fileExists`-Aufrufe je Diktat).
    final class GitRepoRootCache: Sendable {
        private struct Entry: Sendable {
            let root: String?
            let expiresAt: TimeInterval
        }

        private let state = OSAllocatedUnfairLock(initialState: [String: Entry]())
        let ttl: TimeInterval
        let maxEntries: Int

        init(ttl: TimeInterval = 60, maxEntries: Int = 64) {
            self.ttl = ttl
            self.maxEntries = max(1, maxEntries)
        }

        private enum Lookup: Sendable {
            case miss
            case hit(String?)
        }

        func lookup(_ key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                    resolve: () -> String?) -> String? {
            let cached: Lookup = state.withLock { entries in
                guard let entry = entries[key] else { return .miss }
                if now >= entry.expiresAt {
                    entries.removeValue(forKey: key)
                    return .miss
                }
                return .hit(entry.root)
            }
            if case .hit(let value) = cached {
                return value
            }
            let resolved = resolve()
            state.withLock { entries in
                if entries.count >= maxEntries, entries[key] == nil {
                    entries = entries.filter { now < $0.value.expiresAt }
                    if entries.count >= maxEntries,
                       let oldest = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                        entries.removeValue(forKey: oldest)
                    }
                }
                entries[key] = Entry(root: resolved, expiresAt: now + ttl)
            }
            return resolved
        }

        func clear() {
            state.withLock { $0.removeAll() }
        }

        var count: Int {
            state.withLock { $0.count }
        }
    }

    static let gitRepoRootCache = GitRepoRootCache()

    /// Sucht ausgehend von einem Dateipfad den nächsten übergeordneten Ordner mit `.git` (max. 8 Ebenen, rein lokal).
    static func gitRepoRoot(for filePath: String) -> String? {
        let key = URL(fileURLWithPath: filePath).path
        return gitRepoRootCache.lookup(key) {
            resolveGitRepoRoot(for: key)
        }
    }

    private static func resolveGitRepoRoot(for normalizedPath: String) -> String? {
        var dir = URL(fileURLWithPath: normalizedPath)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), !isDir.boolValue {
            dir.deleteLastPathComponent()
        }
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) { return dir.path }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    /// Normalisiert Whitespace (Trim + Mehrfach-Whitespace/Zeilenumbrüche → einzelnes Leerzeichen) ohne Regex-Kompilierung.
    static func normalizeWhitespace(_ text: some StringProtocol) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let collectRoles: Set<String> = ["AXStaticText", "AXHeading", "AXLink", "AXTextArea"]

    private static func collectTexts(roots: [AXUIElement], skip: AXUIElement?, maxNodes: Int, maxChars: Int, remaining: () -> Float) -> String {
        let attrs = (fieldKeys + [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute]) as CFArray
        var out: [String] = [], seen = Set<String>(), chars = 0, nodes = 0
        for root in roots {
            var queue: [AXUIElement] = [root], head = 0
            while head < queue.count, nodes < maxNodes, chars < maxChars {
                let left = remaining()
                guard left > 0 else { return out.joined(separator: " · ") }
                let el = queue[head]; head += 1
                if let skip, CFEqual(el, skip) { continue }   // eigenes Eingabefeld steckt schon in before/after
                nodes += 1
                AXUIElementSetMessagingTimeout(el, min(timeout, max(0.001, left)))
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(el, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                      let vals = raw as? [AnyObject], vals.count == 7,
                      let attributes = decodeField(vals), !attributes.secure else { continue }
                let role = attributes.role
                if collectRoles.contains(role) {
                    var text = (vals[3] as? String) ?? ""
                    if text.isEmpty { text = (vals[4] as? String) ?? "" }
                    if text.isEmpty, role != "AXStaticText" { text = (vals[5] as? String) ?? "" }
                    text = normalizeWhitespace(text.prefix(role == "AXTextArea" ? 300 : 200))
                    if text.count >= 2, seen.insert(text).inserted {
                        let room = maxChars - chars
                        let piece = String(text.prefix(room))
                        out.append(piece); chars += piece.count + 3
                    }
                    if role == "AXStaticText" || role == "AXTextArea" { continue }   // Blätter: Kinder bringen nichts Neues
                }
                if let kids = vals[6] as? [AXUIElement], queue.count < maxNodes * 4 {
                    queue.append(contentsOf: kids.prefix(maxNodes * 4 - queue.count))
                }
            }
        }
        return out.joined(separator: " · ")
    }

    // MARK: URL & Domain

    private static func browserURL(from element: AXUIElement) -> URL? {
        let deadline = Date().addingTimeInterval(domainBudget)
        var current: AXUIElement? = element
        var window: AXUIElement?
        for _ in 0..<maxParents {
            guard let el = current, Date() < deadline else { break }
            AXUIElementSetMessagingTimeout(el, timeout)
            if let role = copy(el, kAXRoleAttribute) as? String {
                if role == "AXWebArea" {
                    if let u = httpURL(copy(el, kAXURLAttribute)) { return u }
                    break
                }
                if role == kAXWindowRole as String { window = el }
            }
            current = copyElement(el, kAXParentAttribute)
        }
        // Fallback: AXDocument des Fensters (Safari u. a.)
        if window == nil { window = copyElement(element, kAXWindowAttribute) }
        guard let window else { return nil }
        AXUIElementSetMessagingTimeout(window, timeout)
        return httpURL(copy(window, kAXDocumentAttribute))
    }

    private static func parseURL(_ any: CFTypeRef?) -> URL? {
        guard let any else { return nil }
        if CFGetTypeID(any) == CFURLGetTypeID() { return (any as! CFURL) as URL }
        if let s = any as? String { return URL(string: s) }
        return nil
    }

    private static func httpURL(_ any: CFTypeRef?) -> URL? {
        guard let url = parseURL(any), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func host(from url: URL?) -> String? {
        guard let url, var h = url.host?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    // MARK: AX-Helfer

    private static func copy(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &out) == .success else { return nil }
        return out
    }

    private static func copyElement(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let raw = copy(element, attr), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
}
