import CryptoKit
import Foundation
@testable import TellSync

// In-Memory-Server für die HTTP-Transporte. `FakeRelay` ist eine zweite, unabhängige Umsetzung von
// `contract/relay-api.md`; `FakeS3` und `FakeDAV` bilden die nötigen Teile von S3 (ListObjectsV2) und WebDAV nach.

func response(_ r: URLRequest, _ status: Int, _ body: Data = Data(), _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
    (body, HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
}

func json(_ r: URLRequest, _ status: Int, _ obj: Any) -> (Data, HTTPURLResponse) {
    response(r, status, try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), ["Content-Type": "application/json"])
}

func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

final class FakeRelay: SyncHTTPClient, @unchecked Sendable {
    struct Blob { var seq: Int; var name: String; var data: Data }
    struct Vault { var tokenHash: String; var blobs: [Blob] = []; var lastSeq = 0 }

    private let lock = NSLock()
    private var vaults: [String: Vault] = [:]
    private(set) var log: [URLRequest] = []
    var quota = 1 << 30
    var offline = false
    var wakeups: [String] = []

    var requests: [URLRequest] { lock.withLock { log } }
    func vault(_ id: String) -> Vault? { lock.withLock { vaults[id] } }
    func storedBytes(_ id: String) -> Int { lock.withLock { vaults[id]?.blobs.reduce(0) { $0 + $1.data.count } ?? 0 } }

    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try lock.withLock { try handle(r) }
    }

    private func handle(_ r: URLRequest) throws -> (Data, HTTPURLResponse) {
        log.append(r)
        if offline { throw URLError(.notConnectedToInternet) }
        let parts = r.url!.path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "vault" else { return json(r, 404, ["error": "not_found"]) }
        guard let auth = r.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer "),
              auth.dropFirst(7).count == 64, auth.dropFirst(7).allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            return json(r, 401, ["error": "unauthorized"])
        }
        let id = parts[2]
        guard id.count == 32, id.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return json(r, 400, ["error": "bad_request"]) }
        let hash = sha256Hex(Data(auth.dropFirst(7).utf8))
        var v = vaults[id] ?? Vault(tokenHash: hash)
        guard v.tokenHash == hash else { return json(r, 403, ["error": "forbidden"]) }
        defer { vaults[id] = v }
        let rest = Array(parts.dropFirst(3))
        let method = r.httpMethod ?? "GET"
        switch (method, rest.count, rest.first) {
        case ("GET", 1, "blobs"):
            let q = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = Int(q.first { $0.name == "after" }?.value ?? "0") ?? 0
            let limit = Int(q.first { $0.name == "limit" }?.value ?? "500") ?? 500
            let newer = v.blobs.filter { $0.seq > after }.sorted { $0.seq < $1.seq }
            let page = Array(newer.prefix(limit))
            let next = page.last.map { String($0.seq) } ?? String(after)
            return json(r, 200, ["items": page.map { ["name": $0.name, "size": $0.data.count, "seq": String($0.seq)] },
                                 "next": next, "more": newer.count > page.count])
        case ("GET", 2, "blobs"):
            guard let b = v.blobs.first(where: { $0.name == rest[1] }) else { return json(r, 404, ["error": "not_found"]) }
            return response(r, 200, b.data)
        case ("PUT", 2, "blobs"):
            let body = r.httpBody ?? Data()
            guard SyncBlobName.isValid(rest[1]) else { return json(r, 400, ["error": "bad_request"]) }
            guard body.count <= 8 << 20 else { return json(r, 413, ["error": "too_large"]) }
            guard body.count >= 48, body.prefix(4) == Data("TSB1".utf8) else { return json(r, 400, ["error": "bad_blob"]) }
            if let old = v.blobs.first(where: { $0.name == rest[1] }) {
                return old.data == body ? json(r, 200, ["seq": String(old.seq)]) : json(r, 409, ["error": "conflict"])
            }
            guard v.blobs.reduce(0, { $0 + $1.data.count }) + body.count <= quota else { return json(r, 507, ["error": "quota_exceeded"]) }
            v.lastSeq += 1
            v.blobs.append(Blob(seq: v.lastSeq, name: rest[1], data: body))
            wakeups.append(#"{"type":"new","seq":"\#(v.lastSeq)"}"#)
            return json(r, 201, ["seq": String(v.lastSeq)])
        case ("DELETE", 1, "blobs"):
            guard let obj = try? JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: [String]],
                  let names = obj["names"], names.count <= 1000 else { return json(r, 400, ["error": "bad_request"]) }
            let before = v.blobs.count
            v.blobs.removeAll { names.contains($0.name) }
            return json(r, 200, ["deleted": before - v.blobs.count])
        case ("GET", 1, "usage"):
            return json(r, 200, ["bytes": v.blobs.reduce(0) { $0 + $1.data.count }, "count": v.blobs.count, "quota": quota,
                                 "seq": String(v.lastSeq)])
        default:
            return json(r, 404, ["error": "not_found"])
        }
    }
}

/// S3 (path-style, ListObjectsV2 mit kleiner Seitengröße für Continuation-Token)
final class FakeS3: SyncHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var objects: [String: Data] = [:]
    private(set) var log: [URLRequest] = []
    let bucket: String
    let pageSize: Int
    init(bucket: String, pageSize: Int = 2) { self.bucket = bucket; self.pageSize = pageSize }

    var requests: [URLRequest] { lock.withLock { log } }
    var keys: [String] { lock.withLock { objects.keys.sorted() } }

    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            log.append(r)
            let body = r.httpBody ?? Data()
            guard let auth = r.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("AWS4-HMAC-SHA256 Credential="),
                  auth.contains("SignedHeaders="), auth.contains("Signature="),
                  r.value(forHTTPHeaderField: "x-amz-content-sha256") == sha256Hex(body),
                  r.value(forHTTPHeaderField: "x-amz-date") != nil else { return response(r, 403) }
            let path = r.url!.path
            guard path.hasPrefix("/\(bucket)") else { return response(r, 404) }
            let key = String(path.dropFirst(bucket.count + 1).drop(while: { $0 == "/" }))
            switch r.httpMethod ?? "GET" {
            case "GET" where key.isEmpty:
                let q = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                guard q.first(where: { $0.name == "list-type" })?.value == "2" else { return response(r, 400) }
                let prefix = q.first { $0.name == "prefix" }?.value ?? ""
                let start = Int(q.first { $0.name == "continuation-token" }?.value ?? "0") ?? 0
                let all = objects.keys.filter { $0.hasPrefix(prefix) }.sorted()
                let page = all.dropFirst(start).prefix(pageSize)
                let truncated = start + page.count < all.count
                var xml = #"<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">"#
                xml += "<Name>\(bucket)</Name><Prefix>\(prefix)</Prefix><KeyCount>\(page.count)</KeyCount><IsTruncated>\(truncated)</IsTruncated>"
                if truncated { xml += "<NextContinuationToken>\(start + page.count)</NextContinuationToken>" }
                for k in page { xml += "<Contents><Key>\(k)</Key><Size>\(objects[k]!.count)</Size><StorageClass>STANDARD</StorageClass></Contents>" }
                xml += "</ListBucketResult>"
                return response(r, 200, Data(xml.utf8))
            case "GET":
                guard let d = objects[key] else { return response(r, 404) }
                return response(r, 200, d)
            case "PUT":
                objects[key] = body
                return response(r, 200)
            case "DELETE":
                objects.removeValue(forKey: key)
                return response(r, 204)
            default:
                return response(r, 405)
            }
        }
    }
}

/// WebDAV (Nextcloud-artig): PROPFIND Depth 1, PUT in fehlenden Ordner → 409, MKCOL legt an
final class FakeDAV: SyncHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var files: [String: Data] = [:]
    private(set) var folderExists = false
    private(set) var log: [URLRequest] = []
    let folderPath: String
    let credentials: String
    init(folderPath: String, user: String, password: String) {
        self.folderPath = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        credentials = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    var requests: [URLRequest] { lock.withLock { log } }
    var names: [String] { lock.withLock { files.keys.sorted() } }

    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            log.append(r)
            guard r.value(forHTTPHeaderField: "Authorization") == credentials else { return response(r, 401) }
            let path = r.url!.path(percentEncoded: true)
            let folder = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let isFolder = trimmed == folder
            let name = isFolder ? nil : String(trimmed.dropFirst(folder.count + 1))
            switch r.httpMethod ?? "GET" {
            case "PROPFIND":
                guard folderExists, isFolder, r.value(forHTTPHeaderField: "Depth") == "1" else { return response(r, 404) }
                var xml = #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">"#
                xml += "<d:response><d:href>\(folderPath)</d:href><d:propstat><d:prop/></d:propstat></d:response>"
                for (n, d) in files.sorted(by: { $0.key < $1.key }) {
                    xml += "<d:response><d:href>\(folderPath)\(n)</d:href><d:propstat><d:prop><d:getcontentlength>\(d.count)</d:getcontentlength></d:prop></d:propstat></d:response>"
                }
                xml += "<d:response><d:href>\(folderPath)fremd.txt</d:href></d:response></d:multistatus>"
                return response(r, 207, Data(xml.utf8))
            case "MKCOL":
                guard isFolder else { return response(r, 409) }
                if folderExists { return response(r, 405) }
                folderExists = true
                return response(r, 201)
            case "PUT":
                guard folderExists else { return response(r, 409) }
                guard let name else { return response(r, 400) }
                files[name] = r.httpBody ?? Data()
                return response(r, 201)
            case "GET":
                guard let name, let d = files[name] else { return response(r, 404) }
                return response(r, 200, d)
            case "DELETE":
                guard let name, files.removeValue(forKey: name) != nil else { return response(r, 404) }
                return response(r, 204)
            default:
                return response(r, 405)
            }
        }
    }
}

/// Einfacher dauerhafter In-Memory-Transport mit Sequenz-Cursor (wie der Relay), für Engine-Tests ohne HTTP
final class MemoryTransport: SyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var blobs: [(seq: Int, name: String, data: Data)] = []
    private var seq = 0
    var pageSize = 3
    var durableCursor: Bool { true }
    var names: [String] { lock.withLock { blobs.map(\.name).sorted() } }

    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        lock.withLock {
            let after = Int(cursor ?? "0") ?? 0
            let newer = blobs.filter { $0.seq > after }
            let page = newer.prefix(pageSize)
            return (page.map { BlobMeta(name: $0.name, size: $0.data.count, cursor: String($0.seq)) },
                    newer.count > page.count ? String(page.last!.seq) : nil)
        }
    }
    func download(_ name: String) async throws -> Data {
        try lock.withLock { guard let b = blobs.first(where: { $0.name == name }) else { throw SyncTransportError.notFound }; return b.data }
    }
    func upload(_ name: String, _ data: Data) async throws {
        lock.withLock {
            guard !blobs.contains(where: { $0.name == name }) else { return }
            seq += 1
            blobs.append((seq, name, data))
        }
    }
    func delete(names: [String]) async throws { lock.withLock { blobs.removeAll { names.contains($0.name) } } }
}
