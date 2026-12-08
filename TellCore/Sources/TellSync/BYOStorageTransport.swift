import CryptoKit
import Foundation

// BYO-Speicher (D-017 · S1): Power-User legen den Tresor in eigenen Speicher, auf demselben `TSB1`-Byte-Format wie
// Tell Relay. Der Anbieter sieht nur zufällige Namen, Größen und Zeitpunkte. Kein eigener Server-Code nötig.

public struct S3Config: Sendable, Equatable {
    /// z. B. `https://s3.eu-central-1.amazonaws.com` oder `https://<konto>.r2.cloudflarestorage.com`
    public var endpoint: URL
    public var bucket: String
    /// AWS-Region; Cloudflare R2: `auto`
    public var region: String
    public var accessKeyID: String
    public var secretAccessKey: String
    /// Ordner im Bucket (mit `/` am Ende)
    public var prefix: String

    public init(endpoint: URL, bucket: String, region: String, accessKeyID: String, secretAccessKey: String, prefix: String = "tell-sync/") {
        self.endpoint = endpoint; self.bucket = bucket; self.region = region
        self.accessKeyID = accessKeyID; self.secretAccessKey = secretAccessKey
        self.prefix = prefix.isEmpty || prefix.hasSuffix("/") ? prefix : prefix + "/"
    }
}

public struct WebDAVConfig: Sendable, Equatable {
    public enum ConfigError: Error, Equatable {
        /// kein `https://` oder kein Host: Basic-Auth (Passwort) ginge sonst im Klartext über das Netz
        case insecureURL
    }

    /// Ordner-URL (nur https), z. B. `https://cloud.example.org/remote.php/dav/files/nutzer/Tell%20Sync/`
    public var folder: URL
    public var username: String
    public var password: String
    public init(folder: URL, username: String, password: String) throws {
        guard Self.isSecure(folder) else { throw ConfigError.insecureURL }
        self.folder = folder.absoluteString.hasSuffix("/") ? folder : (URL(string: folder.absoluteString + "/") ?? folder)
        self.username = username; self.password = password
    }

    /// `https://` mit nicht leerem Host
    public static func isSecure(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty
    }
}

/// Ein Transport, drei Speicher: S3/R2 (SigV4), WebDAV, lokaler/gemounteter Ordner.
public struct BYOStorageTransport: SyncTransport {
    public enum Backend: Sendable {
        case s3(S3Config)
        case webdav(WebDAVConfig)
        case folder(URL)
    }

    public let backend: Backend
    let client: any SyncHTTPClient
    /// Uhr für SigV4 (Tests setzen eine feste)
    var now: @Sendable () -> Date = { Date() }

    public init(_ backend: Backend, client: any SyncHTTPClient = URLSessionHTTPClient()) {
        self.backend = backend
        self.client = client
    }

    public var durableCursor: Bool { false }

    public func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        switch backend {
        case .s3(let c): return try await s3List(c, token: cursor)
        case .webdav(let c): return try await davList(c)
        case .folder(let u): return try FolderSyncTransport(dir: u).list(after: cursor)
        }
    }

    public func download(_ name: String) async throws -> Data {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        switch backend {
        case .s3(let c):
            let (data, r) = try await client.send(signed(c, "GET", key: c.prefix + name))
            try TellRelayTransport.check(r, [200])
            guard data.count <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
            return data
        case .webdav(let c):
            let (data, r) = try await client.send(try dav(c, "GET", c.folder.appendingPathComponent(name)))
            try TellRelayTransport.check(r, [200])
            guard data.count <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
            return data
        case .folder(let u):
            return try FolderSyncTransport(dir: u).download(name)
        }
    }

    public func upload(_ name: String, _ data: Data) async throws {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        guard data.count <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
        guard SyncEnvelope.hasSealedShape(data) else { throw SyncTransportError.unsealed }
        switch backend {
        case .s3(let c):
            let (_, r) = try await client.send(signed(c, "PUT", key: c.prefix + name, body: data))
            try TellRelayTransport.check(r, [200, 201])
        case .webdav(let c):
            let url = c.folder.appendingPathComponent(name)
            var (_, r) = try await client.send(try dav(c, "PUT", url, body: data))
            if r.statusCode == 404 || r.statusCode == 409 {
                // Ordner fehlt: einmal anlegen, dann erneut
                let (_, m) = try await client.send(try dav(c, "MKCOL", c.folder))
                try TellRelayTransport.check(m, [201, 405])
                (_, r) = try await client.send(try dav(c, "PUT", url, body: data))
            }
            try TellRelayTransport.check(r, [200, 201, 204])
        case .folder(let u):
            try FolderSyncTransport(dir: u).upload(name, data)
        }
    }

    public func delete(names: [String]) async throws {
        let valid = names.filter(SyncBlobName.isValid)
        switch backend {
        case .s3(let c):
            for n in valid {
                let (_, r) = try await client.send(signed(c, "DELETE", key: c.prefix + n))
                try TellRelayTransport.check(r, [200, 204, 404])
            }
        case .webdav(let c):
            for n in valid {
                let (_, r) = try await client.send(try dav(c, "DELETE", c.folder.appendingPathComponent(n)))
                try TellRelayTransport.check(r, [200, 204, 404])
            }
        case .folder(let u):
            try FolderSyncTransport(dir: u).delete(names: valid)
        }
    }

    // MARK: S3

    func s3List(_ c: S3Config, token: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        var query = [("list-type", "2"), ("max-keys", "1000"), ("prefix", c.prefix)]
        if let token { query.append(("continuation-token", token)) }
        let (data, r) = try await client.send(signed(c, "GET", key: nil, query: query))
        if r.statusCode == 404 { return ([], nil) }
        try TellRelayTransport.check(r, [200])
        let parsed = S3ListParser.parse(data)
        guard parsed.ok else { throw SyncTransportError.invalidResponse }
        let items = parsed.contents.compactMap { entry -> BlobMeta? in
            guard entry.key.hasPrefix(c.prefix) else { return nil }
            let name = String(entry.key.dropFirst(c.prefix.count))
            return SyncBlobName.isValid(name) ? BlobMeta(name: name, size: entry.size) : nil
        }
        return (items, parsed.truncated ? parsed.nextToken : nil)
    }

    func signed(_ c: S3Config, _ method: String, key: String?, query: [(String, String)] = [], body: Data = Data()) -> URLRequest {
        var path = c.endpoint.path.hasSuffix("/") ? String(c.endpoint.path.dropLast()) : c.endpoint.path
        path += "/" + c.bucket
        if let key { path += "/" + key }
        var comps = URLComponents()
        comps.scheme = c.endpoint.scheme
        comps.host = c.endpoint.host
        comps.port = c.endpoint.port
        comps.percentEncodedPath = SigV4.encodePath(path)
        if !query.isEmpty { comps.percentEncodedQuery = SigV4.canonicalQuery(query) }
        var r = URLRequest(url: comps.url!)
        r.httpMethod = method
        if !body.isEmpty || method == "PUT" { r.httpBody = body }
        SigV4.sign(&r, body: body, region: c.region, service: "s3", accessKey: c.accessKeyID, secret: c.secretAccessKey, date: now())
        return r
    }

    // MARK: WebDAV

    func dav(_ c: WebDAVConfig, _ method: String, _ url: URL, body: Data? = nil, depth: String? = nil) throws -> URLRequest {
        // auch eine nachträglich geänderte Konfiguration schickt das Passwort nie im Klartext
        guard WebDAVConfig.isSecure(c.folder), WebDAVConfig.isSecure(url) else { throw WebDAVConfig.ConfigError.insecureURL }
        var r = URLRequest(url: url)
        r.httpMethod = method
        let cred = Data("\(c.username):\(c.password)".utf8).base64EncodedString()
        r.setValue("Basic \(cred)", forHTTPHeaderField: "Authorization")
        if let depth { r.setValue(depth, forHTTPHeaderField: "Depth") }
        if let body { r.httpBody = body }
        return r
    }

    func davList(_ c: WebDAVConfig) async throws -> (items: [BlobMeta], nextCursor: String?) {
        let body = Data(#"<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:getcontentlength/></d:prop></d:propfind>"#.utf8)
        var req = try dav(c, "PROPFIND", c.folder, body: body, depth: "1")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        let (data, r) = try await client.send(req)
        if r.statusCode == 404 { return ([], nil) }
        try TellRelayTransport.check(r, [207])
        let entries = DAVListParser.parse(data)
        let items = entries.compactMap { e -> BlobMeta? in
            let last = e.href.split(separator: "/").last.map(String.init)?.removingPercentEncoding ?? ""
            return SyncBlobName.isValid(last) ? BlobMeta(name: last, size: e.size) : nil
        }
        return (items.sorted { $0.name < $1.name }, nil)
    }
}

// MARK: - AWS Signature Version 4

/// SigV4 nach AWS-Spezifikation (S3, R2, MinIO, Backblaze). Geprüft gegen die offiziellen S3-Beispiele.
public enum SigV4 {
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }

    static func encodePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).map { encode(String($0)) }.joined(separator: "/")
    }

    static func canonicalQuery(_ q: [(String, String)]) -> String {
        let encoded: [(String, String)] = q.map { (encode($0.0), encode($0.1)) }
        let sorted = encoded.sorted { (a: (String, String), b: (String, String)) -> Bool in a.0 == b.0 ? a.1 < b.1 : a.0 < b.0 }
        return sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    static func sha256Hex(_ d: Data) -> String { hex(Data(SHA256.hash(data: d))) }

    static func hmac(_ key: Data, _ msg: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
    }

    /// Signiert alle gesetzten Kopfzeilen plus `host`, `x-amz-date`, `x-amz-content-sha256`.
    public static func sign(_ r: inout URLRequest, body: Data, region: String, service: String, accessKey: String, secret: String, date: Date) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = f.string(from: date)
        let day = String(amzDate.prefix(8))
        let payloadHash = r.value(forHTTPHeaderField: "x-amz-content-sha256") ?? sha256Hex(body)
        r.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        r.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let url = r.url!
        var host = url.host ?? ""
        if let port = url.port, !(url.scheme == "https" && port == 443) && !(url.scheme == "http" && port == 80) { host += ":\(port)" }
        var headers: [String: String] = ["host": host]
        for (k, v) in r.allHTTPHeaderFields ?? [:] where k.lowercased() != "authorization" {
            headers[k.lowercased()] = v.trimmingCharacters(in: .whitespaces)
                .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        }
        let names = headers.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(headers[$0]!)\n" }.joined()
        let signedHeaders = names.joined(separator: ";")
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = comps?.percentEncodedPath.isEmpty == false ? comps!.percentEncodedPath : "/"
        let query = (comps?.percentEncodedQueryItems ?? []).map { ($0.name.removingPercentEncoding ?? $0.name, $0.value?.removingPercentEncoding ?? "") }
        let canonical = [r.httpMethod ?? "GET", path, canonicalQuery(query), canonicalHeaders, signedHeaders, payloadHash].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let toSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(Data(canonical.utf8))].joined(separator: "\n")
        var k = hmac(Data("AWS4\(secret)".utf8), day)
        k = hmac(k, region); k = hmac(k, service); k = hmac(k, "aws4_request")
        let signature = hex(hmac(k, toSign))
        r.setValue("AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
                   forHTTPHeaderField: "Authorization")
    }
}

// MARK: - XML

final class S3ListParser: NSObject, XMLParserDelegate {
    struct Entry { var key = ""; var size = 0 }
    var contents: [Entry] = []
    var truncated = false
    var nextToken: String?
    var ok = false
    private var current: Entry?
    private var text = ""

    static func parse(_ data: Data) -> S3ListParser {
        let p = S3ListParser()
        let x = XMLParser(data: data)
        x.delegate = p
        p.ok = x.parse()
        return p
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "Contents" { current = Entry() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "Key": current?.key = t
        case "Size": current?.size = Int(t) ?? 0
        case "Contents": if let c = current { contents.append(c) }; current = nil
        case "IsTruncated": truncated = t == "true"
        case "NextContinuationToken": nextToken = t
        default: break
        }
        text = ""
    }
}

final class DAVListParser: NSObject, XMLParserDelegate {
    struct Entry { var href = ""; var size: Int? }
    var entries: [Entry] = []
    private var current: Entry?
    private var text = ""

    static func parse(_ data: Data) -> [Entry] {
        let p = DAVListParser()
        let x = XMLParser(data: data)
        x.shouldProcessNamespaces = true
        x.delegate = p
        _ = x.parse()
        return p.entries
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "response" { current = Entry() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": current?.href = t
        case "getcontentlength": current?.size = Int(t)
        case "response": if let c = current { entries.append(c) }; current = nil
        default: break
        }
        text = ""
    }
}
