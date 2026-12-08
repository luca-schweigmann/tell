import CryptoKit
import Foundation
import Testing
@testable import TellCore
@testable import TellSync

/// `contract/` im Repo-Root (gemeinsam mit tell-core-rs und tell-relay-worker)
let contractDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contract")

struct VectorError: Error { var field: String }

private func hexField(_ v: [String: Any], _ field: String) throws -> Data {
    guard let s = v[field] as? String, let d = Data(hex: s) else { throw VectorError(field: field) }
    return d
}

private func stringField(_ v: [String: Any], _ field: String) throws -> String {
    guard let s = v[field] as? String else { throw VectorError(field: field) }
    return s
}

private func contractJSON(_ name: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: contractDir.appendingPathComponent(name))) as? [String: Any])
}

@Suite("contract/: TSB1-, BIP39- und HKDF-Vektoren (unabhängige Node-Referenz)")
struct TSB1VectorTests {
    @Test("Eingebettete BIP39-Wortliste = contract/bip39-english.txt = offizielle Liste (SHA-256)")
    func wordlist() throws {
        #expect(BIP39.words.count == 2048 && Set(BIP39.words).count == 2048)
        let joined = Data((BIP39.words.joined(separator: "\n") + "\n").utf8)
        #expect(Data(SHA256.hash(data: joined)).hex == BIP39Wordlist.sha256)
        #expect(try Data(contentsOf: contractDir.appendingPathComponent("bip39-english.txt")) == joined)
        #expect(try contractJSON("tsb1-vectors.json")["bip39_wordlist_sha256"] as? String == BIP39Wordlist.sha256)
    }

    @Test("Schlüssel-Vektoren: 12 Wörter, QR-URI, vault_id, relay_token (+ SHA-256), bundle_key, peer_auth, replica")
    func keyVectors() throws {
        let keys = try #require(try contractJSON("tsb1-vectors.json")["keys"] as? [[String: Any]])
        #expect(keys.count == 5)
        for v in keys {
            let k = try SyncKey(rootData: try hexField(v, "root"))
            let words = try #require(v["words"] as? [String])
            #expect(k.words == words)
            #expect(try SyncKey(words: words) == k)
            #expect(try SyncKey(phrase: words.joined(separator: " ").uppercased()) == k)
            #expect(SyncPairing(key: k).uri == v["pairing_uri"] as? String)
            let uri = try stringField(v, "pairing_uri")
            #expect(try SyncPairing(uri: uri).key == k)
            #expect(k.vaultID == v["vault_id"] as? String)
            #expect(k.relayToken == v["relay_token"] as? String)
            #expect(k.relayTokenSHA256 == v["relay_token_sha256"] as? String)
            #expect(k.derived(.bundleKey).hex == v["bundle_key"] as? String)
            #expect(k.derived(.peerAuth).hex == v["peer_auth"] as? String)
            #expect(k.derived(.replica).hex == v["replica_key"] as? String)
        }
    }

    @Test("Blob-Vektoren: byte-gleich versiegelt (feste Blob-ID und Nonce), Padding-Eimer, Öffnen liefert die Nutzlast")
    func blobVectors() throws {
        let blobs = try #require(try contractJSON("tsb1-vectors.json")["blobs"] as? [[String: Any]])
        #expect(blobs.count == 3)
        for v in blobs {
            let key = try SyncKey(rootData: try hexField(v, "root"))
            let payload = Data(try stringField(v, "payload").utf8)
            let expected = try hexField(v, "blob")
            let sealed = try SyncEnvelope.sealPayload(payload, key: key, blobID: try hexField(v, "blob_id"), nonce: try hexField(v, "nonce"))
            #expect(sealed == expected)
            #expect(SyncEnvelope.paddedLength(payload.count) == v["padded_plaintext_length"] as? Int)
            #expect(sealed.count == SyncEnvelope.overhead + SyncEnvelope.paddedLength(payload.count))
            #expect(try SyncEnvelope.openPayload(expected, key: key) == payload)
            // fremder Tresor und jedes gekippte Bit: abgelehnt
            #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.openPayload(expected, key: .random()) }
            var bad = expected; bad[33] ^= 0x80
            #expect(throws: SyncEnvelope.Failure.tampered) { try SyncEnvelope.openPayload(bad, key: key) }
        }
    }

    @Test("Padding: Eimergrößen verbergen die Länge; Länge oder Füllbytes manipuliert = abgelehnt")
    func padding() throws {
        #expect([0, 1, 508].map(SyncEnvelope.paddedLength) == [512, 512, 512])
        #expect([509, 1020, 1021, 65_532].map(SyncEnvelope.paddedLength) == [1024, 1024, 2048, 65_536])
        #expect([65_533, 131_068, 131_069].map(SyncEnvelope.paddedLength) == [131_072, 131_072, 196_608])
        let p = SyncEnvelope.pad(Data("hallo".utf8))
        #expect(try p.count == 512 && SyncEnvelope.unpad(p) == Data("hallo".utf8))
        var longer = p; longer[2] = 0x02
        #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.unpad(longer) }
        var dirty = p; dirty[300] = 1
        #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.unpad(dirty) }
        #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.unpad(p.prefix(511)) }
    }

    @Test("BIP39-Eingabe: Prüfsumme, Wortzahl, unbekanntes Wort; eindeutige 4-Buchstaben-Präfixe und Bindestriche erlaubt")
    func bip39Input() throws {
        let k = try SyncKey(phrase: "legal winner thank year wave sausage worth useful legal winner thank yellow")
        #expect(try SyncKey(phrase: "LEGA-winn-than-year-wave-saus-wort-usef-lega-winn-than-yell") == k)
        #expect(throws: SyncKey.Failure.checksum) {
            try SyncKey(phrase: "legal winner thank year wave sausage worth useful legal winner thank year")
        }
        #expect(throws: SyncKey.Failure.wrongWordCount(11)) { try SyncKey(phrase: "legal winner thank year wave sausage worth useful legal winner thank") }
        #expect(throws: SyncKey.Failure.unknownWord("xyzzy")) {
            try SyncKey(phrase: "xyzzy winner thank year wave sausage worth useful legal winner thank yellow")
        }
        #expect(throws: SyncKey.Failure.invalidRoot) { try SyncKey(rootData: Data(count: 32)) }
        // zufällige Schlüssel: Wörter ↔ Wurzel verlustfrei
        for _ in 0..<200 {
            let r = SyncKey.random()
            #expect(try SyncKey(words: r.words) == r)
        }
        // eigener Relay im QR-Code
        let relay = URL(string: "https://relay.example.org")!
        #expect(try SyncPairing(uri: SyncPairing(key: k, relay: relay).uri).relay == relay)
        #expect(throws: SyncKey.Failure.invalidURI) { try SyncPairing(uri: SyncPairing(key: k).uri + "?relay=http%3A%2F%2Fklartext.example") }
        #expect(throws: SyncKey.Failure.invalidURI) { try SyncPairing(uri: "https://v1/" + k.words.joined(separator: "-")) }
    }
}

@Suite("contract/: Absatz-diff3")
struct Diff3Tests {
    @Test("Alle Vektoren aus contract/diff3-vectors.json")
    func vectors() throws {
        let root = try contractJSON("diff3-vectors.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(cases.count >= 10)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let r = ParagraphMerge.merge(base: c["base"] as! String, a: c["a"] as! String, b: c["b"] as! String, labelA: "Mac", labelB: "iPhone")
            #expect(r.text == c["merged"] as? String, "\(name): \(r.text.debugDescription)")
            #expect(r.conflicts == c["conflicts"] as? Int, "\(name)")
        }
    }

    @Test("0 Textverlust: 2000 zufällige parallele Bearbeitungen; jeder neue Absatz beider Seiten steht im Ergebnis")
    func noTextLoss() {
        var rng = SystemRandomNumberGenerator()
        let pool = (0..<12).map { "Absatz \($0)" }
        for round in 0..<2000 {
            let base = (0..<Int.random(in: 0...6, using: &rng)).map { _ in pool.randomElement(using: &rng)! }
            func edit(_ p: [String], _ tag: String) -> [String] {
                var out = p
                for i in 0..<Int.random(in: 1...3, using: &rng) {
                    switch Int.random(in: 0..<3, using: &rng) {
                    case 0 where !out.isEmpty: out[Int.random(in: 0..<out.count, using: &rng)] += " \(tag)\(i)"
                    case 1 where !out.isEmpty: out.remove(at: Int.random(in: 0..<out.count, using: &rng))
                    default: out.insert("neu \(tag)\(round)-\(i)", at: Int.random(in: 0...out.count, using: &rng))
                    }
                }
                return out
            }
            let a = edit(base, "A"), b = edit(base, "B")
            let r = ParagraphMerge.merge(base: base.joined(separator: "\n\n"), a: a.joined(separator: "\n\n"),
                                         b: b.joined(separator: "\n\n"), labelA: "A", labelB: "B")
            let out = Set(ParagraphMerge.paragraphs(r.text))
            for p in a + b where !base.contains(p) { #expect(out.contains(p), "Absatz verloren: \(p)") }
        }
    }

    @Test("Mac und iPhone bearbeiten verschiedene Absätze offline: beide Änderungen bleiben, auf beiden Geräten derselbe Text")
    func replicaParagraphMerge() throws {
        func note(_ text: String) -> Data {
            let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
            return try! e.encode(SyncMeetingNote(id: "n", meetingID: "m", title: "Planung", text: text, profile: .privat))
        }
        func text(_ r: SyncReplica) -> String? { r.value(.meetingNote, "n").flatMap { try? JSONDecoder().decode(SyncMeetingNote.self, from: $0).text } }
        var mac = SyncReplica(device: "Mac#1"), phone = SyncReplica(device: "iPhone#2")
        try mac.put(.meetingNote, "n", note("Agenda\n\nBudget 10k\n\nOffene Punkte"), profile: .privat)
        phone.apply(mac.takeBundle()!)
        try mac.put(.meetingNote, "n", note("Agenda (Mac)\n\nBudget 10k\n\nOffene Punkte"), profile: .privat)
        try mac.put(.meetingNote, "n", note("Agenda (Mac, 2)\n\nBudget 10k\n\nOffene Punkte"), profile: .privat)
        try phone.put(.meetingNote, "n", note("Agenda\n\nBudget 10k\n\nOffene Punkte\n\n- Halle buchen (iPhone)"), profile: .privat)
        let bm = mac.takeBundle()!, bp = phone.takeBundle()!
        mac.apply(bp); phone.apply(bm)
        #expect(text(mac) == "Agenda (Mac, 2)\n\nBudget 10k\n\nOffene Punkte\n\n- Halle buchen (iPhone)")
        #expect(mac.digest == phone.digest)
        // verspätete Duplikate ändern nichts (Vorfahren erkannt), dritte Geräte landen beim selben Stand
        let before = mac.digest
        mac.merge(bm.records); mac.merge(bp.records)
        #expect(mac.digest == before)
        var third = SyncReplica(device: "iPad#3")
        third.apply(bp); third.apply(bm)
        #expect(third.digest == mac.digest)
        // Weiterarbeit auf dem zusammengeführten Stand ist ein Nachfahre: kein neuer Konflikt
        try phone.put(.meetingNote, "n", note("Agenda (Mac, 2)\n\nBudget 12k\n\nOffene Punkte\n\n- Halle buchen (iPhone)"), profile: .privat)
        mac.apply(phone.takeBundle()!)
        #expect(text(mac) == "Agenda (Mac, 2)\n\nBudget 12k\n\nOffene Punkte\n\n- Halle buchen (iPhone)")
        #expect(mac.digest == phone.digest)
    }

    @Test("Textdokumente: gleicher Absatz parallel geändert → sichtbarer Konflikt mit beiden Fassungen; Lokal-Profil verweigert")
    func documentConflict() throws {
        func doc(_ text: String, _ p: MeetingPrivacyProfile? = nil) -> Data {
            let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
            return try! e.encode(SyncTextDocument(id: "d", title: "Vertrag", text: text, profile: p))
        }
        var mac = SyncReplica(device: "Mac#1"), phone = SyncReplica(device: "iPhone#2")
        try mac.put(.document, "d", doc("Preis: 100 €"))
        phone.apply(mac.takeBundle()!)
        try mac.put(.document, "d", doc("Preis: 120 €"))
        try phone.put(.document, "d", doc("Preis: 150 €"))
        let bm = mac.takeBundle()!, bp = phone.takeBundle()!
        mac.apply(bp); phone.apply(bm)
        let merged = try JSONDecoder().decode(SyncTextDocument.self, from: try #require(mac.value(.document, "d")))
        #expect(merged.text == "[Konflikt: Version Mac]\n\nPreis: 120 €\n\n[Konflikt: Version iPhone]\n\nPreis: 150 €\n\n[Konflikt: Ende]")
        #expect(mac.digest == phone.digest)
        #expect(throws: SyncReplica.Refusal.protectedProfile) { try mac.put(.document, "geheim", doc("x", .kunde), profile: .kunde) }
        #expect(throws: SyncReplica.Refusal.protectedProfile) { try mac.put(.document, "luege", doc("x", .point), profile: nil) }
    }
}
