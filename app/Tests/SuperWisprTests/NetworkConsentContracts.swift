@testable import SuperWispr
import AppKit
import Foundation
import TellCore
import TellMeetings
import TellClips

/// Kein Netz ohne Klick: Feedback ohne private Angaben, Modelle nicht ungefragt laden, Updates nur aus gültigem Feed.
@MainActor
enum NetworkConsentContracts {
    typealias Report = (String, Bool, String) -> Void

    static func run(report: Report) async {
        await feedback(report)
        await provisioning(report)
        updates(report)
    }

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Double] = []
        var values: [Double] { lock.withLock { _values } }
        func add(_ v: Double) { lock.withLock { _values.append(v) } }
    }

    /// Zählt Versand-Aufrufe, geht nie ins Netz
    final class FakeFeedbackTransport: FeedbackTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [URLRequest] = []
        let reply: (Data, Int)
        init(reply: (Data, Int)) { self.reply = reply }
        var calls: [URLRequest] { lock.withLock { _calls } }
        func send(_ request: URLRequest) async throws -> (Data, Int) {
            lock.withLock { _calls.append(request) }
            return reply
        }
    }

    /// Feedback-Sheet: Diagnose ohne Pfade, Namen und eigene Begriffe; JSON wie im Worker; Schalter „Diagnose anhängen“
    /// greift; kein Netz, bevor „Meldung absenden“ geklickt wird
    private static func feedback(_ report: (String, Bool, String) -> Void) async {
        let info: [String: Any] = ["CFBundleShortVersionString": "5.5.1", "CFBundleVersion": "38"]
        let os = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        let privateTerms = ["maxmuster", "Max Muster", "Kunde Nord", "Supabase"]
        let leakyNotes = ["Mikrofon nicht verfügbar: /Users/maxmuster/Library/x.wav", "Fehler bei Kunde Nord",
                          "maxmuster darf nicht", "Datei ~/Desktop/a.m4a fehlt", "Supabase lädt nicht", "Mail an a@b.de"]
        let built = leakyNotes.map {
            FeedbackDiagnostics.build(info: info, os: os, architecture: "arm64", memoryBytes: 32 * 1_073_741_824, sttReady: true,
                                      sttLoading: false, micAuthorized: true, accessibility: false, screenCapture: true,
                                      speechEngine: "cohere-nano-metal", runningFromDiskImage: false,
                                      statusNote: $0, privateTerms: privateTerms)
        }
        let banned = ["/Users/", "~/", "maxmuster", "Max Muster", "Kunde Nord", "Supabase", ".wav", ".m4a", "@"]
        let leaks = built.flatMap { d in banned.filter { d.text.contains($0) } }
        let calm = FeedbackDiagnostics.build(info: info, os: os, architecture: "arm64", memoryBytes: 16 * 1_073_741_824, sttReady: false,
                                             sttLoading: true, micAuthorized: false, accessibility: true, screenCapture: false,
                                             speechEngine: "/Users/maxmuster/evil.mlmodelc", runningFromDiskImage: true,
                                             statusNote: "Sprachmodell nicht geladen \u{2013} neuer Versuch in einer Minute", privateTerms: privateTerms)
        let first = built[0]
        let diagOK = leaks.isEmpty && built.allSatisfy { $0.note == nil }
            && first.lines == ["Tell 5.5.1 (Build 38)", "macOS 26.1", "Mac: arm64, 32 GB RAM", "Spracherkennung: Bereit (cohere-nano-metal)",
                               "Mikrofon: erlaubt", "Bedienungshilfen: fehlt", "Bildschirmaufnahme: erlaubt"]
            && calm.note == "Sprachmodell nicht geladen, neuer Versuch in einer Minute" && calm.speech == "Lädt"
            && calm.speechEngine == "unbekannt" && calm.screenCapture == "fehlt"
            && calm.lines.contains("Startort: Disk-Image") && !calm.text.contains("maxmuster")
            && calm.microphone == "fehlt" && calm.memoryGB == 16
        report("Feedback: Diagnose nur Technik (Version, macOS, arm64, RAM, Erkennung+Engine, Freigaben inkl. Bildschirmaufnahme, Disk-Image), 0 Pfade, Namen, Adressen oder eigene Begriffe",
               diagOK, "Lecks \(leaks) · \(first.lines) · Hinweis \(calm.note ?? "nil")")

        // JSON wie im Worker, Schalter aus = keine Technik
        let on = FeedbackPayload.make(kind: .bug, summary: "  Pille bleibt stehen ", details: "Nach dem Einfügen bleibt sie sichtbar.",
                                      contact: "", includeDiagnostics: true, diagnostics: first)
        let off = FeedbackPayload.make(kind: .idea, summary: "Dunkler Modus", details: "Eigene Farbe für die Pille wäre schön.",
                                       contact: " ich@example.com ", includeDiagnostics: false, diagnostics: first)
        let keys = ["kind", "platform", "source", "summary", "details", "appVersion", "osVersion", "diagnostics", "contact"]
        let obj = (try? on.json()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let offObj = (try? off.json()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let payloadOK = obj.map { Set($0.keys) == Set(keys) } == true
            && obj?["kind"] == "bug" && obj?["platform"] == "mac" && obj?["source"] == "app" && obj?["summary"] == "Pille bleibt stehen"
            && obj?["diagnostics"] == first.text && obj?["appVersion"] == "Tell 5.5.1 (Build 38)" && obj?["osVersion"] == "macOS 26.1"
            && offObj?["kind"] == "idea" && offObj?["diagnostics"] == "" && offObj?["appVersion"] == "" && offObj?["osVersion"] == ""
            && offObj?["contact"] == "ich@example.com"
        let req = try? FeedbackClient.request(for: on)
        let reqOK = req?.url?.absoluteString == "https://feedback.usetell.app/v1/feedback" && req?.httpMethod == "POST"
            && req?.value(forHTTPHeaderField: "Content-Type") == "application/json" && req?.timeoutInterval == 15
            && req?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } != nil
            && (try? FeedbackClient.request(for: on, endpoint: URL(string: "http://feedback.usetell.app/v1/feedback")!)) == nil
        report("Feedback: gültiges JSON (kind, platform mac, source app, …), Diagnose-Schalter aus = Version, macOS und Diagnose leer, POST nur HTTPS mit 15 s Frist",
               payloadOK && reqOK, "Felder \(obj?.keys.sorted() ?? []) · aus \(offObj ?? [:]) · Anfrage \(reqOK)")

        // kein Netz vor dem Klick; Antwort mit Ticket-Nummer, Fehler ruhig, Ausweg im Browser
        let ticket = "fb-20261206101500-0a1b2c3d"
        let good = FakeFeedbackTransport(reply: (Data(#"{"ok":true,"id":"\#(ticket)"}"#.utf8), 201))
        let model = FeedbackModel(diagnostics: first, transport: good)
        model.summary = "Pille bleibt"
        model.details = "kurz"
        model.includeDiagnostics = false
        model.showDiagnostics = true
        await model.submit()   // zu kurz: kein Versand
        let before = good.calls.count
        model.details = "Nach dem Einfügen bleibt sie stehen."
        await model.submit()
        let sentBody = good.calls.first?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let limited = await FeedbackClient.send(on, transport: FakeFeedbackTransport(reply: (Data(#"{"ok":false,"error":"rate_limited"}"#.utf8), 429)))
        let fakeID = await FeedbackClient.send(on, transport: FakeFeedbackTransport(reply: (Data(#"{"ok":true,"id":"../etc"}"#.utf8), 201)))
        let browser = FeedbackClient.browserURL(version: "5.5.1").absoluteString
        let netOK = before == 0 && good.calls.count == 1 && model.phase == .sent(id: ticket) && sentBody?["diagnostics"] == ""
            && { if case .failed = limited { return true }; return false }() && { if case .failed = fakeID { return true }; return false }()
            && browser == "https://usetell.app/support/?source=app&platform=mac&version=5.5.1#melden"
        report("Feedback: 0 Netz vor „Meldung absenden“, danach genau 1 Anfrage, Ticket-ID geprüft, Fehler ruhig, Ausweg im Browser",
               netOK, "vorher \(before) · danach \(good.calls.count) · \(model.phase) · \(browser)")
    }

    private static func provisioning(_ report: (String, Bool, String) -> Void) async {
        // frische Instanz, ohne Netz: ohne Kandidaten und ohne Download-Erlaubnis nur ein sauberer Fehler
        let stt = LocalSTT()
        var message = ""
        do { try await stt.loadOrDownload(candidates: [], allowDownload: false) } catch { message = error.localizedDescription }
        let ready = await stt.isReady
        // vorhandene, aber kaputte Modelle: Fehler, auch mit Download-Erlaubnis nie still neu laden
        let broken = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-broken-\(UUID().uuidString)/parakeet-tdt-0.6b-v3")
        try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: broken.deletingLastPathComponent()) }
        let progress = ProgressRecorder()
        var brokenMessage = ""
        do {
            try await stt.loadOrDownload(candidates: [broken], allowDownload: true, onProgress: { progress.add($0) })
        } catch { brokenMessage = error.localizedDescription }
        report("Modell-Laden: ohne Modell kein Netz ohne Erlaubnis; kaputtes Modell wird gemeldet, nicht ersetzt",
               !ready && message.hasPrefix("Erkennungsmodell fehlt") && brokenMessage.hasPrefix("Erkennungsmodell fehlt")
               && progress.values.isEmpty, "\(message) | \(brokenMessage)")

        // abgebrochener Download: Marker nimmt den halben Ordner aus den Kandidaten, andere Modelle bleiben
        let target = broken, other = broken.deletingLastPathComponent().appendingPathComponent("parakeet-ultra")
        let before = LocalSTT.usableCandidates([other, target], target: target)
        try? Data().write(to: LocalSTT.downloadMarker(for: target))
        let during = LocalSTT.usableCandidates([other, target], target: target)
        report("Modell-Download: abgebrochen → halber Ordner wird weitergeladen statt geladen",
               before == [other, target] && during == [other]
               && LocalSTT.downloadMarker(for: target).lastPathComponent == ".parakeet-tdt-0.6b-v3.downloading",
               "\(during.map(\.lastPathComponent))")

        let seen = ProgressRecorder()
        let meter = ProgressMeter { seen.add($0) }
        [0, 0.5, 0.2, 0.5, -1, 0.501, 0.95, 0.4, 0.999, 2].forEach { meter.report($0) }
        report("Modell-Download: Fortschritt in 0…1, nie zurück, Kleinstschritte gedrosselt, 100 % kommt an",
               seen.values == [0, 0.5, 0.95, 0.999, 1], "\(seen.values)")
    }

    private static func updates(_ report: (String, Bool, String) -> Void) {
        let feed = "https://usetell.app/appcast.xml"
        let key = Data((0..<32).map(UInt8.init)).base64EncodedString()   // Form eines echten Schlüssels, keiner
        func info(_ feed: String?, _ key: String?) -> [String: Any] {
            var d: [String: Any] = [:]
            d["SUFeedURL"] = feed; d["SUPublicEDKey"] = key
            return d
        }
        let rejected: [(String, [String: Any]?)] = [
            ("kein Info.plist", nil), ("beides fehlt", info(nil, nil)), ("Feed fehlt", info(nil, key)),
            ("Schlüssel fehlt", info(feed, nil)), ("Schlüssel leer", info(feed, "")),
            ("http", info("http://usetell.app/appcast.xml", key)), ("ohne Host", info("https:///appcast.xml", key)),
            ("REPLACE", info(feed, "REPLACE_WITH_PUBLIC_KEY")), ("TODO", info(feed, "TODO")),
            ("kein Base64", info(feed, "kein schlüssel!")), ("falsche Länge", info(feed, Data(repeating: 1, count: 16).base64EncodedString())),
        ]
        let accepted = rejected.filter { AppUpdater.isFeedConfigured(info: $0.1) }.map(\.0)
        report("Updates: Feed gilt nur mit https und echtem Schlüssel (\(rejected.count) Gegenfälle)",
               accepted.isEmpty && AppUpdater.isFeedConfigured(info: info(feed, key)), accepted.joined(separator: ", "))

    }
}
