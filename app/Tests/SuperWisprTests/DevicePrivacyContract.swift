@testable import SuperWispr
import Foundation
import TellCore
import TellMCP
import TellMeetings
import TellSync

/// Gemeinsamer Headless-Test der beiden unabhängigen Pakettargets. Keine Geräte, kein Netz, kein Schlüsselbund.
enum DevicePrivacyContract {
    actor Probe: SyncTransport {
        nonisolated let durableCursor = false
        var calls = 0
        var bytes = 0
        func list(after cursor: String?) -> (items: [BlobMeta], nextCursor: String?) { calls += 1; return ([], nil) }
        func download(_ name: String) -> Data { calls += 1; return Data() }
        func upload(_ name: String, _ data: Data) { calls += 1; bytes += data.count }
        func delete(names: [String]) { calls += 1 }
    }

    static func run(home: URL) async throws -> Bool {
        let policy = AgentPrivacyStore(home: home)
        try policy.update { $0.deviceOnly = true }
        let archive = MeetingArchive(dir: home.appendingPathComponent("data/meetings"), keys: InMemoryJournalKey())
        let index = MeetingIndex(archive: archive)
        let shares = AgentShareStore(url: archive.dir.appendingPathComponent("agent-shares.json"))
        let server = MCPServer(config: .init(includeProtected: true, meetings: { index.load(only: policy.load().excerptMeetings) },
                                            glossary: { .init() }, shares: shares, privacy: { policy.load() }))
        let store = TellSyncStore(dir: home.appendingPathComponent("sync"), device: "test", deviceOnly: { policy.load().deviceOnly })
        try store.enable(key: .random())
        let transport = Probe()
        let text = "Teamrunde am Freitag im Raum Birke."
        var m = SyntheticMeeting.make(profile: .kunde)
        m.title = "Internes Testteam"
        m.segments = Array(m.segments.prefix(2))
        m.segments[0].text = "Vertraulicher Schichtwechsel"
        m.segments[1].text = text
        m.segments[1].t0 = 20.125
        let end = m.endedAt
        m.endedAt = nil
        guard archive.begin(m) else { return false }
        m.endedAt = end
        guard archive.save(m) else { return false }
        let local = SyncSnapshot(meetings: [SyncMeeting(id: m.id, title: m.title, started: m.startedAt.timeIntervalSince1970,
                                                        profile: m.profile, segments: [.init(index: 1, start: 20.125, end: 32, text: text)])])
        let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tell_search","arguments":{}}}"#
        for phase in 0...2 {
            if phase == 1 { try policy.update { try $0.grant(m, m.segments[1]) } }
            if phase == 2 { try AgentPrivacyStore(home: home).update { $0.revokeExcerpts(m.id) } }
            do {
                _ = try await store.sync(local: local, remotes: [("relay", transport)], apply: { _ in })
                return false
            } catch TellSyncStore.Failure.notEnabled {}
            guard await transport.calls == 0, await transport.bytes == 0,
                  let reply = await server.handle(line: request),
                  !reply.contains(m.title), !reply.contains(m.segments[0].text),
                  let obj = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
                  let result = obj["result"] as? [String: Any], result["isError"] as? Bool == false,
                  let data = result["structuredContent"] as? [String: Any],
                  let hits = data["hits"] as? [[String: Any]], hits.count == (phase == 1 ? 1 : 0) else { return false }
            if phase == 1 {
                guard hits[0]["id"] as? String == "meeting/\(m.id)/segment/s02",
                      hits[0]["at_unix"] as? Double == m.startedAt.timeIntervalSince1970 + 20.125,
                      hits[0]["text"] as? String == text else { return false }
            } else if reply.contains(text) { return false }
        }
        return true
    }
}
