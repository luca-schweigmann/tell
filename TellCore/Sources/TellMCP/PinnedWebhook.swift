import Foundation
import Network
import Security

/// Use the checked address for the actual connection, keeping the DNS name for TLS and Host.
/// No second DNS lookup, proxies, redirect following or automatic POST replay.
final class PinnedWebhook: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tell.webhook.tls")
    private let connection: NWConnection
    private var continuation: CheckedContinuation<WebhookResponse, Error>?
    private var response = Data()

    private init(address: String, port: UInt16, name: String) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!,
                                  using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    static func hostHeader(_ host: String, port: UInt16) -> String {
        let authority = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return authority + (port == 443 ? "" : ":\(port)")
    }

    static func failure(for state: NWConnection.State, allowed: (@Sendable () -> Bool)?) -> WebhookTransportError? {
        switch state {
        case .waiting, .failed, .cancelled: return .network
        case .ready: return allowed?() == true ? nil : .revoked
        default: return nil
        }
    }

    static func send(_ request: WebhookRequest, address: String) async throws -> WebhookResponse {
        guard let url = URLComponents(url: request.url, resolvingAgainstBaseURL: false), let host = url.host,
              let port = UInt16(exactly: url.port ?? 443), port > 0 else { throw WebhookTransportError.blockedTarget }
        let sender = PinnedWebhook(address: address, port: port, name: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        let path = (url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath) + (url.percentEncodedQuery.map { "?" + $0 } ?? "")
        var headers = request.headers
        headers["Host"] = hostHeader(host, port: port)
        headers["Content-Length"] = String(request.body.count)
        headers["Connection"] = "close"
        let lines = ["POST \(path) HTTP/1.1"] + headers.map { "\($0.key): \($0.value)" }
        let bytes = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + request.body
        return try await withCheckedThrowingContinuation { continuation in
            sender.queue.async { sender.start(bytes, request.stillAllowed, continuation) }
        }
    }

    // Mutable state is confined to queue, including timeout and terminal callbacks.
    private func start(_ bytes: Data, _ allowed: (@Sendable () -> Bool)?, _ callback: CheckedContinuation<WebhookResponse, Error>) {
        continuation = callback
        connection.stateUpdateHandler = { [self] state in
            guard continuation != nil else { return }
            if let error = Self.failure(for: state, allowed: allowed) {
                finish(.failure(error))
            } else if case .ready = state {
                connection.stateUpdateHandler = nil
                connection.send(content: bytes, completion: .contentProcessed { [self] error in
                    if let error { finish(.failure(error)) } else { readStatus() }
                })
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finish(.failure(WebhookTransportError.timeout)) }
    }

    private func readStatus() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [self] data, _, done, error in
            if let data { response.append(data) }
            if let end = response.firstIndex(of: 10) {
                let fields = String(decoding: response[..<end], as: UTF8.self).split(whereSeparator: \.isWhitespace)
                if fields.count >= 2, fields[0].hasPrefix("HTTP/1."), let code = Int(fields[1]) {
                    finish(.success(.init(statusCode: code)))
                    return
                }
            } else if !done, error == nil, response.count < 4096 {
                readStatus()
                return
            }
            finish(.failure(WebhookTransportError.network))
        }
    }

    private func finish(_ result: Result<WebhookResponse, Error>) {
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }
}
