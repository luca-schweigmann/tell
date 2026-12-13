import Foundation

/// Ein Poll ist eine Momentaufnahme. Weder Titel noch URL werden im Ergebnis aufbewahrt.
/// Ein Termin kann den Vorschlag beschriften, aber nie den Mikrofon- oder Fensterbeleg ersetzen.
public enum CallDetectionPolicy {
    private static let browsers = [
        "com.google.Chrome": "Chrome", "com.apple.Safari": "Safari", "company.thebrowser.Browser": "Arc",
        "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Edge", "com.brave.Browser": "Brave",
    ]
    private static let slack = "com.tinyspeck.slackmacgap"
    private static let candidates = browsers.merging([
        "us.zoom.xos": "Zoom", "com.microsoft.teams2": "Teams", "com.microsoft.teams": "Teams",
        "com.cisco.webexmeetingsapp": "Webex", "Cisco-Systems.Spark": "Webex",
        "com.apple.FaceTime": "FaceTime", "net.whatsapp.WhatsApp": "WhatsApp", "desktop.WhatsApp": "WhatsApp",
        "com.hnc.Discord": "Discord", slack: "Slack",
    ]) { existing, _ in existing }

    /// Die zusätzlichen Detektoren erweitern nicht die automatische Wahl eines Videofensters.
    public static let callApps = candidates.filter {
        !["com.microsoft.edgemac", "com.brave.Browser", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark"].contains($0.key)
    }

    public static func isCandidate(_ bundleID: String) -> Bool { candidates[bundleID] != nil }

    /// Chromium kann das Mikrofon einem Hilfsprozess der App zuordnen.
    public static func applicationID(_ bundleID: String) -> String {
        if let parent = browsers.keys.first(where: { bundleID == $0 + ".helper" || bundleID.hasPrefix($0 + ".helper.") }) {
            return parent
        }
        return bundleID
    }

    public struct Window: Sendable {
        let bundleID: String
        let service: String?

        public init(bundleID: String, document: String? = nil, title: String? = nil) {
            self.bundleID = bundleID
            let title = (title ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            // Auch auf echten Call-Hosts können Vorschau und Geräteeinstellungen Audio anfordern.
            if ["microphone test", "mikrofontest", "mic test", "test call", "testanruf", "settings", "einstellungen",
                "pre-join", "ready to join", "bereit zur teilnahme", "waiting room", "warteraum",
                "meeting ended", "meeting beendet", "youtube", "loom recording"].contains(where: title.contains) {
                service = nil
            } else if browsers[bundleID] != nil {
                // Eine vorhandene fremde URL hat Vorrang vor einem alten oder irreführenden Titel.
                if let document, !document.isEmpty { service = serviceForURL(document) }
                else { service = serviceForTitle(title) }
            } else if bundleID == slack {
                service = isHuddle(title) ? "Slack Huddle" : nil
            } else {
                service = candidates[bundleID]
            }
        }
    }

    public static func suggestion(processes: [(bundleID: String, runningInput: Bool)], selfBundleID: String?,
                                  window: Window? = nil, dismissed: MeetingSuggestion? = nil) -> MeetingSuggestion? {
        var active = Set(processes.filter { $0.runningInput && $0.bundleID != selfBundleID }
            .map { applicationID($0.bundleID) }).subtracting([selfBundleID ?? ""])
        if active.contains("com.apple.WebKit.GPU"), window?.bundleID == "com.apple.Safari" {
            active.insert("com.apple.Safari")
        }
        if let window, active.contains(window.bundleID), let name = window.service {
            let match = MeetingSuggestion(bundleID: window.bundleID, appName: name)
            if match != dismissed { return match }
        }
        // Bei mehreren Apps unabhängig von der Reihenfolge der CoreAudio-Objekte entscheiden.
        for id in active.sorted() where id != window?.bundleID && id != dismissed?.bundleID && browsers[id] == nil && id != slack {
            if let name = candidates[id] { return MeetingSuggestion(bundleID: id, appName: name) }
        }
        return nil
    }

    private static func serviceForURL(_ document: String) -> String? {
        guard let url = URLComponents(string: document), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        let path = url.path.lowercased()
        switch host {
        case "meet.google.com":
            if matches(path, #"^/[a-z]{3}-[a-z]{4}-[a-z]{3}/?$"#) { return "Google Meet" }
        case _ where host == "zoom.us" || host == "zoom.com" || host.hasSuffix(".zoom.us") || host.hasSuffix(".zoom.com"):
            if matches(path, #"^/(j/[0-9]{9,11}|wc/(join/[0-9]{9,11}|[0-9]{9,11}/(join|start)))/?$"#) { return "Zoom" }
        case "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft":
            if matches(path, #"^/(l/meetup-join/19:meeting_[^/]+/[^/]+|meet/[0-9]+|v2/meet/[0-9]+)/?$"#) { return "Teams" }
        case _ where host == "webex.com" || host.hasSuffix(".webex.com"):
            if matches(path, #"^/(meet|join|wbxmjs/joinservice)/[^/]+/?$"#) { return "Webex" }
        case "app.slack.com", "slack.com":
            if matches(path, #"^/huddle/[a-z0-9]+/[a-z0-9]+/?$"#) { return "Slack Huddle" }
        default: break
        }
        return nil
    }

    private static func serviceForTitle(_ title: String) -> String? {
        var title = title.replacingOccurrences(of: #"^\([0-9]+\)\s+"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: #" [–—-] (google chrome|safari|microsoft edge|brave|mozilla firefox)( [–—-] .+)?$"#,
                                           with: "", options: .regularExpression)
        if matches(title, #"^(google )?meet [–—-] [a-z]{3}-[a-z]{4}-[a-z]{3}( [–—-] [^-–—|]+)?$"#) { return "Google Meet" }
        if title == "zoom meeting" || title == "zoom workplace - meeting" { return "Zoom" }
        if matches(title, #"^(meeting|besprechung)( in .+)? [|–—-] microsoft teams$"#) { return "Teams" }
        if title == "webex meeting" || title == "cisco webex meetings" { return "Webex" }
        if isHuddle(title) && title.hasSuffix("slack") { return "Slack Huddle" }
        return nil
    }

    private static func isHuddle(_ title: String) -> Bool {
        matches(title, #"^(slack )?huddle( (in|with|mit|[|–—-]) .+)?$"#)
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }
}
