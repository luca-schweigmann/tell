#if os(macOS)
import Darwin
import Foundation
import os
import Testing
import TellMeetings
@testable import TellMCP

// URLSession can stop at Content-Length without observing a reset after the last byte.
private final class LoopbackSocket {
    private let fd: Int32

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var timeout = timeval(tv_sec: 14, tv_usec: 0)
        var on: Int32 = 1
        try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
        try #require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t($0.pointee.sa_len)) }
        }
        try #require(result == 0)
    }

    deinit { close(fd) }

    func write(_ text: String) throws {
        let sent = text.withCString { send(fd, $0, text.utf8.count, 0) }
        try #require(sent == text.utf8.count)
    }

    func finishWriting() throws { try #require(shutdown(fd, SHUT_WR) == 0) }

    func resetOnClose() throws {
        var option = linger(l_onoff: 1, l_linger: 0)
        try #require(setsockopt(fd, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size)) == 0)
    }

    func readToEOF() throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return data }
            if count < 0 && errno == EINTR { continue }
            try #require(count > 0, "recv errno \(errno)")
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

extension LocalAPITests {
    @Test func cancelledListenerResumesStart() async throws {
        let server = try LocalAPIServer(api: LocalAPI())
        server.cancel()
        await #expect(throws: CancellationError.self) { try await server.start() }
    }

    @Test func largeResponseEndsInFIN() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        var meeting = try #require(f.archive.meeting("sample"))
        meeting.segments[0].text = String(repeating: "Ä", count: 128 * 1024)
        try #require(f.archive.save(meeting))
        let token = try f.api.tokens.create([.meetings])
        let path = "/v1/meetings/sample/transcript"
        let expected = try await f.send(path, token)
        try #require(expected.body.count > 128 * 1024)
        let server = try LocalAPIServer(api: f.api)
        let port = try await server.start()
        defer { server.cancel() }
        let client = try LoopbackSocket(port: port)
        try client.write("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        let received = try client.readToEOF()
        #expect(received.count == expected.bytes.count)
        #expect(received.elementsEqual(expected.bytes))
    }

    private struct StalledEnricher: NoteEnricher {
        let name = "stalled"
        let endpoint: URL? = nil
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(20))
                return []
            } onCancel: { cancelled.withLock { $0 = true } }
        }
    }

    @Test func abandonedConnectionsReleaseAllSlots() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        var config = f.config
        let enricher = StalledEnricher()
        config.enricher = enricher
        let api = LocalAPI(home: f.home, archive: f.archive, config: config)
        let server = try LocalAPIServer(api: api)
        let port = try await server.start()
        defer { server.cancel() }
        for _ in 0..<24 {
            let reset = try LoopbackSocket(port: port)
            try reset.resetOnClose()
            try reset.write("GET /")
            let partial = try LoopbackSocket(port: port)
            try partial.write("GET /v1")
            try partial.finishWriting()
            #expect(try partial.readToEOF().isEmpty)
        }

        let token = try api.tokens.create([.meetings, .mcp])
        let body = try JSONSerialization.data(withJSONObject: f.rpc("tell_get_meeting", ["id": "sample"]))
        let rpc = try LoopbackSocket(port: port)
        try rpc.write("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n" +
                      "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n" + String(decoding: body, as: UTF8.self))
        let stalled = try (0..<15).map { _ in try LoopbackSocket(port: port) }
        for client in stalled { try client.write("GET ") }
        for client in stalled { #expect(try client.readToEOF().isEmpty) }

        #expect(try rpc.readToEOF().isEmpty)
        let cancelled = enricher.cancelled.withLock { $0 }
        #expect(cancelled)

        // Hold all 16 slots at once before completing any request.
        let clients = try (0..<16).map { _ in try LoopbackSocket(port: port) }
        for client in clients { try client.write("GET /v1/health HTTP/1.1\r\n") }
        for client in clients { try client.write("Host: 127.0.0.1:\(port)\r\n\r\n") }
        for client in clients { #expect(try client.readToEOF() == HTTPResponse(401).bytes) }
    }
}
#endif
