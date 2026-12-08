import Foundation
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// Astra Re-Check #1 (Wave 4A): `tell_search_clips` nur aus gesiegelten Transkript-Bytes, Index ohne Schlüssel mit ID-Filter
@Suite("Astra Re-Check #1 · tell-mcp", .serialized)
struct AstraRecheck1Wave4AMCPTests {
    @Test("P1: transcript.json nach der Zugriffsprüfung untergeschoben: tell_search_clips findet den Geheimtext nicht")
    func searchUsesSealedBytes() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        let before = try await MCPClipToolsTests.structured(s, "tell_search_clips", ["query": "Preis"])
        #expect((before["count"] as? Int ?? 0) >= 1, "ohne Tausch findet die Suche das gesiegelte Transkript")
        s.afterClipAccessForTesting = { p in
            let secret = [ClipTranscriptSegment(start: 0.2, end: 2.0, text: "Gehalt Trainer Müller Geheimwort")]
            try? JSONEncoder().encode(secret).write(to: p.transcriptURL, options: .atomic)
        }
        let hits = try await MCPClipToolsTests.structured(s, "tell_search_clips", ["query": "Geheimwort"])
        #expect((hits["count"] as? Int) == 0 && (hits["hits"] as? [Any])?.isEmpty == true, "kein Zitat aus dem untergeschobenen Transkript")
    }

    @Test("P2: Index ohne Schlüssel öffnet mit ID-Filter nur die genannten Journale")
    func indexWithoutKeyKeepsFilter() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-idx-nokey-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keys = InMemoryJournalKey()
        let archive = MeetingArchive(dir: dir, keys: keys)
        for i in 0..<4 {
            var m = SyntheticMeeting.make(profile: .privat)
            m.id = "m-\(i)"
            try MeetingArchive.encoder.encode(m).write(to: archive.legacyURL(m.id))
        }
        keys.revoke()
        let index = MeetingIndex(archive: archive)
        #expect(Set(index.load(only: ["m-1", "m-3"]).map(\.id)) == ["m-1", "m-3"])
        #expect(index.stats.opened == 2, "nur die genannten IDs, nie alle ungeteilten Journale")
        #expect(index.load().count == 4, "ohne Filter weiter wie `loadAll`")
    }
}
