import Foundation
import Testing
@testable import TellCore

private func waveE1CoreTempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellcore-e1-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private func writeU32LE(_ v: UInt32, into d: inout Data) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
}

private func writeU16LE(_ v: UInt16, into d: inout Data) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
}

@Suite("Wave E1 · WavReader Bounds & TellDatabase Bulk-Load / Index")
struct WaveE1WavAndDatabaseTests {
    @Test("WavReader: korrupte/abgeschnittene WAVs werfen WavError.invalid statt Crash")
    func corruptWavsThrowInvalidWithoutCrashing() throws {
        let dir = waveE1CoreTempDir("wav"); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func writeAndExpectInvalid(_ name: String, _ bytes: Data) throws {
            let url = dir.appendingPathComponent(name)
            try bytes.write(to: url)
            #expect(throws: WavReader.WavError.self, "\(name)") {
                _ = try WavReader.read(url.path)
            }
        }

        // 1. Zu kurz / kein RIFF / kein WAVE
        try writeAndExpectInvalid("empty.wav", Data())
        try writeAndExpectInvalid("short.wav", Data("RIFF1234".utf8))
        try writeAndExpectInvalid("not-wave.wav", Data("RIFF\u{24}\0\0\0AVI ".utf8))

        // 2. Kurzer fmt-Chunk (size = 8 < 16)
        var shortFmt = Data("RIFF".utf8); writeU32LE(28, into: &shortFmt)
        shortFmt.append(contentsOf: "WAVE".utf8)
        shortFmt.append(contentsOf: "fmt ".utf8); writeU32LE(8, into: &shortFmt)
        shortFmt.append(Data(count: 8))
        shortFmt.append(contentsOf: "data".utf8); writeU32LE(4, into: &shortFmt)
        shortFmt.append(Data(count: 4))
        try writeAndExpectInvalid("short-fmt.wav", shortFmt)

        // 3. Abgeschnittener fmt-Chunk (behauptet size = 16, aber nur 10 Bytes vorhanden)
        var truncFmt = Data("RIFF".utf8); writeU32LE(20, into: &truncFmt)
        truncFmt.append(contentsOf: "WAVE".utf8)
        truncFmt.append(contentsOf: "fmt ".utf8); writeU32LE(16, into: &truncFmt)
        truncFmt.append(Data(count: 10))
        try writeAndExpectInvalid("trunc-fmt.wav", truncFmt)

        // 4. Riesige u32-Chunk-Größe (0xFFFF_FFFF): kein Integer-Overflow, kein OOB
        var hugeChunk = Data("RIFF".utf8); writeU32LE(100, into: &hugeChunk)
        hugeChunk.append(contentsOf: "WAVE".utf8)
        hugeChunk.append(contentsOf: "JUNK".utf8); writeU32LE(0xFFFF_FFFF, into: &hugeChunk)
        hugeChunk.append(Data(count: 16))
        try writeAndExpectInvalid("huge-size.wav", hugeChunk)

        // 5. data-Chunk abgeschnitten (size > verbleibende Bytes)
        var truncData = WavWriter.data(samples: [100, -200, 300, -400])
        truncData.removeLast(3)
        try writeAndExpectInvalid("trunc-data.wav", truncData)

        // 6. Ungerade Bytezahl im data-Chunk (size = 5)
        var oddData = Data("RIFF".utf8); writeU32LE(41, into: &oddData)
        oddData.append(contentsOf: "WAVE".utf8)
        oddData.append(contentsOf: "fmt ".utf8); writeU32LE(16, into: &oddData)
        writeU16LE(1, into: &oddData); writeU16LE(1, into: &oddData)
        writeU32LE(16_000, into: &oddData); writeU32LE(32_000, into: &oddData)
        writeU16LE(2, into: &oddData); writeU16LE(16, into: &oddData)
        oddData.append(contentsOf: "data".utf8); writeU32LE(5, into: &oddData)
        oddData.append(Data([1, 2, 3, 4, 5]))
        try writeAndExpectInvalid("odd-data.wav", oddData)

        // 7. Gültiges WAV mit ungeradem JUNK-Chunk (3 Bytes + 1 Pad-Byte) vor data liest verlustfrei
        let expectedSamples: [Int16] = [0, 1234, -5678, Int16.max, Int16.min]
        var validWithJunk = Data("RIFF".utf8); writeU32LE(0, into: &validWithJunk)
        validWithJunk.append(contentsOf: "WAVE".utf8)
        validWithJunk.append(contentsOf: "JUNK".utf8); writeU32LE(3, into: &validWithJunk)
        validWithJunk.append(Data([0xAA, 0xBB, 0xCC, 0x00])) // 3 Bytes + 1 RIFF-Pad-Byte
        validWithJunk.append(contentsOf: "fmt ".utf8); writeU32LE(16, into: &validWithJunk)
        writeU16LE(1, into: &validWithJunk); writeU16LE(1, into: &validWithJunk)
        writeU32LE(16_000, into: &validWithJunk); writeU32LE(32_000, into: &validWithJunk)
        writeU16LE(2, into: &validWithJunk); writeU16LE(16, into: &validWithJunk)
        validWithJunk.append(contentsOf: "data".utf8); writeU32LE(UInt32(expectedSamples.count * 2), into: &validWithJunk)
        for s in expectedSamples { writeU16LE(UInt16(bitPattern: s), into: &validWithJunk) }
        let okURL = dir.appendingPathComponent("valid-junk.wav")
        try validWithJunk.write(to: okURL)
        let audio = try WavReader.read(okURL.path)
        #expect(audio.sampleRate == 16_000 && audio.channels == 1 && audio.samples == expectedSamples)
    }

    @Test("TellDatabase: item_notes_item Index (neu & bestehende DB), meetings() Bulk-Parität & setSegments Statement-Reuse")
    func databaseIndexBulkMeetingsAndSegmentReuse() throws {
        let dir = waveE1CoreTempDir("db"); defer { try? FileManager.default.removeItem(at: dir) }

        for kind in [TellDatabase.Kind.standard, .protected] {
            let db = try TellDatabase.open(kind, in: dir)
            let indexes = try db.query(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'item_notes'",
                []
            ) { TellDatabase.col($0, 0) ?? "" }
            #expect(indexes.contains("item_notes_item"), "\(kind.rawValue) fehlt item_notes_item")

            // Idempotente Migration auf bestehender DB: Index entfernen, DB neu öffnen -> Index wieder da
            try db.exec("DROP INDEX item_notes_item;")
            let reopened = try TellDatabase.open(kind, in: dir)
            let afterReopen = try reopened.query(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'item_notes'",
                []
            ) { TellDatabase.col($0, 0) ?? "" }
            #expect(afterReopen.contains("item_notes_item"), "\(kind.rawValue) Index nicht nachgezogen")
        }

        // Bulk-Load Parität von meetings() gegenüber einzelnem meeting(id) + fremde Item-Arten
        let db = try TellDatabase.open(.standard, in: dir)
        try db.upsert(.init(id: "doc-1", kind: "document", created: 10, updated: 99, profile: "privat", title: "Doc", body: "Inhalt"))
        try db.upsertNote(id: "doc-1/n0", itemID: "doc-1", text: "Dokument-Notiz", updated: 99)

        let m1 = TellDatabase.MeetingRecord(
            id: "m-1", title: "Kickoff", started: 100, profile: "privat", meta: "{\"k\":1}",
            segments: (0..<120).map { i in
                TellDatabase.Segment(index: i, start: Double(i), end: Double(i) + 0.8,
                                     speaker: i % 2 == 0 ? "Du" : nil, text: "Segment \(i)")
            },
            notes: [.init(id: "b", text: "Zweite Notiz"), .init(id: "a", text: "Erste Notiz")]
        )
        let m2 = TellDatabase.MeetingRecord(
            id: "m-2", title: "Ohne Segmente", started: 200, profile: "privat", meta: nil,
            segments: [], notes: []
        )
        let m3 = TellDatabase.MeetingRecord(
            id: "m-3", title: "Review", started: 300, profile: "genai", meta: nil,
            segments: [.init(index: 0, start: 0, end: 2.5, speaker: "Gegenüber", text: "Alles passt")],
            notes: [.init(id: "n1", text: "Freigabe erteilt")]
        )
        #expect(try db.saveMeeting(m1, updated: 110))
        #expect(try db.saveMeeting(m2, updated: 350))
        #expect(try db.saveMeeting(m3, updated: 220))

        let bulk = try db.meetings()
        // Reihenfolge: updated DESC (m2: 350, m3: 220, m1: 110)
        #expect(bulk.map(\.id) == ["m-2", "m-3", "m-1"])
        for rec in bulk {
            #expect(try db.meeting(rec.id) == rec)
        }
        #expect(bulk[2] == m1 && bulk[0] == m2 && bulk[1] == m3)

        // setSegments Statement-Reuse: ersetzen mit anderer Länge, dann leeren
        let shorter = (0..<15).map { i in
            TellDatabase.Segment(index: i, start: Double(i) * 0.5, end: Double(i) * 0.5 + 0.4,
                                 speaker: i == 0 ? nil : "Sprecher", text: "Neu \(i)")
        }
        try db.setSegments(shorter, for: "m-1")
        #expect(try db.segments(for: "m-1") == shorter)
        try db.setSegments([], for: "m-1")
        #expect(try db.segments(for: "m-1").isEmpty)
    }
}
