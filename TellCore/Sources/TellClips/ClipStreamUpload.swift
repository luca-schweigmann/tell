import CryptoKit
import Foundation
import TellCore

// MARK: - Streaming-Upload v1 (contract/clips-streaming.md, D-019 E5)
//
// Lädt die eigene Exportdatei einer Freigabe in Stücken hoch: `POST /api/clips/stream/init`, je Stück
// `PUT /api/clips/stream/<id>/chunk/<seq>`, dann `finalize` (mit Titel, Kapiteln und Transkript) und das Vorschaubild.
// Jedes Stück wird einzeln aus der Datei gelesen und nach dem Senden freigegeben: auch ein 500-MB-Clip belegt auf einem
// 8-GB-Mac nur ein Stück (Standard 2 MiB) im Speicher. Geteilt wird der Export, also genau der Ausschnitt nach dem Trim.
//
// Reihenfolge der Sperren wie beim Direkt-Upload: Profil und Inhaltssiegel frisch von der Platte prüfen, bevor irgendein
// Request entsteht (POINT, Kunde, fehlendes oder kaputtes Siegel: kein Byte geht raus). Vor jedem einzelnen Sendeversuch
// (init, jedes Stück, jede Wiederholung, finalize, Vorschaubild, Direkt-Upload) laufen Profil, Siegel und Sperrmarke noch
// einmal gegen die Platte: wird der Clip währenddessen POINT oder Kunde, geht kein weiteres Byte raus und eine schon
// angelegte Sitzung wird per `DELETE` zurückgebaut. Dieselbe Prüfung läuft nach dem letzten Request noch einmal, bevor
// `.live` gespeichert wird. `init` trägt nur Profil, Format und Größe und einen festen
// `Idempotency-Key`; Titel und Transkript gehen erst nach gespeicherter `link.json` raus. Die Stücke ergeben zusammen genau
// die gesiegelten Export-Bytes (SHA-256 läuft beim Lesen mit, je Stück gemerkt): ein nachgefordertes Stück muss beim
// Nachsenden denselben Hash haben, sonst wird nicht abgeschlossen und zurückgebaut.
// Ein Worker ohne Streaming (`init` antwortet 404 oder 405) bekommt den bisherigen Direkt-Upload (`PUT /upload/<id>`).

/// Stückgröße und Wiederholungen. Der Worker nimmt höchstens 8 MiB je Stück; Netzfehler, 429 und 5xx werden mit
/// demselben Stück und derselben Nummer wiederholt.
public struct ClipStreamTuning: Sendable, Equatable {
    public static let maxChunkBytes = 8 << 20
    public static let standard = ClipStreamTuning(chunkBytes: 2 << 20, maxAttempts: 4, retryBase: 0.5)
    /// längste Pause, die ein `Retry-After` erzwingen darf; mehr (Tageskontingent) endet sofort als Fehler
    public static let maxRetryAfter: Double = 30

    public let chunkBytes: Int
    public let maxAttempts: Int
    /// Sekunden vor dem 2. Versuch, danach verdoppelt
    public let retryBase: Double

    public init(chunkBytes: Int, maxAttempts: Int, retryBase: Double) {
        self.chunkBytes = min(Self.maxChunkBytes, max(16 << 10, chunkBytes))
        self.maxAttempts = min(8, max(1, maxAttempts))
        self.retryBase = min(10, max(0, retryBase))
    }
}

// MARK: Requests

extension ClipWorkerRequests {
    static let streamBase = "/api/clips/stream"

    /// `POST /api/clips/stream/init` mit dem Upload-Token des Betreibers. Wie alle Upload-Requests nur mit Permit.
    /// `idempotencyKey` bleibt für alle Versuche desselben Uploads gleich.
    public static func streamInit(permit: ClipUploadPermit, config: ClipWorkerConfig, idempotencyKey: String) -> URLRequest? {
        guard !permit.profile.capabilities.networkAllowlist.isEmpty, permit.host == config.host else { return nil }
        var r = request(config: config, path: "\(streamBase)/init", method: "POST", bearer: config.token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        r.setValue(permit.profile.rawValue, forHTTPHeaderField: "X-Tell-Privacy")
        return r
    }

    /// Ein Stück der Datei, mit dem Upload-Token des Clips aus `init`
    public func streamChunk(_ seq: Int, uploadToken: String) -> URLRequest {
        streamPart("chunk/\(seq)", method: "PUT", contentType: "application/octet-stream", uploadToken: uploadToken)
    }

    public func streamFinalize(uploadToken: String) -> URLRequest {
        streamPart("finalize", method: "POST", contentType: "application/json", uploadToken: uploadToken)
    }

    public func streamPoster(uploadToken: String) -> URLRequest {
        streamPart("poster", method: "PUT", contentType: "image/jpeg", uploadToken: uploadToken)
    }

    private func streamPart(_ suffix: String, method: String, contentType: String, uploadToken: String) -> URLRequest {
        var r = Self.request(config: config, path: "\(Self.streamBase)/\(remoteID)/\(suffix)", method: method, bearer: uploadToken)
        r.setValue(contentType, forHTTPHeaderField: "Content-Type")
        r.setValue(permit.profile.rawValue, forHTTPHeaderField: "X-Tell-Privacy")
        return r
    }

    static func request(config: ClipWorkerConfig, path: String, method: String, bearer: String) -> URLRequest {
        var c = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        c.path = path
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        r.httpMethod = method
        r.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        r.httpShouldHandleCookies = false
        return r
    }
}

// MARK: Stückweises Lesen

/// Liest genau ein Stück der Datei auf einmal (nie die ganze Datei). `peakBytes` = größtes gelesenes Stück (Tests).
final class ClipFileChunks: @unchecked Sendable {
    let size: Int
    let chunk: Int
    var count: Int { size == 0 ? 0 : (size + chunk - 1) / chunk }
    private(set) var peakBytes = 0
    private let handle: FileHandle

    init(url: URL, size: Int, chunk: Int) throws {
        handle = try FileHandle(forReadingFrom: url)
        self.size = size
        self.chunk = chunk
    }

    deinit { try? handle.close() }

    func read(_ seq: Int) throws -> Data {
        let offset = seq * chunk
        let want = min(chunk, size - offset)
        guard seq >= 0, want > 0 else { throw ClipShareError.exportMismatch }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: want), data.count == want else { throw ClipShareError.exportMismatch }
        peakBytes = max(peakBytes, data.count)
        return data
    }
}

// MARK: Uploader

extension ClipUploader {
    /// Antwort von `init`
    struct StreamSession {
        var id: String
        var uploadToken: String
        var maxChunkBytes: Int
        var maxChunks: Int
        var maxClipBytes: Int
    }

    /// Wie `upload`, aber in Stücken mit Fortschritt (0 bis 1), Wiederholung je Stück und Abbruch über `Task.cancel`.
    /// Abbruch oder Fehler nach `init`: der Clip wird per `DELETE` zurückgebaut, sonst bleibt die ID `pending`.
    public func uploadStreamed(_ package: ClipPackage, export: ClipExporter.Result, store: ClipStore,
                               onStep: @escaping @Sendable (Step) -> Void = { _ in },
                               onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ClipShareLink {
        try await ClipOperationLane.shared.run(Self.laneKey(package), cancellable: true) {
            try await self.streamNow(package, export: export, store: store, onStep: onStep, onProgress: onProgress)
        }
    }

    private func streamNow(_ package: ClipPackage, export: ClipExporter.Result, store: ClipStore,
                           onStep: @escaping @Sendable (Step) -> Void, onProgress: @Sendable (Double) -> Void) async throws -> ClipShareLink {
        let ownsFile = ClipExporter.isShareFile(export.url, of: package)
        defer { if ownsFile { export.discard() } }
        // 1. Profil und Inhaltssiegel frisch von der Platte, vor Konfiguration, Dateien und jedem URLRequest
        let policy = try Self.checkedPolicy(package, store: store)
        guard let config else { throw ClipShareError.notConfigured }
        guard let permit = policy.uploadPermit(to: config.baseURL),
              let initRequest = ClipWorkerRequests.streamInit(permit: permit, config: config, idempotencyKey: UUID().uuidString.lowercased())
        else { throw ClipShareError.insecureWorker }
        // vor jedem Sendeversuch: Profil, Siegel und Sperrmarke frisch von der Platte (ohne das Video erneut zu hashen)
        let recheck: @Sendable () throws -> Void = { _ = try Self.checkedPolicy(package, store: store, files: []) }

        // 2. Lokal vorbereiten
        guard ownsFile else { throw ClipShareError.exportMismatch }
        let size = (try? FileManager.default.attributesOfItem(atPath: export.url.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw ClipShareError.missingFile(export.url.lastPathComponent) }
        guard let want = export.sha256, ClipProfileSeal.sha256(of: export.url) == want else { throw ClipShareError.exportMismatch }
        afterPolicyCheckForTesting?()
        let shared = package.manifest.trimmedForShare()
        let meta = ClipWorkerMeta.make(shared: shared, original: package.manifest.trim, segments: try Self.sealedSegments(package), lang: lang)
        let poster = await Self.posterJPEG(from: export.url)

        let previous = try store.readLink(for: package)
        if let previous, !previous.workerHost.isEmpty, previous.workerHost != config.authority {
            throw ClipShareError.otherWorker(previous.workerHost)
        }
        try Task.checkCancellation()

        // 3. init: nur Profil, Format und Bildgröße (kein Titel, bevor die ID gespeichert ist)
        let initBody = try JSONSerialization.data(withJSONObject: [
            "privacy": permit.profile.rawValue, "contentType": "video/mp4", "width": shared.pixelWidth, "height": shared.pixelHeight,
        ], options: [.sortedKeys])
        // `init` legt beim Worker eine Sitzung an: nur wiederholen, wenn sicher keine entstanden ist (siehe `sendRetrying`)
        let (initData, initResponse) = try await sendRetrying(initRequest, body: .data(initBody), accept: [404, 405],
                                                              idempotent: false, recheck: recheck)
        if initResponse.statusCode == 404 || initResponse.statusCode == 405 {
            // Worker ohne Streaming: bisheriger Direkt-Upload (Datei per URLSession, ebenfalls nie ganz im Speicher)
            let link = try await uploadNow(package, export: export, store: store, onStep: onStep)
            onProgress(1)
            return link
        }
        guard let session = Self.streamSession(initData) else { throw ClipShareError.badResponse }
        guard let requests = ClipWorkerRequests(permit: permit, config: config, remoteID: session.id) else {
            throw ClipShareError.insecureWorker
        }
        let pending = ClipShareLink(remoteID: session.id, workerHost: config.authority, state: .pending, sharedTrim: package.manifest.trim)

        // Ein alter Link (live oder pending) auf diesem Worker wird erst widerrufen, dann ersetzt: nie eine ID ohne Datei
        if let previous, ClipRemoteID.isValid(previous.remoteID) {
            do { _ = try await send(ClipWorkerRequests.revoke(config: config, remoteID: previous.remoteID), body: .none) } catch {
                await rollBackUncancelled(requests, pending: pending, package: package, store: store, keepOnFailure: false)
                throw ClipShareError.from(error)
            }
            // der alte Link ist offline: nie wieder als aktiv anzeigen, auch wenn das Folgende scheitert
            store.removeLink(for: package)
        }
        do { try store.saveLink(pending, for: package) } catch {
            await rollBackUncancelled(requests, pending: pending, package: package, store: store, keepOnFailure: false)
            throw ClipShareError.linkNotSaved(Self.reason(error))
        }

        // 4. Stücke, Abschluss, Vorschaubild
        var link = pending
        do {
            let chunks = try Self.chunking(size: size, session: session, preferred: tuning.chunkBytes, url: export.url)
            onStep(.video)
            onProgress(0)
            var hasher = SHA256()
            var chunkHashes: [Data] = []
            chunkHashes.reserveCapacity(chunks.count)
            var sent = 0
            for seq in 0..<chunks.count {
                try Task.checkCancellation()
                let data = try chunks.read(seq)
                hasher.update(data: data)
                chunkHashes.append(Data(SHA256.hash(data: data)))
                _ = try await sendRetrying(requests.streamChunk(seq, uploadToken: session.uploadToken), body: .data(data), recheck: recheck)
                sent += data.count
                onProgress(Double(sent) / Double(size) * 0.95)
            }
            // Hochgeladen ist genau, was gesiegelt exportiert wurde: sonst kein Abschluss
            guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == want else { throw ClipShareError.exportMismatch }
            onStep(.meta)
            let finalizeBody = try Self.finalizeBody(meta: meta, chunks: chunks.count, bytes: size, shared: shared)
            let body = try await finalize(requests, session: session, chunks: chunks, hashes: chunkHashes, body: finalizeBody,
                                          recheck: recheck)
            link.url = Self.clipURL(from: body, host: config.host) ?? Self.fallbackURL(config: config, id: session.id)
            if let poster {
                onStep(.poster)
                _ = try await sendRetrying(requests.streamPoster(uploadToken: session.uploadToken), body: .data(poster), recheck: recheck)
            }
            try Task.checkCancellation()
            // während des letzten Requests (finalize oder Vorschaubild) POINT/Kunde geworden oder Siegel kaputt:
            // zurückbauen, nie `.live` speichern
            try recheck()
        } catch {
            await rollBackUncancelled(requests, pending: link, package: package, store: store)
            throw error is CancellationError ? error : ClipShareError.from(error)
        }
        var live = link
        live.state = .live
        do { try store.saveLink(live, for: package) } catch {
            await rollBackUncancelled(requests, pending: link, package: package, store: store)
            throw ClipShareError.linkNotSaved(Self.reason(error))
        }
        onProgress(1)
        return live
    }

    /// Rückbau vor gespeicherter `link.json`: ohne Erfolg bleibt nichts zu merken (die neue Sitzung hat noch keine Daten)
    func rollBackUncancelled(_ requests: ClipWorkerRequests, pending: ClipShareLink, package: ClipPackage, store: ClipStore,
                             keepOnFailure: Bool) async {
        if keepOnFailure {
            await rollBackUncancelled(requests, pending: pending, package: package, store: store)
            return
        }
        _ = await Task { try? await self.send(requests.revoke(), body: .none) }.value
    }

    /// `finalize`; meldet der Worker fehlende Stücke, werden genau diese nachgesendet (höchstens zweimal). Jedes nachgesendete
    /// Stück muss denselben SHA-256 haben wie beim ersten Durchlauf (`hashes`), sonst `exportMismatch` (Aufrufer baut zurück).
    private func finalize(_ requests: ClipWorkerRequests, session: StreamSession, chunks: ClipFileChunks, hashes: [Data], body: Data,
                          recheck: @escaping @Sendable () throws -> Void) async throws -> Data {
        for _ in 0..<3 {
            let (data, response) = try await sendRetrying(requests.streamFinalize(uploadToken: session.uploadToken), body: .data(body),
                                                          accept: [409], recheck: recheck)
            guard response.statusCode == 409 else { return data }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard obj?["error"] as? String == "missing_chunks", let missing = obj?["missing"] as? [Int], !missing.isEmpty,
                  missing.allSatisfy({ (0..<chunks.count).contains($0) }) else {
                throw ClipShareError.badRequest(obj?["error"] as? String ?? "409")
            }
            for seq in missing {
                try Task.checkCancellation()
                let data = try chunks.read(seq)
                guard seq < hashes.count, Data(SHA256.hash(data: data)) == hashes[seq] else { throw ClipShareError.exportMismatch }
                _ = try await sendRetrying(requests.streamChunk(seq, uploadToken: session.uploadToken), body: .data(data), recheck: recheck)
            }
        }
        throw ClipShareError.badRequest("missing_chunks")
    }

    /// Stückgröße so wählen, dass die Grenzen des Workers passen; zu groß: `tooLarge`, bevor ein Stück gesendet wird
    static func chunking(size: Int, session: StreamSession, preferred: Int, url: URL) throws -> ClipFileChunks {
        guard size <= session.maxClipBytes else { throw ClipShareError.tooLarge }
        var chunk = min(preferred, session.maxChunkBytes)
        if (size + chunk - 1) / chunk > session.maxChunks { chunk = (size + session.maxChunks - 1) / session.maxChunks }
        guard chunk <= session.maxChunkBytes, chunk > 0 else { throw ClipShareError.tooLarge }
        return try ClipFileChunks(url: url, size: size, chunk: chunk)
    }

    static func streamSession(_ body: Data) -> StreamSession? {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], o["ok"] as? Bool == true,
              let id = o["id"] as? String, ClipRemoteID.isValid(id),
              let token = o["uploadToken"] as? String, !token.isEmpty, token.count <= 256,
              token.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline }) else { return nil }
        let limits = o["limits"] as? [String: Any] ?? [:]
        func limit(_ key: String, _ fallback: Int) -> Int { (limits[key] as? Int).map { max(1, $0) } ?? fallback }
        return StreamSession(id: id, uploadToken: token, maxChunkBytes: min(ClipStreamTuning.maxChunkBytes, limit("maxChunkBytes", 8 << 20)),
                             maxChunks: limit("maxChunks", 900), maxClipBytes: limit("maxClipBytes", 1 << 30))
    }

    /// `finalize`-Body: Pflichtfelder plus Titel, Kapitel und Transkript des Ausschnitts (Zeiten ab Ausschnitt-Beginn)
    static func finalizeBody(meta: ClipWorkerMeta, chunks: Int, bytes: Int, shared: ClipManifest) throws -> Data {
        // Platz für die Pflichtfelder lassen: zusammen höchstens 512 KiB wie `meta.json`
        let metaData = try meta.encoded(limit: ClipWorkerMeta.maxBytes - 1024)
        guard var o = (try JSONSerialization.jsonObject(with: metaData)) as? [String: Any] else { throw ClipShareError.badResponse }
        o["chunks"] = chunks
        o["bytes"] = bytes
        o["duration"] = (shared.duration * 10).rounded() / 10
        o["recorded"] = shared.createdAt.formatted(.iso8601)
        o["width"] = shared.pixelWidth
        o["height"] = shared.pixelHeight
        return try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Senden mit Wiederholung bei Netzfehler, 429 und 5xx (gleicher Request, gleiche Bytes). `accept`: Status, die der
    /// Aufrufer selbst auswertet. Ein `Retry-After` über 30 s (Tageskontingent) endet sofort als Fehler.
    /// `recheck` läuft vor jedem einzelnen Versuch (auch jeder Wiederholung); wirft es, geht dieser Versuch nicht raus.
    /// `idempotent: false` (nur `init`): wiederholt wird nur, wenn sicher nichts beim Worker ankam (keine Verbindung,
    /// Name nicht auflösbar, TLS gescheitert) oder er ausdrücklich ablehnt (429, 503). Ging die Antwort nach dem Absenden
    /// verloren, endet der Upload ehrlich mit dem Netzfehler statt eine zweite Sitzung anzulegen; eine dabei womöglich
    /// angelegte leere Sitzung läuft beim Worker mit dem Upload-Fenster ab.
    func sendRetrying(_ request: URLRequest, body: ClipHTTPBody, accept: Set<Int> = [], idempotent: Bool = true,
                      recheck: (@Sendable () throws -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            try recheck?()
            let result: (Data, HTTPURLResponse)
            do {
                result = try await transport.send(request, body: body)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                let retryable = idempotent ? Self.isTransient(error) : Self.isNotSent(error)
                guard attempt < tuning.maxAttempts, retryable else { throw ClipShareError.from(error) }
                try await Task.sleep(for: .seconds(tuning.retryBase * pow(2, Double(attempt - 1))))
                continue
            }
            let (data, response) = result
            let status = response.statusCode
            if accept.contains(status) { return result }
            let retryStatus = idempotent ? status == 429 || (500..<600).contains(status) : status == 429 || status == 503
            if retryStatus, attempt < tuning.maxAttempts {
                let after = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                if let after, after > ClipStreamTuning.maxRetryAfter {
                    throw ClipShareError.from(status: status, body: data) ?? .badResponse
                }
                try await Task.sleep(for: .seconds(after ?? tuning.retryBase * pow(2, Double(attempt - 1))))
                continue
            }
            if let e = ClipShareError.from(status: status, body: data) { throw e }
            return result
        }
    }

    /// Fehler, bei denen der Request den Worker sicher nicht erreicht hat
    static func isNotSent(_ error: Error) -> Bool {
        guard let u = error as? URLError else { return false }
        switch u.code {
        case .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost, .secureConnectionFailed: return true
        default: return false
        }
    }

    static func isTransient(_ error: Error) -> Bool {
        guard let u = error as? URLError else { return false }
        switch u.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost,
             .resourceUnavailable, .secureConnectionFailed:
            return true
        default: return false
        }
    }
}
