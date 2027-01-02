import Foundation
import Testing
@testable import TellCore
@testable import TellSync

/// `contract/sync-merge-vectors.json`: Einträge in jeder genannten Reihenfolge einmischen, am Ende steht überall derselbe Stand.
/// Rust liest dieselbe Datei in `tell-android-ffi/src/sync/merge.rs` und `tell-desktop/src/sync.rs`.
@Suite("contract/: Sync-Zusammenführung wie in Rust")
struct SyncMergeContractTests {
    /// Vektor → `SyncRecord`: `payload` steht im Vertrag lesbar (Objekt oder Glossar-Text), auf dem Draht als Base64.
    private func record(_ v: [String: Any]) throws -> SyncRecord {
        var wire = v
        switch v["payload"] {
        case let text as String: wire["payload"] = Data(text.utf8).base64EncodedString()
        case let object as [String: Any]: wire["payload"] = try JSONSerialization.data(withJSONObject: object).base64EncodedString()
        default: wire["payload"] = nil
        }
        return try JSONDecoder().decode(SyncRecord.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    /// Nutzlast als Wert vergleichen, nicht als Bytes (Feldreihenfolge und Schrägstrich-Maskierung sind frei)
    private func payload(_ r: SyncRecord) -> NSObject? {
        guard let p = r.payload else { return nil }
        return (try? JSONSerialization.jsonObject(with: p)) as? NSDictionary ?? String(decoding: p, as: UTF8.self) as NSString
    }

    @Test func everyOrderConverges() throws {
        let url = contractDir.appendingPathComponent("sync-merge-vectors.json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(root["format"] as? String == "tell-sync-merge-vectors" && root["version"] as? Int == 1)
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for c in cases {
            let name = try #require(c["name"] as? String)
            let records = try #require(c["records"] as? [[String: Any]])
            let expected = try (c["expected"] as? [String: Any]).map(record)
            for order in try #require(c["orders"] as? [[Int]]) {
                var replica = SyncReplica(device: "Prüfer#9")
                for i in order {
                    // Ein unbekanntes Profil scheitert schon beim Lesen: Auch das ist „kommt nie herein“.
                    if let r = try? record(records[i]) { replica.merge([r]) }
                }
                let got = Array(replica.records.values)
                guard let expected else {
                    #expect(got.isEmpty, "\(name) \(order)")
                    continue
                }
                let r = try #require(got.first, "\(name) \(order)")
                #expect(got.count == 1 && r.key == expected.key && r.version == expected.version && r.op == expected.op, "\(name) \(order)")
                #expect(payload(r) == payload(expected) && r.profile == expected.profile, "\(name) \(order)")
                #expect(r.at == expected.at && r.base == expected.base && (r.ancestry ?? []) == (expected.ancestry ?? []), "\(name) \(order)")
            }
        }
    }
}
