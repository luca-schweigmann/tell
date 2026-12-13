import Foundation
import TellCore
import XCTest

final class DictationStorePruneTests: XCTestCase {
    func testDurableAppendAndBackgroundTrimPreserveLastLinesAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dictations.jsonl")
        let store = DictationStore(url: url)
        for i in 0..<465 {
            store.append(.init(ts: Double(i), raw: "Zeile\n\(i)", text: "Grüße \(i)", status: "pending"))
            if i == 0 {
                // Kein all()/Queue-Drain vor dem erneuten Öffnen der Datei.
                let first = try JSONDecoder().decode(DictationStore.Entry.self, from: Data(contentsOf: url))
                XCTAssertEqual(first.text, "Grüße 0")
            }
        }
        let kept = DictationStore(url: url).all()
        XCTAssertTrue((200...220).contains(kept.count))
        XCTAssertEqual(kept.map(\.ts), ((465 - kept.count)..<465).map(Double.init))
        XCTAssertEqual(kept.last?.raw, "Zeile\n464")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
    }

    func testPruneKeepsUnknownFieldsAndConcurrentAppends() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dictations.jsonl")
        let line = #"{"ts":0,"raw":"a","text":"b","status":"pending","extra":true}"# + "\n"
        try Data(String(repeating: line, count: 220).utf8).write(to: url)
        let store = DictationStore(url: url)
        DispatchQueue.concurrentPerform(iterations: 80) { i in
            store.append(.init(ts: Double(i + 1), raw: "", text: "t", status: "pending"))
        }
        let kept = store.all()
        XCTAssertEqual(Set(kept.map(\.ts)), Set((0...80).map(Double.init)))
        XCTAssertTrue((200...220).contains(kept.count))
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix(line))
    }
}
