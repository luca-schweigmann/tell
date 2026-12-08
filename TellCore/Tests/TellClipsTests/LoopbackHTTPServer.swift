import Foundation
import Network
@testable import TellClips

/// Echter HTTP/1.1-Server auf 127.0.0.1 (Network.framework, zufälliger Port) für End-to-End-Tests: Requests kommen über
/// einen echten Socket, mit echtem `Content-Length`, aus einer echten `URLSession`. Jede Antwort schließt die Verbindung.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    struct Response: Sendable {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        static let dropConnection = Response(status: 0, body: Data())
        static func json(_ status: Int, _ object: [String: Any], headers: [String: String] = [:]) -> Response {
            Response(status: status, body: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(),
                     headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a })
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "tell.loopback-http")
    private let handler: @Sendable (Request) -> Response
    private(set) var port: UInt16 = 0

    init(handler: @escaping @Sendable (Request) -> Response) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.handler = handler
    }

    func start() async throws {
        let ready = AsyncStream<Result<UInt16, Error>> { cont in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: cont.yield(.success(listener.port?.rawValue ?? 0)); cont.finish()
                case .failed(let e): cont.yield(.failure(e)); cont.finish()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        for await r in ready { port = try r.get() }
    }

    func stop() { listener.cancel() }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                self.respond(c, self.handler(req))
            } else if done || error != nil {
                c.cancel()
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    /// Vollständiger Request (Kopf plus `Content-Length` Bytes) oder nil
    static func parse(_ buf: Data) -> Request? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func respond(_ c: NWConnection, _ r: Response) {
        // Status 0: Request angenommen, Verbindung ohne Antwort schließen (verlorene Antwort nach dem Absenden)
        if r.status == 0 { c.cancel(); return }
        var head = "HTTP/1.1 \(r.status) X\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        c.send(content: Data(head.utf8) + r.body, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Echte `URLSession` (wie produktiv, ohne Weiterleitungen) gegen den Loopback-Server: nur Schema, Host und Port werden
/// auf `http://127.0.0.1:<port>` umgeschrieben. Der Uploader selbst baut weiter ausschließlich https-Requests.
struct LoopbackTransport: ClipHTTPTransport {
    let port: UInt16
    let inner = URLSessionClipTransport(configuration: .ephemeral)

    func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
        var r = request
        var c = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        c.scheme = "http"
        c.host = "127.0.0.1"
        c.port = Int(port)
        r.url = c.url
        return try await inner.send(r, body: body)
    }
}
