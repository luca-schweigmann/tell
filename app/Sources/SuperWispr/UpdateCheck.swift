import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Nur ein Hinweis aus Tells eigenem Feed. Kein Downloadlink wird zurückgegeben.
/// Auswahl, Signatur, System- und Installationsprüfung bleiben vollständig bei Sparkle.
enum UpdateCheck {
    struct Version: Equatable, Sendable {
        let build: Int
        let name: String
    }

    enum Stage: Sendable { case offered, downloaded, onQuit, installing }
    struct Pending: Equatable, Sendable {
        let version: Version
        let stage: Stage

        var status: String {
            switch stage {
            case .offered: "\(version.name) angeboten"
            case .downloaded: "\(version.name) geladen"
            case .onQuit: "\(version.name) zur Installation beim Beenden vorgemerkt"
            case .installing: "Installation von \(version.name) läuft"
            }
        }
    }

    /// Ein bereits offener Dialog kann eine Installation während einer Aufnahme auslösen.
    /// Der Aufrufer prüft vor der Übergabe an Sparkle noch einmal auf demselben MainActor.
    final class Installation {
        private var resume: (() -> Void)?
        private(set) var terminating = false
        var deferred: Bool { resume != nil }

        func postpone(ifBusy busy: Bool, handler: @escaping () -> Void) -> Bool {
            if deferred { return true }
            guard busy else { return false }
            resume = handler
            return true
        }

        func continueIfIdle(busy: Bool) {
            guard !busy, let handler = resume else { return }
            resume = nil
            willInstall()
            handler()
        }

        func willInstall() { terminating = true }
        func cancel() { resume = nil; terminating = false }
        /// Nur das Update selbst wartet auf das Ende einer Aufnahme. Solange es nur aufgeschoben ist (`deferred`), kann
        /// es Tell nicht beenden: Dann kommt das Beenden vom Nutzer oder von macOS und gilt.
        func blockTermination(busy: Bool) -> Bool { busy && terminating }
    }

    /// Nur ersetzen, wenn auch Sparkle selbst keine Referenz mehr hält.
    static func releaseIfIdle<T: AnyObject>(_ instance: inout T?) -> Bool {
        weak var previous = instance
        instance = nil
        instance = previous
        return instance == nil
    }
    enum Action: Equatable {
        case waitForCapture, fresh, showPending, keepPending
    }

    static func decide(pending: Pending?, latest: Version?, sessionActive: Bool, capturing: Bool) -> Action {
        guard !capturing else { return .waitForCapture }
        guard let pending else { return sessionActive ? .keepPending : .fresh }
        guard let latest, latest.build >= pending.version.build else { return .keepPending }
        if latest.build == pending.version.build { return .showPending }
        if sessionActive || pending.stage == .onQuit || pending.stage == .installing { return .keepPending }
        return .fresh
    }

    static func registerDefaults(in defaults: UserDefaults, info: [String: Any]) {
        guard info["SUAllowsAutomaticUpdates"] as? Bool == true,
              info["SUAutomaticallyUpdate"] == nil else { return }
        // Registrierte Werte haben niedrigere Priorität als eine gespeicherte Entscheidung.
        defaults.register(defaults: ["SUAutomaticallyUpdate": true])
    }

    /// Unterstützt nur das Format aus appcast.template.xml. Bei Unklarheit nichts verwerfen.
    static func newest(in data: Data, system: OperatingSystemVersion, currentBuild: Int, arm64: Bool) -> Version? {
        guard data.count <= 512 * 1024, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let doc = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let rss = doc.rootElement(), rss.name == "rss",
              rss.namespace(forPrefix: "sparkle")?.stringValue == "http://www.andymatuschak.org/xml-namespaces/sparkle",
              let channel = rss.elements(forName: "channel").first else { return nil }
        let os = [system.majorVersion, system.minorVersion, system.patchVersion]
        func components(_ value: String) -> [Int]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { Int($0) }
            guard (1...3).contains(parts.count), numbers.count == parts.count,
                  numbers.allSatisfy({ $0 >= 0 }) else { return nil }
            return numbers + Array(repeating: 0, count: 3 - numbers.count)
        }
        var best: Version?
        for item in channel.elements(forName: "item") {
            func field(_ key: String) -> String? {
                item.elements(forName: "sparkle:" + key).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard field("channel") == nil, field("informationalUpdate") == nil,
                  let build = Int(field("version") ?? ""), build > currentBuild,
                  let name = field("shortVersionString"), components(name) != nil,
                  let minimum = components(field("minimumSystemVersion") ?? "0"),
                  !os.lexicographicallyPrecedes(minimum),
                  let minBuild = Int(field("minimumUpdateVersion") ?? "0"), currentBuild >= minBuild,
                  let file = item.elements(forName: "enclosure").first,
                  let link = URL(string: file.attribute(forName: "url")?.stringValue ?? ""),
                  link.scheme == "https", link.host == "usetell.app",
                  let signature = file.attribute(forName: "sparkle:edSignature")?.stringValue,
                  Data(base64Encoded: signature)?.count == 64 else { continue }
            if let value = field("maximumSystemVersion") {
                guard let maximum = components(value), !maximum.lexicographicallyPrecedes(os) else { continue }
            }
            if let hardware = field("hardwareRequirements"), !(arm64 && hardware == "arm64") { continue }
            if build > best?.build ?? 0 { best = Version(build: build, name: name) }
        }
        return best
    }
}
