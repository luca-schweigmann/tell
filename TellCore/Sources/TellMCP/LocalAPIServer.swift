#if os(macOS)
import Foundation
import Network
import os

struct HTTPResponse: Sendable {
    let status: Int
    let body: Data

    init(_ status: Int, _ payload: [String: Any]? = nil) {
        self.status = status
        body = payload.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) } ?? Data()
    }

    private var reason: String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Unknown"
        }
    }

    var bytes: Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        if status == 401 { head += "WWW-Authenticate: Bearer\r\n" }
        if status == 405 { head += "Allow: POST\r\n" }
        return Data((head + "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n").utf8) + body
    }
}

struct HTTPRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data

    enum Frame { case incomplete, reject(Int), request(HTTPRequest) }

    static func parse(_ bytes: Data) -> Frame {
        let limit = 8192
        guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
            return bytes.count >= limit ? .reject(431) : .incomplete
        }
        guard end.upperBound <= limit else { return .reject(431) }
        let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].components(separatedBy: " ")
        guard start.count == 3, start[2] == "HTTP/1.1", ["GET", "POST", "PATCH", "DELETE", "OPTIONS"].contains(start[0]),
              start[1].hasPrefix("/"), !start[1].hasPrefix("//"), !start[1].contains("#"),
              start[1].utf8.allSatisfy({ (33...126).contains($0) }) else { return .reject(400) }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard line.utf8.allSatisfy({ (32...126).contains($0) }), let colon = line.firstIndex(of: ":") else { return .reject(400) }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  fields[key] == nil, !["transfer-encoding", "expect", "upgrade", "trailer", "content-encoding"].contains(key)
            else { return .reject(400) }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = fields["content-length"] ?? "0"
        guard let count = Int(length), count >= 0, length == String(count), ["POST", "PATCH"].contains(start[0]) || count == 0 else { return .reject(400) }
        guard count <= 65536 else { return .reject(413) }
        let body = bytes[end.upperBound...]
        guard body.count <= count else { return .reject(400) }
        guard body.count == count else { return .incomplete }
        return .request(HTTPRequest(method: start[0], target: start[1], headers: fields, body: Data(body)))
    }
}

// One outstanding operation per connection. A terminal state can arrive before
// registration, during I/O, or after the framework has delivered its callback.
private final class ConnectionIO: Sendable {
    typealias Chunk = (data: Data, isComplete: Bool)

    private enum State {
        case idle, closed
        case reading(CheckedContinuation<Chunk?, Never>)
        case sending(CheckedContinuation<Void, Never>)
    }

    private let state = OSAllocatedUnfairLock(initialState: State.idle)
    private let connection: NWConnection
    private let slots: DispatchSemaphore

    init(_ connection: NWConnection, slots: DispatchSemaphore) {
        self.slots = slots
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.close()
            default: break
            }
        }
    }

    private func begin(_ operation: State) -> Bool {
        state.withLock {
            guard case .idle = $0 else { return false }
            $0 = operation
            return true
        }
    }

    private func finish(_ chunk: Chunk?) {
        let pending = state.withLock { state in
            let pending = state
            if case .closed = pending { return pending }
            if chunk == nil {
                state = .closed
                slots.signal()
            } else {
                state = .idle
            }
            return pending
        }
        switch pending {
        case .reading(let done): done.resume(returning: chunk)
        case .sending(let done): done.resume()
        case .idle, .closed: break
        }
    }

    func close() { finish(nil) }

    func receive() async -> Chunk? {
        await withCheckedContinuation { done in
            guard begin(.reading(done)) else { done.resume(returning: nil); return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                guard error == nil, let data, !data.isEmpty else { self.close(); return }
                self.finish((data, isComplete))
            }
        }
    }

    func send(_ bytes: Data) async {
        await withCheckedContinuation { done in
            guard begin(.sending(done)) else { done.resume(); return }
            connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in self.close() })
        }
    }
}

final class LocalAPIServer: Sendable {
    static func origin(_ authority: String) -> String { "http://\(authority)" }

    private let listener: NWListener
    private let canStart = OSAllocatedUnfairLock(initialState: true)
    let address: String
    let api: LocalAPI
    private let queue = DispatchQueue(label: "tell.http")
    private let slots = DispatchSemaphore(value: 16)

    init(api: LocalAPI, port: UInt16 = 0, address: String = "127.0.0.1") throws {
        guard let ip = IPv4Address(address), ip.debugDescription == address else { throw URLError(.badURL) }
        let octets = Array(ip.rawValue)
        guard address == "127.0.0.1" || octets[0] == 10 || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 172 && (16...31).contains(octets[1])) else { throw URLError(.badURL) }
        self.api = api
        self.address = address
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: NWEndpoint.Port(rawValue: port) ?? .any)
        listener = try NWListener(using: params)
    }

    func cancel() {
        canStart.withLock { $0 = false }
        listener.cancel()
    }

    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // NWListener can drop cancellation events sent before start(queue:).
                canStart.withLock { available in
                    guard available else { continuation.resume(throwing: CancellationError()); return }
                    available = false
                    startListener(continuation)
                }
            }
        } onCancel: { cancel() }
    }

    private func startListener(_ continuation: CheckedContinuation<UInt16, Error>) {
        listener.stateUpdateHandler = { [listener] state in
            let result: Result<UInt16, Error>
            switch state {
            case .ready:
                result = listener.port.map { .success($0.rawValue) } ?? .failure(URLError(.cannotConnectToHost))
            case .waiting(let error), .failed(let error):
                result = .failure(error)
            case .cancelled:
                result = .failure(CancellationError())
            default: return
            }
            listener.stateUpdateHandler = nil
            if case .failure = result { listener.cancel() }
            continuation.resume(with: result)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, let port = listener.port, slots.wait(timeout: .now()) == .success else { connection.cancel(); return }
            serve(connection, authority: "\(address):\(port.rawValue)")
        }
        listener.start(queue: queue)
    }

    private func serve(_ connection: NWConnection, authority: String) {
        let io = ConnectionIO(connection, slots: slots)
        connection.start(queue: queue)
        let task = Task {
            guard let response = await self.read(io, authority: authority),
                  !Task.isCancelled else { return }
            await io.send(response.bytes)
        }
        let deadline = DispatchWorkItem {
            task.cancel()
            io.close()
            connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + 10, execute: deadline)
        Task {
            await task.value
            deadline.cancel()
            io.close()
            connection.cancel()
        }
    }

    private func read(_ io: ConnectionIO, authority: String) async -> HTTPResponse? {
        var bytes = Data()
        while let chunk = await io.receive(), !Task.isCancelled {
            bytes.append(chunk.data)
            switch HTTPRequest.parse(bytes) {
            case .incomplete: if chunk.isComplete { return nil }
            case .reject(let status): return HTTPResponse(status)
            case .request(let request): return await api.handle(request, authority: authority)
            }
        }
        return nil
    }
}
#endif
