import Foundation
import Testing
import TellCore

struct DictationStoreReadTests {
    @Test func lastValidEntrySurvivesIncompleteTail() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DictationStore(url: url)
        #expect(store.last() == nil)
        let first = DictationStore.Entry(ts: 1, raw: "eins", text: "Eins", status: "pending")
        let last = DictationStore.Entry(ts: 2, raw: "zwei\n🎉", text: "Grüße!", status: "rescued")
        let a = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        let b = String(decoding: try JSONEncoder().encode(last), as: UTF8.self)
        let separator = DictationStore.Entry(ts: 3, raw: "drei\u{2028}vier", text: "Drei\u{2028}vier", status: "pending")
        let c = String(decoding: try JSONEncoder().encode(separator), as: UTF8.self)
        for (file, expected) in [
            ("", []), ("\n\r\n{", []), (a, [first]), (a + "\n{", [first]),
            (a + "\r\n" + b, [first, last]), (a + "\n{}\n" + b + "\n\n{\n", [first, last]),
            (a + "\n" + b + "\r", [first, last]),
            // Nur LF trennt Einträge. U+2028 steht unmaskiert im diktierten Text.
            (a + "\u{2028}" + b + "\r", []), (a + "\n" + c, [first, separator])
        ] {
            try Data(file.utf8).write(to: url)
            #expect(store.all() == expected)
            #expect(store.last() == expected.last)
        }
        // Absturz mitten im UTF-8-Zeichen
        try (Data((a + "\n{\"raw\":\"").utf8) + [0xC3]).write(to: url)
        #expect(store.all() == [first])
        #expect(store.last() == first)
    }
}
