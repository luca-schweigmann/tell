import AppKit
import ApplicationServices
import TellMeetings

/// Nur das fokussierte Fenster der aktiven App, nur bei offenem Mikrofon. Kein Dialog,
/// keine Tab-Liste, keine Seiteninhalte. Ohne AX-Zugriff gibt es keinen Browser-Vorschlag.
struct MeetingDetector: Sendable, Equatable {
    let pid: pid_t
    let bundleID: String

    @MainActor static func frontmost() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              CallDetectionPolicy.isCandidate(id) else { return nil }
        return Self(pid: app.processIdentifier, bundleID: id)
    }

    func window(using processes: [(bundleID: String, runningInput: Bool)]) -> CallDetectionPolicy.Window? {
        guard processes.contains(where: { $0.runningInput && CallDetectionPolicy.applicationID($0.bundleID) == bundleID }),
              AXIsProcessTrusted() else { return nil }
        func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
        }
        guard let app = ContextCapture.externalApplication(pid) else { return nil }
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let raw = read(app, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let window = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        let title = read(window, kAXTitleAttribute) as? String
        let doc = read(window, kAXDocumentAttribute) ?? read(window, kAXURLAttribute)
        let document = (doc as? URL)?.absoluteString ?? (doc as? String)
        return .init(bundleID: bundleID, document: document, title: title)
    }
}
