import AVFoundation
import CryptoKit
import Foundation
import Security
import TellCore

// MARK: - Share-Link über den eigenen clip-worker (D-012, D-013)
//
// Spricht genau das Protokoll von `clip-worker/` (master): `PUT /upload/<id>` (Video), `?teil=poster` (JPG),
// `?teil=meta` (meta.json ≤ 512 KiB), `DELETE /upload/<id>` (Widerruf), immer mit `Authorization: Bearer <token>`.
// POINT und Kunde kommen nie bis zum ersten `URLRequest`: ohne `ClipUploadPermit` lässt sich `ClipWorkerRequests` nicht bauen.
// Der Uploader liest die Clip-Dateien nur. Jeder Fehlerpfad lässt `clip.mp4` und das Transkript unberührt.
// Hochgeladen wird nur, was aus dem geprüften Paket selbst kommt: die eigene Exportdatei dieser Freigabe
// (`share-<uuid>.mp4` aus `ClipExporter.export`), ein Poster aus genau dieser Datei und meta.json. Die Exportdatei gehört
// dem Upload exklusiv und wird danach entfernt.

/// Eigener Clip-Worker: Basis-Adresse (nur https) und Upload-Token (`wrangler secret put UPLOAD_TOKEN`)
public struct ClipWorkerConfig: Sendable, Equatable, Codable {
    public let baseURL: URL
    public let token: String

    /// `nil`, wenn Adresse kein https ist, kein Host hat oder das Token leer ist. Pfad, Query und Schrägstrich fallen weg.
    public init?(base: String, token: String) {
        var raw = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = "https://" + raw }
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(where: \.isNewline),
              var c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              let host = c.host, !host.isEmpty else { return nil }
        c.scheme = "https"
        c.host = host.lowercased()
        if c.port == 443 { c.port = nil }
        c.path = ""
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        guard let url = c.url else { return nil }
        baseURL = url
        self.token = t
    }

    public var host: String { baseURL.host?.lowercased() ?? "" }

    /// Host inklusive abweichendem Port (z. B. `clips.example.com:8443`), damit Worker-Wechsel auf demselben Host erkannt werden.
    public var authority: String {
        guard let port = baseURL.port, port != 443 else { return host }
        return "\(host):\(port)"
    }

    /// Anzeige ohne Token: `clips.example.com` (oder mit Port)
    public var displayHost: String { authority }
}

/// Zufällige, nicht erratbare Clip-ID für den Worker (6 bis 64 Zeichen aus `a-z A-Z 0-9 _ -`).
/// Bewusst nicht die lokale UUID: der Link verrät nichts über das Paket auf dem Mac.
public enum ClipRemoteID {
    public static func isValid(_ id: String) -> Bool {
        (6...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// 128 bit Zufall, base64url ohne Auffüllung (22 Zeichen)
    public static func make() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var g = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: 0...255, using: &g) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Link eines Clips (`link.json` im Paket). `pending` = Upload begonnen, aber nicht fertig (oder der Rückbau ging nicht
/// durch): die ID steht vor dem ersten `PUT` in `link.json`, ein neuer Versuch nutzt sie wieder, „Widerrufen“ bleibt möglich.
public struct ClipShareLink: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case pending, live }
    public var remoteID: String
    public var url: URL?
    public var workerHost: String
    public var createdAt: Date
    public var state: State
    /// Ausschnitt (Sekunden im Original), der unter diesem Link liegt. `nil` = Link aus einer Version ohne diesen Nachweis.
    public var sharedTrimStart: Double?
    public var sharedTrimEnd: Double?

    public init(remoteID: String, url: URL? = nil, workerHost: String, createdAt: Date = Date(), state: State,
                sharedTrim: ClipTrim? = nil) {
        self.remoteID = remoteID
        self.url = url
        self.workerHost = workerHost
        // ganze Sekunden: `link.json` speichert ISO-8601 ohne Bruchteile, gelesen muss derselbe Wert herauskommen
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.state = state
        // Millisekunden: so steht es im HMAC und in `link.json` gleich
        sharedTrimStart = sharedTrim.map { ($0.start * 1000).rounded() / 1000 }
        sharedTrimEnd = sharedTrim.map { ($0.end * 1000).rounded() / 1000 }
    }

    public var isLive: Bool { state == .live && url != nil }

    /// Zeigt der Link höchstens, was `trim` heute zeigt? Fehlt der Nachweis oder wurde der Clip seit dem Teilen enger
    /// getrimmt, nein: dann enthielte der alte Link herausgeschnittene Sekunden.
    public func covers(_ trim: ClipTrim) -> Bool {
        guard let start = sharedTrimStart, let end = sharedTrimEnd else { return false }
        let tolerance = 0.002
        return start >= trim.start - tolerance && end <= trim.end + tolerance
    }
}

extension ClipPackage {
    public static let linkName = "link.json"
    public var linkURL: URL { url.appendingPathComponent(Self.linkName) }

    /// Gespeicherter, geprüfter Link. `nil` = kein Link oder `link.json` unlesbar/nicht von diesem Mac (dann zeigt die
    /// Oberfläche nichts an; `ClipUploader.revoke` meldet den Fall als Fehler statt still Erfolg).
    public func shareLink() -> ClipShareLink? {
        guard let store = loadedFrom else { return nil }
        return try? store.readLink(for: self)
    }
}

/// `link.json` auf der Platte: der Link plus HMAC über Clip-ID, Worker (inkl. Port), Worker-ID, Zustand, Adresse und Datum.
/// Schlüssel per HKDF aus dem Store-Schlüssel (wie das Profil-Siegel). Ein von Hand umgeschriebener Link (andere Worker-ID,
/// anderer Host, fremdes Paket) passt nicht und wird abgelehnt: kein `DELETE` auf eine untergeschobene ID.
struct ClipStoredLink: Codable {
    static let schema = "tell.clip.share-link/v1"
    var schema: String
    var link: ClipShareLink
    var tag: String

    static func key(_ keys: any JournalKeyStore) -> SymmetricKey? {
        guard let k = keys.key() else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: k, info: Data(schema.utf8), outputByteCount: 32)
    }

    static func message(_ l: ClipShareLink, clipID: UUID) -> Data {
        var parts = [schema, clipID.uuidString.lowercased(), l.workerHost, l.remoteID, l.state.rawValue,
                     l.url?.absoluteString ?? "-", String(Int64(l.createdAt.timeIntervalSince1970))]
        // Ausschnitt nur, wenn vorhanden: ältere `link.json` ohne Nachweis bleiben gültig (nur ohne `share_url` für Agents)
        if let start = l.sharedTrimStart, let end = l.sharedTrimEnd {
            parts.append("trim=\(Int64((start * 1000).rounded()))-\(Int64((end * 1000).rounded()))")
        }
        return Data(parts.joined(separator: "|").utf8)
    }
}

extension ClipStore {
    /// Link mit HMAC sichern. Ohne Store-Schlüssel kein Link (dann auch kein Upload).
    public func saveLink(_ link: ClipShareLink, for package: ClipPackage) throws {
        guard let key = ClipStoredLink.key(keys) else { throw JournalCipher.Failure.keyUnavailable }
        let mac = HMAC<SHA256>.authenticationCode(for: ClipStoredLink.message(link, clipID: package.id), using: key)
        let stored = ClipStoredLink(schema: ClipStoredLink.schema, link: link, tag: Data(mac).base64EncodedString())
        try Self.encoder.encode(stored).write(to: package.linkURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: package.linkURL.path)
    }

    /// `nil` = es gibt keine `link.json`. Unlesbar, kaputt, ohne/mit falschem HMAC oder ohne Schlüssel: `linkUnreadable`.
    public func readLink(for package: ClipPackage) throws -> ClipShareLink? {
        let url = package.linkURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { throw ClipShareError.linkUnreadable("nicht lesbar") }
        guard let stored = try? Self.decoder.decode(ClipStoredLink.self, from: data), stored.schema == ClipStoredLink.schema,
              let given = Data(base64Encoded: stored.tag) else {
            throw ClipShareError.linkUnreadable("beschädigt oder aus einer anderen Version")
        }
        guard let key = ClipStoredLink.key(keys) else { throw ClipShareError.linkUnreadable("Schlüssel fehlt") }
        guard HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: ClipStoredLink.message(stored.link, clipID: package.id),
                                                     using: key) else {
            throw ClipShareError.linkUnreadable("nicht von diesem Mac oder verändert")
        }
        return stored.link
    }

    public func removeLink(for package: ClipPackage) {
        try? FileManager.default.removeItem(at: package.linkURL)
    }
}

// MARK: Fehler

/// Jeder Fehler endet mit lokal unversehrtem Clip und einem Satz, der sagt, was als Nächstes zu tun ist.
public enum ClipShareError: Error, Equatable, Sendable, CustomStringConvertible {
    /// POINT/Kunde: lokal abgelehnt, kein Request entstanden
    case privacyLocalOnly(String)
    case notConfigured
    case insecureWorker
    case missingFile(String)
    /// `link.json` ließ sich nicht schreiben: ohne gespeicherte ID kein Upload (bzw. Upload zurückgebaut)
    case linkNotSaved(String)
    case metaTooLarge(Int)
    /// 401: Token fehlt oder passt nicht
    case unauthorized
    /// 403 vom Worker (zweite Privacy-Sicherung)
    case rejectedByWorker
    /// 413
    case tooLarge
    /// 429: Tageskontingent des Workers erschöpft (nach den Wiederholungen bzw. mit `Retry-After` über 30 s)
    case quotaExceeded
    /// 410: Upload-Sitzung abgelaufen oder widerrufen
    case gone
    case badRequest(String)
    case server(Int)
    case offline
    case timeout
    case network(String)
    case badResponse
    /// Link liegt auf einem anderen Worker als dem eingerichteten
    case otherWorker(String)
    /// `link.json` ist da, aber unlesbar, beschädigt oder nicht von diesem Mac: weder Upload noch Widerruf raten eine ID
    case linkUnreadable(String)
    /// Übergebene Exportdatei gehört nicht zu diesem Paket oder wurde nach dem Export verändert
    case exportMismatch

    public var description: String {
        let keep = "Der Clip bleibt lokal."
        switch self {
        case .privacyLocalOnly(let reason): return "\(reason) Kein Upload."
        case .notConfigured: return "Kein Clip-Worker eingerichtet. Adresse und Upload-Token eintragen, dann erneut teilen."
        case .insecureWorker: return "Clip-Worker braucht eine https-Adresse. \(keep)"
        case .missingFile(let name): return "\(name) fehlt im Clip-Paket. \(keep)"
        case .linkNotSaved(let detail): return "Link-Status ließ sich nicht sichern (\(detail)). Kein Link ist aktiv. \(keep)"
        case .metaTooLarge(let bytes): return "Metadaten sind zu groß (\(bytes / 1024) KB, erlaubt 512 KB). \(keep)"
        case .unauthorized: return "Upload-Token passt nicht zum Clip-Worker. Token prüfen und erneut versuchen. \(keep)"
        case .rejectedByWorker: return "Der Clip-Worker lehnt diesen Clip ab (Privacy-Sperre). \(keep)"
        case .tooLarge: return "Der Clip-Worker nimmt so große Daten nicht an. \(keep)"
        case .quotaExceeded: return "Tageslimit des Clip-Workers erreicht. Morgen erneut versuchen. \(keep)"
        case .gone: return "Upload-Sitzung ist abgelaufen oder wurde widerrufen. Bitte erneut teilen. \(keep)"
        case .badRequest(let code): return "Der Clip-Worker versteht die Anfrage nicht (\(code)). \(keep)"
        case .server(let status): return "Clip-Worker meldet Fehler \(status). Gleich noch einmal versuchen. \(keep)"
        case .offline: return "Keine Verbindung zum Clip-Worker. Erneut versuchen, sobald du online bist. \(keep)"
        case .timeout: return "Clip-Worker antwortet nicht rechtzeitig. Erneut versuchen. \(keep)"
        case .network(let detail): return "Upload abgebrochen: \(detail). \(keep)"
        case .badResponse: return "Unerwartete Antwort vom Clip-Worker. \(keep)"
        case .otherWorker(let host): return "Der Link liegt auf \(host), eingerichtet ist ein anderer Clip-Worker."
        case .linkUnreadable(let detail):
            return "Link-Datei des Clips ist \(detail). Tell widerruft oder ersetzt keinen Link, den es nicht sicher lesen kann; im Clip-Worker prüfen. \(keep)"
        case .exportMismatch: return "Exportdatei passt nicht zum Clip. Bitte erneut teilen. \(keep)"
        }
    }

    /// Lohnt ein neuer Versuch (ggf. nach Token- oder Adresskorrektur)?
    public var canRetry: Bool {
        switch self {
        case .privacyLocalOnly, .rejectedByWorker, .missingFile, .metaTooLarge, .tooLarge, .linkUnreadable: false
        default: true
        }
    }

    static func from(status: Int, body: Data) -> ClipShareError? {
        switch status {
        case 200..<300: return nil
        case 401: return .unauthorized
        case 403: return .rejectedByWorker
        case 410: return .gone
        case 413: return .tooLarge
        case 429: return .quotaExceeded
        case 400..<500:
            let code = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String
            return .badRequest(code ?? "\(status)")
        case 500..<600: return .server(status)
        default: return .badResponse
        }
    }

    static func from(_ error: Error) -> ClipShareError {
        if let e = error as? ClipShareError { return e }
        guard let u = error as? URLError else { return .network((error as NSError).localizedDescription) }
        switch u.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return .offline
        case .timedOut: return .timeout
        default: return .network(u.localizedDescription)
        }
    }
}

// MARK: Transport

public enum ClipHTTPBody: Sendable, Equatable {
    case none
    case data(Data)
    case file(URL)
}

/// Austauschbarer HTTP-Weg: produktiv `URLSessionClipTransport`, in Tests ein Mitschreiber ohne Netz.
public protocol ClipHTTPTransport: Sendable {
    func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse)
}

/// Lehnt jede HTTP-Weiterleitung ab: ein 30x vom Worker (oder einem Proxy davor) bekommt nie Video, Poster, meta.json
/// oder den Bearer-Token. Die 30x-Antwort selbst endet als `badResponse`.
final class ClipRedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Ephemere `URLSession`: keine Cookies, kein Cache, keine Weiterleitungen, Video als Datei-Upload (kein ganzes MP4 im Speicher)
public struct URLSessionClipTransport: ClipHTTPTransport {
    public let session: URLSession
    static let redirectBlocker = ClipRedirectBlocker()

    /// `configuration` nur für Tests (`protocolClasses`); die Sitzung hat immer den Weiterleitungs-Blocker als Delegate.
    public init(configuration: URLSessionConfiguration? = nil) {
        let c = configuration ?? URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 60
        session = URLSession(configuration: c, delegate: Self.redirectBlocker, delegateQueue: nil)
    }

    public func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        let blocker = Self.redirectBlocker
        switch body {
        case .none: (data, response) = try await session.data(for: request, delegate: blocker)
        case .data(let d): (data, response) = try await session.upload(for: request, from: d, delegate: blocker)
        case .file(let url): (data, response) = try await session.upload(for: request, fromFile: url, delegate: blocker)
        }
        guard let http = response as? HTTPURLResponse else { throw ClipShareError.badResponse }
        return (data, http)
    }
}

// MARK: Requests (nur mit Permit)

/// Baut die Requests des kanonischen Protokolls. Ohne `ClipUploadPermit` (nur `ClipSharePolicy.uploadPermit(to:)`
/// erzeugt einen, für POINT/Kunde nie) gibt es keinen Initialisierer: kein Upload-Request ohne Profilentscheid.
public struct ClipWorkerRequests: Sendable {
    public let permit: ClipUploadPermit
    public let config: ClipWorkerConfig
    public let remoteID: String

    public init?(permit: ClipUploadPermit, config: ClipWorkerConfig, remoteID: String) {
        guard !permit.profile.capabilities.networkAllowlist.isEmpty, permit.host == config.host, ClipRemoteID.isValid(remoteID)
        else { return nil }
        self.permit = permit
        self.config = config
        self.remoteID = remoteID
    }

    /// Nur RFC-3986-unreservierte Zeichen bleiben stehen: entspricht `decodeURIComponent` im Worker
    public static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private func base(teil: String?) -> URLRequest {
        var c = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        c.path = "/upload/\(remoteID)"
        if let teil { c.queryItems = [URLQueryItem(name: "teil", value: teil)] }
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        r.httpMethod = "PUT"
        r.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        r.httpShouldHandleCookies = false
        return r
    }

    /// `PUT /upload/<id>`: Video mit allen X-Tell-Headern
    public func video(manifest m: ClipManifest, seconds: Double, width: Int, height: Int, lang: String) -> URLRequest {
        var r = base(teil: nil)
        r.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        r.setValue(Self.percentEncode(String(m.displayTitle.prefix(300))), forHTTPHeaderField: "X-Tell-Title")
        r.setValue(lang, forHTTPHeaderField: "X-Tell-Lang")
        r.setValue(String(max(0, Int(seconds.rounded()))), forHTTPHeaderField: "X-Tell-Seconds")
        r.setValue(m.createdAt.formatted(.iso8601), forHTTPHeaderField: "X-Tell-Recorded")
        r.setValue(String(width), forHTTPHeaderField: "X-Tell-Width")
        r.setValue(String(height), forHTTPHeaderField: "X-Tell-Height")
        r.setValue(permit.profile.rawValue, forHTTPHeaderField: "X-Tell-Privacy")
        return r
    }

    /// `PUT /upload/<id>?teil=poster`
    public func poster() -> URLRequest {
        var r = base(teil: "poster")
        r.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        r.setValue(permit.profile.rawValue, forHTTPHeaderField: "X-Tell-Privacy")
        return r
    }

    /// `PUT /upload/<id>?teil=meta`
    public func meta() -> URLRequest {
        var r = base(teil: "meta")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(permit.profile.rawValue, forHTTPHeaderField: "X-Tell-Privacy")
        return r
    }

    /// `DELETE /upload/<id>` (Rückbau eines halben Uploads)
    public func revoke() -> URLRequest { Self.revoke(config: config, remoteID: remoteID) }

    /// Widerruf braucht keinen Upload-Permit: er schickt nichts vom Clip, nur die ID, und nimmt einen Link aus dem Netz.
    public static func revoke(config: ClipWorkerConfig, remoteID: String) -> URLRequest {
        var c = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        c.path = "/upload/\(remoteID)"
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        r.httpMethod = "DELETE"
        r.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        r.httpShouldHandleCookies = false
        return r
    }
}

// MARK: meta.json

/// `meta.json` wie der Worker sie liest: Titel, Sprache, Kapitel (aus Markern), Transkript; Zeiten ab Ausschnitt-Beginn.
public struct ClipWorkerMeta: Codable, Sendable, Equatable {
    /// harte Grenze des Workers (`MAX_META_BYTES`)
    public static let maxBytes = 512 * 1024
    /// Grenzen, die der Viewer ohnehin anwendet
    static let maxChapters = 300, maxLines = 5000, maxText = 2000

    public struct Chapter: Codable, Sendable, Equatable { public var t: Double; public var title: String }
    public struct Line: Codable, Sendable, Equatable { public var t: Double; public var text: String }

    public var title: String
    public var lang: String
    public var privacy: String
    public var chapters: [Chapter]
    public var transcript: [Line]
    /// gesetzt, wenn Tell Transkript oder Kapitel kürzen musste, um unter 512 KiB zu bleiben
    public var truncated: Bool?

    public init(title: String, lang: String, privacy: String, chapters: [Chapter], transcript: [Line], truncated: Bool? = nil) {
        self.title = title
        self.lang = lang
        self.privacy = privacy
        self.chapters = chapters
        self.transcript = transcript
        self.truncated = truncated
    }

    /// Aus dem getrimmten Manifest (`trimmedForShare`) und dem vollen lokalen Transkript. Öffentlich gehen nur Abschnitte,
    /// die ganz im Ausschnitt liegen: ein angeschnittener Satz am Rand würde herausgeschnittene Worte verraten. Aus demselben
    /// Grund fällt ein Marker-Zitat weg, das aus einem solchen Randabschnitt stammt (Titel dann „Markierung N“).
    public static func make(shared m: ClipManifest, original trim: ClipTrim, segments: [ClipTranscriptSegment], lang: String) -> ClipWorkerMeta {
        func r(_ t: Double) -> Double { (max(0, t) * 10).rounded() / 10 }
        let inside = ClipTranscript.contained(segments, in: trim)
        // Nur Zitate übernehmen, die wörtlich durch ein vollständig enthaltenes Segment belegt sind (sonst „Markierung N“)
        let allowed = Set(inside.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let chapters = m.markers.enumerated().prefix(maxChapters).map { i, marker in
            let trimmedQuote = marker.quote?.trimmingCharacters(in: .whitespacesAndNewlines)
            let quote = trimmedQuote.flatMap { !$0.isEmpty && allowed.contains($0) ? $0 : nil }
            return Chapter(t: r(marker.time), title: String((quote ?? "Markierung \(i + 1)").prefix(300)))
        }
        let lines = inside.prefix(maxLines).compactMap { s -> Line? in
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Line(t: r(s.start), text: String(text.prefix(maxText)))
        }
        return ClipWorkerMeta(title: String(m.displayTitle.prefix(300)), lang: lang, privacy: m.profile.rawValue,
                              chapters: Array(chapters), transcript: lines)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// JSON ≤ `limit` Bytes. Zu groß: erst Transkript-Zeilen vom Ende, dann Kapitel kürzen (`truncated: true`).
    /// Passt selbst das nackte Objekt nicht, gibt es `metaTooLarge`, bevor irgendetwas gesendet wird.
    public func encoded(limit: Int = ClipWorkerMeta.maxBytes) throws -> Data {
        let full = try Self.encoder.encode(self)
        if full.count <= limit { return full }
        func size(lines: Int, chapters: Int) throws -> Data {
            var m = self
            m.transcript = Array(transcript.prefix(lines))
            m.chapters = Array(self.chapters.prefix(chapters))
            m.truncated = true
            return try Self.encoder.encode(m)
        }
        // größte Zeilenzahl, die passt (binäre Suche), Kapitel zunächst vollständig
        if try size(lines: 0, chapters: chapters.count).count <= limit {
            var lo = 0, hi = transcript.count
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if try size(lines: mid, chapters: chapters.count).count <= limit { lo = mid } else { hi = mid - 1 }
            }
            return try size(lines: lo, chapters: chapters.count)
        }
        var lo = 0, hi = chapters.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if try size(lines: 0, chapters: mid).count <= limit { lo = mid } else { hi = mid - 1 }
        }
        let out = try size(lines: 0, chapters: lo)
        guard out.count <= limit else { throw ClipShareError.metaTooLarge(out.count) }
        return out
    }
}

// MARK: Uploader

/// Teilen per Link und Widerruf mit einem Klick. Reihenfolge: `link.json` (ID, `pending`), Video, Vorschaubild, meta.json.
/// Bricht irgendetwas ab, nachdem das Video-`PUT` begonnen hat (auch eine verlorene Antwort: der Worker kann das Video
/// trotzdem gespeichert haben), wird der Link sofort per `DELETE` zurückgebaut. Geht auch das nicht durch, bleibt die ID
/// als `pending` in `link.json` und die Oberfläche bietet „Widerrufen“ an: nie ein Objekt im Bucket ohne gespeicherte ID.
public struct ClipUploader: Sendable {
    public enum Step: String, Sendable { case video, poster, meta, revoke }

    public let config: ClipWorkerConfig?
    public let transport: any ClipHTTPTransport
    public let lang: String
    /// Stückgröße und Wiederholungen für `uploadStreamed` (Tests: kleine Stücke, kurze Pausen)
    public let tuning: ClipStreamTuning
    /// Tests: läuft nach der Siegelprüfung, bevor das Transkript gelesen wird (simuliert ein untergeschobenes `transcript.json`)
    var afterPolicyCheckForTesting: (@Sendable () -> Void)?

    public init(config: ClipWorkerConfig?, transport: any ClipHTTPTransport = URLSessionClipTransport(), lang: String = "de",
                tuning: ClipStreamTuning = .standard) {
        self.config = config
        self.transport = transport
        self.lang = lang == "en" ? "en" : "de"
        self.tuning = tuning
    }

    /// Lädt die eigene Exportdatei dieser Freigabe (`export` aus `ClipExporter.export` für genau dieses Paket), ein Poster
    /// aus genau dieser Datei und meta.json hoch. Die Exportdatei muss `share-<uuid>.mp4` im Paketordner sein und noch die
    /// Bytes vom Export haben (SHA-256); sie gehört dem Upload exklusiv und wird danach in jedem Fall entfernt.
    /// POINT/Kunde (im Speicher oder im Manifest auf der Platte): `privacyLocalOnly`, bevor ein Request gebaut wird.
    public func upload(_ package: ClipPackage, export: ClipExporter.Result, store: ClipStore,
                       onStep: @escaping @Sendable (Step) -> Void = { _ in }) async throws -> ClipShareLink {
        // je Clip ein Vorgang zur Zeit: ein Löschen währenddessen bricht diesen Upload ab und wartet auf den Rückbau
        try await ClipOperationLane.shared.run(Self.laneKey(package), cancellable: true) {
            try await self.uploadNow(package, export: export, store: store, onStep: onStep)
        }
    }

    func uploadNow(_ package: ClipPackage, export: ClipExporter.Result, store: ClipStore,
                           onStep: @Sendable (Step) -> Void) async throws -> ClipShareLink {
        let ownsFile = ClipExporter.isShareFile(export.url, of: package)
        defer { if ownsFile { export.discard() } }
        // 1. Profil zuerst: vor Konfiguration, Dateien und jedem URLRequest
        let policy = try Self.checkedPolicy(package, store: store)
        guard let config else { throw ClipShareError.notConfigured }
        guard let permit = policy.uploadPermit(to: config.baseURL) else { throw ClipShareError.insecureWorker }

        // 2. Lokales vorbereiten (alles, was ohne Netz scheitern kann, scheitert hier)
        let video = export.url
        guard ownsFile else { throw ClipShareError.exportMismatch }
        let size = (try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw ClipShareError.missingFile(video.lastPathComponent) }
        guard let want = export.sha256, ClipProfileSeal.sha256(of: video) == want else { throw ClipShareError.exportMismatch }
        afterPolicyCheckForTesting?()
        let shared = package.manifest.trimmedForShare()
        let meta = try ClipWorkerMeta.make(shared: shared, original: package.manifest.trim, segments: Self.sealedSegments(package), lang: lang)
            .encoded()
        // Poster aus dem geteilten Ausschnitt, nie das rohe `thumbnail.jpg` (zeigt evtl. herausgeschnittene Sekunden)
        let poster = await Self.posterJPEG(from: video)

        // `link.json` da, aber nicht sicher lesbar: nie überschreiben (die alte ID wäre sonst nicht mehr widerrufbar)
        let previous = try store.readLink(for: package)
        if let previous, ClipRemoteID.isValid(previous.remoteID), !previous.workerHost.isEmpty,
           previous.workerHost != config.authority {
            // Bestehenden pending-/live-Link auf anderem Worker (inkl. Port) nie überschreiben, bevor er widerrufen ist
            throw ClipShareError.otherWorker(previous.workerHost)
        }
        let remoteID = previous.flatMap { $0.workerHost == config.authority && ClipRemoteID.isValid($0.remoteID) ? $0.remoteID : nil }
            ?? ClipRemoteID.make()
        guard let requests = ClipWorkerRequests(permit: permit, config: config, remoteID: remoteID) else {
            throw ClipShareError.insecureWorker
        }
        var link = ClipShareLink(remoteID: remoteID, url: previous?.url, workerHost: config.authority,
                                 createdAt: previous?.createdAt ?? Date(), state: .pending, sharedTrim: package.manifest.trim)
        // abgebrochen (Löschen wartet), bevor irgendetwas online ist: nichts zurückzubauen
        try Task.checkCancellation()
        // ID steht auf der Platte, bevor irgendein Byte rausgeht; sonst gäbe es nichts zum Widerrufen
        do { try store.saveLink(link, for: package) } catch { throw ClipShareError.linkNotSaved(Self.reason(error)) }

        // 3. Netz: vor jedem Request Profil, Siegel und Sperrmarke frisch von der Platte (POINT/Kunde inzwischen: abbrechen)
        let recheck = { _ = try Self.checkedPolicy(package, store: store, files: []) }
        do {
            onStep(.video)
            try recheck()
            let (body, _) = try await send(requests.video(manifest: shared, seconds: shared.duration, width: shared.pixelWidth,
                                                          height: shared.pixelHeight, lang: lang), body: .file(video))
            link.url = Self.clipURL(from: body, host: config.host) ?? Self.fallbackURL(config: config, id: remoteID)
            if let poster {
                onStep(.poster)
                try recheck()
                _ = try await send(requests.poster(), body: .data(poster))
            }
            onStep(.meta)
            try recheck()
            _ = try await send(requests.meta(), body: .data(meta))
            // Löschen hat abgebrochen: kein weiterer Schritt mehr, sofort zurückbauen
            try Task.checkCancellation()
            // während des letzten Requests POINT/Kunde geworden oder Siegel kaputt: zurückbauen, nie `.live` speichern
            try recheck()
        } catch {
            await rollBackUncancelled(requests, pending: link, package: package, store: store)
            throw ClipShareError.from(error)
        }
        var live = link
        live.state = .live
        do {
            try store.saveLink(live, for: package)
        } catch {
            // online, aber ohne gespeicherte ID wäre der Link nicht mehr widerrufbar: sofort wieder herunter
            await rollBackUncancelled(requests, pending: link, package: package, store: store)
            throw ClipShareError.linkNotSaved(Self.reason(error))
        }
        return live
    }

    /// Rückbau läuft auch, wenn der Upload abgebrochen wurde (eigener Task, erbt den Abbruch nicht)
    func rollBackUncancelled(_ requests: ClipWorkerRequests, pending: ClipShareLink, package: ClipPackage, store: ClipStore) async {
        await Task { await self.rollBack(requests, pending: pending, package: package, store: store) }.value
    }

    /// Schlüssel der Vorgangs-Spur: ein Clip-Paket auf der Platte
    static func laneKey(_ package: ClipPackage) -> String { package.url.standardizedFileURL.path }

    /// Halben (oder unsicheren) Upload zurückbauen. Klappt das `DELETE`, ist nichts mehr online und `link.json` geht weg;
    /// sonst bleibt die ID als `pending` stehen, damit „Widerrufen“ es später erneut versucht.
    private func rollBack(_ requests: ClipWorkerRequests, pending: ClipShareLink, package: ClipPackage, store: ClipStore) async {
        do {
            _ = try await send(requests.revoke(), body: .none)
            store.removeLink(for: package)
        } catch {
            var p = pending
            p.state = .pending
            try? store.saveLink(p, for: package)
        }
    }

    /// Link widerrufen: `DELETE /upload/<id>`, danach ist `link.json` weg. Fehler lassen den Link stehen (erneut versuchen).
    /// Auch ein `pending`-Link (Upload abgebrochen, Rückbau nicht bestätigt) wird so entfernt. POINT/Kunde: kein Request.
    public func revoke(_ package: ClipPackage, store: ClipStore) async throws {
        try await ClipOperationLane.shared.run(Self.laneKey(package)) { try await self.revokeNow(package, store: store) }
    }

    private func revokeNow(_ package: ClipPackage, store: ClipStore) async throws {
        // Unlesbare, beschädigte oder fremde `link.json`: Fehler vor jedem `DELETE`, nie stiller Erfolg
        guard let link = try store.readLink(for: package) else { return }
        _ = try Self.checkedPolicy(package, store: store)
        guard let config else { throw ClipShareError.notConfigured }
        guard link.workerHost == config.authority else { throw ClipShareError.otherWorker(link.workerHost) }
        guard ClipRemoteID.isValid(link.remoteID) else {
            store.removeLink(for: package)
            return
        }
        do {
            _ = try await send(ClipWorkerRequests.revoke(config: config, remoteID: link.remoteID), body: .none)
        } catch {
            throw ClipShareError.from(error)
        }
        store.removeLink(for: package)
    }

    /// Clip löschen, ohne einen öffentlichen Link zurückzulassen: liegt `link.json` im Paket (aktiv oder `pending`), wird
    /// zuerst widerrufen. Scheitert das, bleibt das Paket samt `link.json` unangetastet (erneut versuchbar) und der Fehler
    /// kommt zurück. Ohne Link wird nur lokal gelöscht, ohne Request.
    /// Läuft gerade ein Upload dieses Clips, wird er abgebrochen und sein Rückbau abgewartet: kein spätes `PUT` kann
    /// danach Daten neu anlegen, deren `link.json` schon gelöscht ist.
    public func delete(_ package: ClipPackage, store: ClipStore) async throws {
        let key = Self.laneKey(package)
        await ClipOperationLane.shared.cancelRunning(key)
        try await ClipOperationLane.shared.run(key) {
            if FileManager.default.fileExists(atPath: package.linkURL.path) {
                try await self.revokeNow(package, store: store)
            }
            try store.delete(package)
        }
    }

    /// Profil im Speicher und auf der Platte (Manifest, Siegel, Sperrmarke): alles muss den Link erlauben und übereinstimmen.
    /// So kommt weder ein im Speicher umgebautes noch ein auf der Platte umgeschriebenes Paket an der Sperre vorbei.
    /// `files`: gebundene Inhaltsdateien, deren Hash geprüft wird. Vor jedem einzelnen Sendeversuch reicht `[]` (Manifest,
    /// Siegel, Sperrmarke): das Video wurde vor dem ersten Request gehasht, die Exportbytes prüft der Upload selbst.
    static func checkedPolicy(_ package: ClipPackage, store: ClipStore,
                              files: [String] = ClipProfileSeal.boundFiles) throws -> ClipSharePolicy {
        let policy = package.manifest.policy
        guard policy.allows(.cloudLink) else {
            throw ClipShareError.privacyLocalOnly(policy.lockReason ?? "Dieser Clip bleibt auf diesem Mac.")
        }
        guard let disk = store.load(package.url) else { throw ClipShareError.missingFile(ClipPackage.manifestName) }
        // Profil-Siegel und Sperrmarke frisch von der Platte: ein auf „privat“ umgeschriebenes Manifest reicht nicht
        if let reason = ClipProfileSeal.denial(disk, for: .cloudLink, files: files) { throw ClipShareError.privacyLocalOnly(reason) }
        guard disk.manifest.id == package.manifest.id, disk.manifest.profile == package.manifest.profile else {
            throw ClipShareError.privacyLocalOnly("Profil des Clips passt nicht zum Paket auf diesem Mac.")
        }
        return policy
    }

    /// Transkript aus genau den einmal gelesenen und gegen das Siegel geprüften Bytes; passt es nicht: kein Request
    static func sealedSegments(_ package: ClipPackage) throws -> [ClipTranscriptSegment] {
        guard let segments = ClipProfileSeal.sealedTranscript(package, for: .cloudLink) else {
            throw ClipShareError.privacyLocalOnly(ClipProfileSeal.foreignContent)
        }
        return segments
    }

    /// Erstes Bild der Exportdatei (bei 0,2 s, sonst bei 0) als JPEG. `nil` = kein Poster-Upload, nie ein Ersatzbild.
    static func posterJPEG(from video: URL) async -> Data? {
        for t in [0.2, 0] {
            if let image = await ClipExporter.thumbnail(of: video, at: t), let jpeg = ClipThumbnail.jpegData(image) { return jpeg }
        }
        return nil
    }

    static func reason(_ error: Error) -> String {
        ((error as NSError).localizedFailureReason ?? (error as NSError).localizedDescription)
    }

    func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport.send(request, body: body)
        if let e = ClipShareError.from(status: response.statusCode, body: data) { throw e }
        return (data, response)
    }

    /// `{"ok":true,"url":"https://…/c/<id>"}`: nur https auf dem eigenen Worker-Host wird übernommen
    static func clipURL(from body: Data, host: String) -> URL? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let s = obj["url"] as? String,
              let url = URL(string: s), url.scheme == "https", url.host?.lowercased() == host else { return nil }
        return url
    }

    static func fallbackURL(config: ClipWorkerConfig, id: String) -> URL {
        var c = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        c.path = "/c/\(id)"
        return c.url!
    }
}

// MARK: Zugangsdaten

/// Wo Adresse und Upload-Token liegen. Produktiv im Schlüsselbund, in Tests im Speicher.
public protocol ClipWorkerCredentialStore: Sendable {
    func load() -> ClipWorkerConfig?
    @discardableResult func save(_ config: ClipWorkerConfig) -> Bool
    func clear()
}

public final class InMemoryClipWorkerCredentials: ClipWorkerCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ClipWorkerConfig?
    public init(_ config: ClipWorkerConfig? = nil) { stored = config }
    public func load() -> ClipWorkerConfig? { lock.withLock { stored } }
    public func save(_ config: ClipWorkerConfig) -> Bool { lock.withLock { stored = config }; return true }
    public func clear() { lock.withLock { stored = nil } }
}

/// Login-Schlüsselbund, nur dieses Gerät (`…ThisDeviceOnly`, nicht synchronisiert). Token nie in UserDefaults oder Dateien.
public struct KeychainClipWorkerCredentials: ClipWorkerCredentialStore {
    public static let defaultService = "de.lucaschweigmann.tell.clip-worker"
    public let service: String
    public let account: String

    public init(service: String = KeychainClipWorkerCredentials.defaultService, account: String = "upload-v1") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() -> ClipWorkerConfig? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        return ClipWorkerConfig(base: stored.base, token: stored.token)
    }

    /// Erst `SecItemUpdate` auf den bestehenden Eintrag, `SecItemAdd` nur bei `errSecItemNotFound`: ein gescheitertes
    /// Speichern löscht nie ein funktionierendes Token.
    @discardableResult
    public func save(_ config: ClipWorkerConfig) -> Bool {
        guard let data = try? JSONEncoder().encode(Stored(base: config.baseURL.absoluteString, token: config.token)) else { return false }
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                    kSecAttrLabel as String: "Tell Clip-Worker"]
        let updated = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var add = query
        add.merge(attrs) { _, new in new }
        add[kSecAttrSynchronizable as String] = false
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public func clear() { SecItemDelete(query as CFDictionary) }

    private struct Stored: Codable { var base: String; var token: String }
}

// MARK: - „Verbindung testen“ für den eigenen Clip-Worker (BYO R2)
//
// Ein einziger, nicht verändernder Request: `PUT /upload/tell.probe` ohne Body mit dem Bearer-Token. Der Worker prüft
// zuerst das Token (falsch: 401) und dann die ID; `tell.probe` ist nie eine gültige Clip-ID (Punkt, siehe `ClipRemoteID`),
// ein echter Worker antwortet also `400 invalid_id`, bevor er den Bucket anfasst. So beweist eine Antwort Adresse und
// Token, ohne dass irgendetwas gespeichert oder gelöscht wird. Weiterleitungen werden nie verfolgt (Token bleibt beim Host).

/// Ergebnis eines Verbindungstests, jeder Fall mit einem Satz für die Oberfläche
public enum ClipConnectionStatus: Sendable, Equatable {
    case ok(host: String)
    case notConfigured
    case invalidAddress
    case insecure
    case unauthorized
    /// 403: etwas vor dem Worker (z. B. Cloudflare Access, WAF) blockt, bevor der Worker das Token sieht
    case forbidden
    case redirected
    case notAWorker(status: Int)
    case server(status: Int)
    case offline
    case timeout
    case network(String)

    public var isOK: Bool { if case .ok = self { true } else { false } }

    /// Token falsch: Feld für das Token hervorheben
    public var tokenProblem: Bool { self == .unauthorized }

    public var message: String {
        switch self {
        case .ok(let host): "Verbindung steht. \(host) nimmt dein Upload-Token an."
        case .notConfigured: "Adresse und Upload-Token eintragen, dann testen."
        case .invalidAddress: "Das ist keine gültige Adresse. Beispiel: clips.example.com"
        case .insecure: "Nur https-Adressen. Der Worker auf Cloudflare hat immer https."
        case .unauthorized: "Token passt nicht. Im Worker gesetzt mit wrangler secret put UPLOAD_TOKEN, hier genau dasselbe eintragen."
        case .forbidden: "Zugriff blockiert (Status 403). Vor dem Worker sitzt ein Schutz wie Cloudflare Access oder eine Firewall-Regel. Für diese Adresse freigeben, dann erneut testen."
        case .redirected: "Die Adresse leitet weiter. Trag die Worker-Adresse direkt ein, Tell folgt keiner Umleitung."
        case .notAWorker(let status): "Unter dieser Adresse antwortet kein Tell-Clip-Worker (Status \(status)). Adresse prüfen."
        case .server(let status): "Der Worker meldet Fehler \(status). In einer Minute erneut testen."
        case .offline: "Keine Verbindung. Bist du online und stimmt die Adresse?"
        case .timeout: "Der Worker antwortet nicht innerhalb von \(Int(ClipUploader.probeTimeout)) Sekunden. Erneut testen."
        case .network(let detail): "Test abgebrochen: \(detail)"
        }
    }
}

extension ClipUploader {
    /// nie eine gültige Clip-ID (enthält einen Punkt): ein echter Worker lehnt sie ab, bevor er den Bucket anfasst
    public static let probeID = "tell.probe"
    public static let probeTimeout: TimeInterval = 15

    /// `PUT /upload/tell.probe` ohne Body, nur mit Bearer-Token
    public static func probeRequest(config: ClipWorkerConfig) -> URLRequest {
        var c = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        c.path = "/upload/\(probeID)"
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: probeTimeout)
        r.httpMethod = "PUT"
        r.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("0", forHTTPHeaderField: "Content-Length")
        r.httpShouldHandleCookies = false
        return r
    }

    /// Prüft Adresse und Token des eingerichteten Workers mit einem nicht verändernden Request
    public func testConnection() async -> ClipConnectionStatus {
        guard let config else { return .notConfigured }
        do {
            let (body, response) = try await transport.send(Self.probeRequest(config: config), body: .none)
            return Self.interpretProbe(status: response.statusCode, body: body, host: config.displayHost)
        } catch {
            switch ClipShareError.from(error) {
            case .offline: return .offline
            case .timeout: return .timeout
            case .badResponse: return .notAWorker(status: 0)
            case let other: return .network(Self.shortDetail(other, error))
            }
        }
    }

    /// Direkt aus den Eingabefeldern (vor dem Sichern): erst lokal prüfen, dann ein Request
    public static func testConnection(address: String, token: String,
                                      transport: any ClipHTTPTransport = URLSessionClipTransport()) async -> ClipConnectionStatus {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !t.isEmpty else { return .notConfigured }
        if let scheme = URLComponents(string: a)?.scheme?.lowercased(), a.contains("://"), scheme != "https" { return .insecure }
        guard let config = ClipWorkerConfig(base: a, token: t) else { return .invalidAddress }
        return await ClipUploader(config: config, transport: transport).testConnection()
    }

    static func interpretProbe(status: Int, body: Data, host: String) -> ClipConnectionStatus {
        let code = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String
        switch status {
        case 400 where code == "invalid_id": return .ok(host: host)
        case 401: return .unauthorized
        case 403: return .forbidden
        case 300..<400: return .redirected
        case 500..<600: return .server(status: status)
        default: return .notAWorker(status: status)
        }
    }

    private static func shortDetail(_ e: ClipShareError, _ raw: Error) -> String {
        if case .network(let d) = e { return d }
        return (raw as NSError).localizedDescription
    }
}

// MARK: Vorgangs-Spur je Clip

/// Je Clip genau ein Vorgang zur Zeit (Hochladen samt Rückbau, Widerrufen, Löschen), in Aufrufreihenfolge. Hochladen
/// ist abbrechbar: `cancelRunning` oder `Task.cancel` des Aufrufers beendet es am nächsten Schritt, der Rückbau läuft
/// trotzdem zu Ende.
public actor ClipOperationLane {
    public static let shared = ClipOperationLane()

    private var tails: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var cancels: [String: (id: UUID, cancel: @Sendable () -> Void)] = [:]

    public init() {}

    public func run<T: Sendable>(_ key: String, cancellable: Bool = false,
                                 _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tails[key]?.task
        let op = Task<T, Error> {
            await previous?.value
            try Task.checkCancellation()
            return try await body()
        }
        let marker = UUID()
        tails[key] = (marker, Task { _ = await op.result })
        if cancellable { cancels[key] = (marker, { op.cancel() }) }
        // abbrechbare Vorgänge enden auch, wenn der Aufrufer abbricht (`Task.cancel`); der Rückbau läuft trotzdem zu Ende
        let result = await withTaskCancellationHandler { await op.result } onCancel: { if cancellable { op.cancel() } }
        if tails[key]?.id == marker { tails[key] = nil }
        if cancels[key]?.id == marker { cancels[key] = nil }
        return try result.get()
    }

    /// Laufenden (oder wartenden) abbrechbaren Vorgang dieses Clips abbrechen
    public func cancelRunning(_ key: String) {
        cancels[key]?.cancel()
    }

    /// Läuft für diesen Schlüssel gerade etwas? (Tests)
    public func isBusy(_ key: String) -> Bool { tails[key] != nil }
}
