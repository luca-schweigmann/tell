import CryptoKit
import Foundation
import Testing
@testable import TellCore
@testable import TellSync

// Property-Based Tests (Welle T2) für die drei eisernen Kern-Invarianten aus AGENTS.md:
// 1. Privacy: `point`/`kunde` (und jedes freie „Lokal“-Etikett) bekommen nie ein Netz-, Upload- oder Sync-Permit.
// 2. TellSync-Krypto: `open(seal(x)) == x`, jeder 1-Bit-Flip in Kopf, Nonce, Chiffrat oder Tag wird verworfen.
// 3. Text: Glossar-Ersetzung lässt Nachbarwörter unberührt, der stückweise Polisher kürzt nie still.
// Deterministisch: XorShift64 mit festem Seed je Fall; jeder Fehlschlag nennt Seed, Fall und Eingabe.

// MARK: - Deterministischer Zufall

private struct XorShift64 {
    private(set) var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(_ r: ClosedRange<Int>) -> Int { r.lowerBound + Int(next() % UInt64(r.count)) }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
    mutating func pick<T>(_ a: [T]) -> T { a[int(0...(a.count - 1))] }
    mutating func bytes(_ n: Int) -> Data {
        var d = Data(capacity: n)
        while d.count < n {
            var v = next()
            withUnsafeBytes(of: &v) { d.append(contentsOf: $0.prefix(n - d.count)) }
        }
        return d
    }
    /// Fall `i` eines Laufs mit Basis-Seed: unabhängig reproduzierbar (`seed` steht in jeder Fehlermeldung)
    static func caseSeed(_ base: UInt64, _ i: Int) -> UInt64 { base &+ UInt64(i) &* 0x9E37_79B9_7F4A_7C15 }
}

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-pbt-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

// MARK: - Generatoren

private enum Gen {
    static let schemes = ["https", "http", "HTTPS", "Https", "wss", "ftp", "file", "tell-sync", ""]
    static let hosts = ["api.anthropic.com", "API.ANTHROPIC.COM", "Api.Anthropic.Com", "generativelanguage.googleapis.com",
                        "relay.usetell.app", "127.0.0.1", "10.0.0.7", "192.168.178.20", "[::1]", "localhost",
                        "evil.example", "api.anthropic.com.evil.example", "anthropic.com", "xn--pnt-lla.example",
                        "point.local", "kunde.intern", "s3.eu-central-1.amazonaws.com", "abc123.r2.cloudflarestorage.com"]
    static let paths = ["", "/", "/v1/messages", "/../../etc/passwd", "/%2e%2e/%2e%2e/secret", "/a/./b/../c", "/upload?x=1",
                        "/point/kunde", "/ä/ö/ü", "/#frag", "//double//slash"]

    static func url(_ g: inout XorShift64) -> String {
        let scheme = g.pick(schemes)
        var host = g.pick(hosts)
        if g.chance(15) { host = String((0..<g.int(1...12)).map { _ in g.pick(Array("abcdefghijklmnopqrstuvwxyz0123456789-")) }) + ".test" }
        let port = g.chance(25) ? ":\(g.int(1...65535))" : ""
        let user = g.chance(10) ? "luca:pw@" : ""
        let prefix = scheme.isEmpty ? "//" : "\(scheme)://"
        return prefix + user + host + port + g.pick(paths)
    }

    /// Etiketten wie aus Nutzereingabe, Import oder fremdem Gerät: Groß/Klein, Unicode, Leerraum, Sonderzeichen
    static let labelBases = ["point", "kunde", "lokal", "privat", "genai", "firma", "geheim", "patient", "reha", "mitglied", "kunde-a"]
    static let decorations: [@Sendable (String) -> String] = [
        { $0 }, { $0.uppercased() }, { $0.capitalized }, { " " + $0 }, { $0 + " " }, { "\t" + $0 + "\n" },
        { $0 + "\u{200B}" }, { "\u{FEFF}" + $0 }, { $0.replacingOccurrences(of: "i", with: "ı") },
        { $0.replacingOccurrences(of: "o", with: "ö") }, { $0 + "!" }, { "#" + $0 }, { $0 + "/../x" },
        { $0.applyingTransform(.fullwidthToHalfwidth, reverse: true) ?? $0 }, { $0 + "🔒" }, { $0 + "\u{0301}" },
        { String($0.reversed()) }, { $0 + "-" + $0 },
    ]
    static func label(_ g: inout XorShift64) -> String {
        if g.chance(10) {   // ganz zufälliges Unicode-Etikett
            let scalars = (0..<g.int(1...10)).compactMap { _ in Unicode.Scalar(UInt32(g.int(0x20...0x2FFF))) }
            return String(String.UnicodeScalarView(scalars))
        }
        return g.pick(decorations)(g.pick(labelBases))
    }

    /// Normalform, an der ein Mensch das Etikett als geschützt erkennt
    static func looksProtected(_ label: String) -> Bool {
        let n = label.precomposedStringWithCompatibilityMapping.lowercased()
            .unicodeScalars.filter { CharacterSet.letters.contains($0) }.map(String.init).joined()
        return ["point", "kunde", "lokal"].contains { n.contains($0) }
    }

    static func payload(_ g: inout XorShift64) -> Data {
        let size: Int = switch g.int(0...5) {
        case 0: 0
        case 1: g.int(1...16)
        case 2: g.int(17...600)
        case 3: g.int(601...4096)
        case 4: g.int(4097...65_536)
        default: g.pick([507, 508, 509, 1020, 1021, 65_531, 65_532, 65_533, 65_536])   // Eimergrenzen
        }
        switch g.int(0...3) {
        case 0: return g.bytes(size)
        case 1: return Data(repeating: 0, count: size)
        case 2:
            let pool = Array("aäöüßÄÖÜ€😀👩‍💻 ,.!?\n\t\"'\\{}[]日本語ünïcødé0123456789")
            var s = ""
            while s.utf8.count < size { s.append(g.pick(pool)) }
            return Data(s.utf8.prefix(size))
        default:
            let json = #"{"id":"m1","text":"Budget 10k, POINT bleibt lokal","profile":"privat"}"#
            var d = Data()
            while d.count < size { d.append(contentsOf: json.utf8) }
            return d.prefix(size)
        }
    }

    // Text: deutsche/englische Wörter, Umlaute, Zahlen, Namen; bewusst ohne Selbstkorrektur-Marker („nein“, „warte“ …)
    static let words = ["Hallo", "wir", "treffen", "uns", "am", "Montag", "um", "Uhr", "in", "Köln", "Grüße", "an", "Frau",
                        "Šimić", "Straßenbahn", "naïve", "résumé", "Teller", "Telefon", "Tellerrand", "Jasonville", "Pointe",
                        "Kundenservice", "ÄRGER", "über", "größer", "Müller", "Zürich", "Projekt", "Angebot", "Rechnung",
                        "schicke", "bitte", "morgen", "the", "meeting", "starts", "today", "budget", "approved", "Öl",
                        "Übergabe", "Ärztin", "Weißwurst", "Lucas", "Ben", "José", "Zoë", "Ilse", "Dienstag", "Freitag"]
    static let numbers = ["3", "9:30", "10,5", "1.500", "2026", "42", "0", "100", "7", "15."]
    static let negations = ["nicht", "kein", "keine", "nie", "niemals", "ohne", "not", "never"]
}

// MARK: - 1. Privacy-Isolation

@Suite("PBT T2: Privacy-Isolation – POINT/Kunde/Lokal bekommen nie ein Netz-, Upload- oder Sync-Permit")
struct TellPrivacyIsolationPBTTests {
    static let seed: UInt64 = 0x7E11_0001

    // fängt: ein Profil POINT/Kunde, das über Groß/Klein, http, IP, fremden Host oder Path-Traversal doch ein CloudPermit erhält
    @Test("≥ 500 URLs × alle Profile: cloudPermit nur für offene Profile, nur HTTPS, nur Allowlist-Host")
    func cloudPermitNeverForProtected() throws {
        var parsed = 0
        for i in 0..<700 {
            let seed = XorShift64.caseSeed(Self.seed, i)
            var g = XorShift64(seed: seed)
            let raw = Gen.url(&g)
            guard let url = URL(string: raw) else { continue }
            parsed += 1
            let clicked = g.chance(50)
            for profile in MeetingPrivacyProfile.allCases {
                let permit = profile.cloudPermit(for: url, userClicked: clicked)
                let ctx = "seed=\(seed) fall=\(i) profil=\(profile) url=\(raw) klick=\(clicked)"
                switch profile {
                case .point, .kunde:
                    #expect(permit == nil, "Netz-Permit für geschütztes Profil: \(ctx)")
                    #expect(profile.capabilities.networkAllowlist.isEmpty, "\(ctx)")
                    #expect(!profile.capabilities.cloudEmbeddings && !profile.capabilities.studioAudio, "\(ctx)")
                    #expect(!profile.canExportVideoToClips && !profile.allowsMeetingVideo, "\(ctx)")
                    #expect(!SyncReplica.isSyncable(profile), "\(ctx)")
                    #expect(TellDatabase.route(profile: profile) == .protected, "\(ctx)")
                case .privat, .genai:
                    // Gegenprobe: ein Permit existiert nur für HTTPS + exakten Allowlist-Host (+ Klick bei privat)
                    if let permit {
                        #expect(url.scheme == "https", "Permit ohne HTTPS: \(ctx)")
                        #expect(profile.capabilities.networkAllowlist.contains(permit.host), "Permit für fremden Host: \(ctx)")
                        #expect(permit.host == url.host?.lowercased(), "\(ctx)")
                        #expect(profile != .privat || clicked, "privat ohne Klick: \(ctx)")
                    }
                }
            }
        }
        #expect(parsed >= 500, "zu wenige gültige URLs generiert: \(parsed)")
    }

    // fängt: ein Profil, das nur strenger werden darf, aber über einen Wechsel wieder offen (POINT → genai) wird
    @Test("≥ 500 Profilwechsel-Ketten: einmal geschützt, nie wieder offen")
    func protectedNeverDowngrades() {
        for i in 0..<500 {
            let seed = XorShift64.caseSeed(Self.seed ^ 0xD0, i)
            var g = XorShift64(seed: seed)
            var current = g.pick(MeetingPrivacyProfile.allCases)
            var everProtected = !SyncReplica.isSyncable(current)
            var chain = [current]
            for _ in 0..<g.int(1...12) {
                let wanted = g.pick(MeetingPrivacyProfile.allCases)
                if current.canChange(to: wanted) { current = wanted }
                chain.append(current)
                everProtected = everProtected || !SyncReplica.isSyncable(current)
                if everProtected {
                    #expect(!SyncReplica.isSyncable(current), "seed=\(seed) fall=\(i) Kette=\(chain)")
                    #expect(current.cloudPermit(for: URL(string: "https://api.anthropic.com/v1")!, userClicked: true) == nil,
                            "seed=\(seed) fall=\(i) Kette=\(chain)")
                }
            }
        }
    }

    // fängt: ein frei benanntes oder verfremdetes Lokal-Etikett („ POINT“, „kunde\u{200B}“, „Lokal“), das still in den Sync rutscht
    @Test("≥ 500 Etiketten in echter tell.db: Snapshot enthält nie Lokal-Inhalte, unbekannte Etiketten brechen fail-closed ab")
    func customLabelsNeverReachSync() throws {
        let root = tempDir("labels"); defer { try? FileManager.default.removeItem(at: root) }
        let db = try SyncDatabaseBridge.openStandard(in: root)
        // Die geschützte Datei ist im Sync-Kontext gar nicht erst zu öffnen
        #expect(throws: TellDatabase.Failure.protectedFromSync) {
            try TellDatabase.$syncEngineContext.withValue(true) { _ = try TellDatabase.open(.protected, in: root) }
        }
        let marker = "Lokal-Geheim-4711"
        var included = 0, refused = 0, failClosed = 0
        for i in 0..<600 {
            let seed = XorShift64.caseSeed(Self.seed ^ 0x1A, i)
            var g = XorShift64(seed: seed)
            let label = Gen.label(&g)
            let ctx = "seed=\(seed) fall=\(i) etikett=\(label.debugDescription)"
            let item = TellDatabase.Item(id: "doc-\(i)", kind: "document", created: 1, updated: 1, profile: label, title: "T", body: marker)
            let known = MeetingPrivacyProfile(rawValue: label)
            // Replikat: ein geschütztes Profil wird beim lokalen Buchen verweigert
            var replica = SyncReplica(device: "pbt")
            if let known, !SyncReplica.isSyncable(known) {
                #expect(throws: SyncReplica.Refusal.protectedProfile, "\(ctx)") {
                    try replica.put(.document, "doc", Data(marker.utf8), profile: known)
                }
            }
            do {
                try db.upsert(item)
            } catch {
                // tell.db nimmt bekannte Lokal-Profile gar nicht an
                #expect(known.map { !SyncReplica.isSyncable($0) } == true, "unerwartet abgelehnt: \(ctx) \(error)")
                refused += 1
                continue
            }
            defer { try? db.deleteItem(item.id) }
            do {
                let snap = try SyncDatabaseBridge.snapshot(of: db)
                let doc = snap.documents.first { $0.id == item.id }
                if let doc {
                    included += 1
                    #expect(doc.profile.map(SyncReplica.isSyncable) ?? true, "geschütztes Profil im Snapshot: \(ctx)")
                    #expect(known != nil, "unbekanntes Etikett im Snapshot: \(ctx)")
                    #expect(!Gen.looksProtected(label), "Lokal-Etikett im Snapshot: \(ctx)")
                }
                for d in snap.documents { #expect(d.profile.map(SyncReplica.isSyncable) ?? true, "\(ctx)") }
            } catch SyncDatabaseBridge.Failure.unreadableSnapshotElement {
                // fail-closed: unbekanntes Etikett stoppt den Abgleich, statt es offen oder als gelöscht zu buchen
                #expect(known == nil, "bekanntes Profil fail-closed: \(ctx)")
                failClosed += 1
            }
        }
        #expect(included + refused + failClosed > 500)
        #expect(failClosed > 0 && included > 0, "Generator deckt nicht beide Seiten ab: in=\(included) zu=\(failClosed)")
    }
}

// MARK: - 2. Sync-Krypto

@Suite("PBT T2: TellSync TSB1 – Roundtrip und 1-Bit-Manipulation")
struct TellSyncCryptoPBTTests {
    static let seed: UInt64 = 0x7E11_0002

    enum Region: CaseIterable { case magic, blobID, nonce, ciphertext, tag }

    static func range(_ r: Region, count: Int) -> Range<Int> {
        switch r {
        case .magic: 0..<4
        case .blobID: 4..<20
        case .nonce: 20..<32
        case .ciphertext: 32..<(count - 16)
        case .tag: (count - 16)..<count
        }
    }

    // fängt: Padding/Unpadding, das Nutzlasten an Eimergrenzen (0 B, 508 B, 64 KB) verfälscht oder abschneidet
    // fängt: ein 1-Bit-Flip in Kopf, Nonce, Chiffrat oder Tag, der still als (falscher) Klartext durchgeht
    @Test("≥ 500 Nutzlasten 0 B…64 KB: open(seal(x)) == x, jeder Bit-Flip und fremde Schlüssel werden verworfen")
    func roundtripAndTamper() throws {
        for i in 0..<520 {
            let seed = XorShift64.caseSeed(Self.seed, i)
            var g = XorShift64(seed: seed)
            let key = try SyncKey(rootData: g.bytes(SyncKey.rootBytes))
            let payload = Gen.payload(&g)
            let ctx = "seed=\(seed) fall=\(i) bytes=\(payload.count)"
            let sealed = try SyncEnvelope.sealPayload(payload, key: key, blobID: g.bytes(16), nonce: g.bytes(12))
            #expect(SyncEnvelope.hasSealedShape(sealed), "keine TSB1-Form: \(ctx)")
            #expect(sealed.count == SyncEnvelope.overhead + SyncEnvelope.paddedLength(payload.count), "\(ctx)")
            #expect(try SyncEnvelope.openPayload(sealed, key: key) == payload, "Roundtrip kaputt: \(ctx)")
            if payload.count >= 32 {
                #expect(sealed.range(of: payload.prefix(32)) == nil || payload.prefix(32).allSatisfy { $0 == 0 },
                        "Klartext im Blob: \(ctx)")
            }

            for region in Region.allCases {
                let r = Self.range(region, count: sealed.count)
                let byte = g.int(r.lowerBound...(r.upperBound - 1))
                let bit = UInt8(1) << UInt8(g.int(0...7))
                var bad = sealed
                bad[bad.startIndex + byte] ^= bit
                let expected: SyncEnvelope.Failure = region == .magic ? .malformed : .tampered
                #expect(throws: expected, "Flip nicht erkannt: \(ctx) region=\(region) byte=\(byte) bit=\(bit)") {
                    _ = try SyncEnvelope.openPayload(bad, key: key)
                }
            }
            // abgeschnitten, verlängert, fremder Tresor
            let cut = g.int(1...min(64, sealed.count))
            #expect(throws: SyncEnvelope.Failure.self, "Kürzung: \(ctx) cut=\(cut)") { _ = try SyncEnvelope.openPayload(sealed.dropLast(cut), key: key) }
            #expect(throws: SyncEnvelope.Failure.self, "Verlängerung: \(ctx)") { _ = try SyncEnvelope.openPayload(sealed + Data([0]), key: key) }
            let other = try SyncKey(rootData: g.bytes(SyncKey.rootBytes))
            if other != key {
                #expect(throws: SyncEnvelope.Failure.tampered, "fremder Schlüssel: \(ctx)") { _ = try SyncEnvelope.openPayload(sealed, key: other) }
            }
        }
    }

    // fängt: ein manipuliertes ChangeBundle, das nach dem Entschlüsseln trotzdem Einträge in ein Replikat schreibt
    @Test("≥ 500 Bündel: seal/open ist verlustfrei, ein Flip ändert nie das Replikat")
    func bundleTamperNeverApplies() throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        for i in 0..<500 {
            let seed = XorShift64.caseSeed(Self.seed ^ 0xB0, i)
            var g = XorShift64(seed: seed)
            let key = try SyncKey(rootData: g.bytes(SyncKey.rootBytes))
            var source = SyncReplica(device: "mac")
            for n in 0..<g.int(1...6) {
                let text = String(decoding: Gen.payload(&g).prefix(300), as: UTF8.self)
                let snippet = SyncSnippet(id: "s\(n)", trigger: "t\(n)", text: text, updated: Double(n))
                try source.put(.snippet, "s\(n)", try enc.encode(snippet))
            }
            let taken = source.takeBundle()
            let bundle = try #require(taken)
            let sealed = try SyncEnvelope.seal(bundle, key: key)
            let opened = try SyncEnvelope.open(sealed, key: key)
            #expect(opened == bundle, "seed=\(seed) fall=\(i)")
            var bad = sealed
            let at = g.int(0...(bad.count - 1))
            bad[bad.startIndex + at] ^= UInt8(1) << UInt8(g.int(0...7))
            var target = SyncReplica(device: "phone")
            let before = target.digest
            if let b = try? SyncEnvelope.open(bad, key: key) {
                Issue.record("manipuliertes Bündel geöffnet: seed=\(seed) fall=\(i) byte=\(at)")
                target.apply(b)
            }
            #expect(target.digest == before, "seed=\(seed) fall=\(i)")
        }
    }
}

// MARK: - 3. Text-, Glossar- und Polisher-Invarianten

@Suite("PBT T2: Glossar-Ersetzung und stückweiser Polisher")
struct TellTextInvariantPBTTests {
    static let seed: UInt64 = 0x7E11_0003

    /// gehört → Schreibweise; ein- und zweiwortig, Umlaute, ß, Akzente
    static let aliasPool: [(String, String)] = [
        ("tel", "Tell"), ("kubanetes", "Kubernetes"), ("jason", "JSON"), ("müller lüdenscheid", "Müller-Lüdenscheidt"),
        ("swift ju ai", "SwiftUI"), ("mac studio", "Mac Studio"), ("dsgvo", "DSGVO"), ("e mail", "E-Mail"),
        ("point", "POINT"), ("ärzte kammer", "Ärztekammer"), ("café", "Café"), ("grossartig", "großartig"),
        ("gitt hab", "GitHub"), ("öko", "Öko"), ("t drei", "T3"), ("übergabe", "Übergabe"),
    ]
    static let termPool = ["TellCore", "Zürich", "iPhone", "Ölmühle", "FluidAudio", "Parakeet", "ÄRZTIN"]

    struct Token { var prefix: String; var core: String; var suffix: String }

    static func key(_ s: String) -> String { s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Enthält `word` den Schlüssel `k` als eigenes Wort (Grenzen wie im Produkt: kein Buchstabe/Zeichen/Ziffer/_)?
    static func containsBounded(_ word: String, _ k: String) -> Bool {
        let w = Array(word.lowercased()), kk = Array(k)
        guard kk.count <= w.count else { return false }
        func edge(_ c: Character) -> Bool { !(c.isLetter || c.isNumber || c == "_" || c.unicodeScalars.contains { CharacterSet.nonBaseCharacters.contains($0) }) }
        for s in 0...(w.count - kk.count) where Array(w[s..<(s + kk.count)]) == kk {
            if (s == 0 || edge(w[s - 1])) && (s + kk.count == w.count || edge(w[s + kk.count])) { return true }
        }
        return false
    }

    // fängt: Glossar-Ersetzung, die Nachbarwörter verändert, Teilwörter („Teller“ ← „tel“) trifft oder Satzzeichen verschluckt
    @Test("≥ 500 Sätze: Glossar ersetzt genau die Alias-/Begriffs-Wörter, alles andere bleibt Zeichen für Zeichen")
    func glossaryNeverTouchesNeighbours() {
        for i in 0..<600 {
            let seed = XorShift64.caseSeed(Self.seed, i)
            var g = XorShift64(seed: seed)
            var aliases: [String: String] = [:]
            var pool = Self.aliasPool
            for _ in 0..<g.int(1...5) where !pool.isEmpty {
                let (h, c) = pool.remove(at: g.int(0...(pool.count - 1)))
                aliases[h] = c
            }
            let terms = (0..<g.int(0...3)).map { _ in g.pick(Self.termPool) }
            var table: [String: String] = [:]
            for t in terms { table[Self.key(t)] = t }
            for (h, c) in aliases { table[Self.key(h)] = c }
            let keys = Array(table.keys)
            let neighbours = Gen.words.filter { w in !keys.contains { Self.containsBounded(w, $0) } } + Gen.numbers

            var tokens: [Token] = []
            for _ in 0..<g.int(1...30) {
                let prefix = g.chance(10) ? g.pick(["(", "„", "\""]) : ""
                let suffix = g.chance(25) ? g.pick([",", ".", "!", "?", ":", ";", "“", ")", "…"]) : ""
                if g.chance(35), !keys.isEmpty {
                    let k = g.pick(keys)
                    // gesprochene Form in zufälliger Schreibung; zweiwortig als zwei Tokens
                    let variant: (String) -> String = g.pick([{ $0 }, { $0.uppercased() }, { $0.capitalized }])
                    let parts = variant(k).split(separator: " ").map(String.init)
                    for (n, p) in parts.enumerated() {
                        tokens.append(Token(prefix: n == 0 ? prefix : "", core: p, suffix: n == parts.count - 1 ? suffix : ""))
                    }
                } else {
                    tokens.append(Token(prefix: prefix, core: g.pick(neighbours), suffix: suffix))
                }
            }
            let text = tokens.map { $0.prefix + $0.core + $0.suffix }.joined(separator: " ")

            // Orakel: links nach rechts, längster Treffer zuerst (mehrwortig vor einwortig), keine Kettenersetzung.
            // Mehrwort-Treffer nur über reine Leerzeichen, also ohne Satzzeichen zwischen den Wörtern.
            var expected: [String] = []
            var k = 0
            scan: while k < tokens.count {
                for n in stride(from: min(3, tokens.count - k), through: 2, by: -1) {
                    let span = tokens[k..<(k + n)]
                    guard span.dropLast().allSatisfy({ $0.suffix.isEmpty }), span.dropFirst().allSatisfy({ $0.prefix.isEmpty }),
                          let c = table[Self.key(span.map(\.core).joined(separator: " "))] else { continue }
                    expected.append(span.first!.prefix + c + span.last!.suffix)
                    k += n
                    continue scan
                }
                let t = tokens[k]
                expected.append(t.prefix + (table[Self.key(t.core)] ?? t.core) + t.suffix)
                k += 1
            }
            let want = expected.joined(separator: " ")
            let got = LocalPostprocess.snapTerms(text, terms: terms, aliases: aliases)
            #expect(got == want, "seed=\(seed) fall=\(i)\n text=\(text)\n soll=\(want)\n ist =\(got)\n aliases=\(aliases) terms=\(terms)")
            // Idempotenz für Ziel-Schreibweisen, die selbst kein Alias sind
            if !table.values.contains(where: { table[Self.key($0)] != nil && table[Self.key($0)] != $0 }) {
                #expect(LocalPostprocess.snapTerms(got, terms: terms, aliases: aliases) == got, "nicht idempotent: seed=\(seed) fall=\(i)")
            }
        }
    }

    fileprivate static func sentence(_ g: inout XorShift64) -> String {
        var ws: [String] = []
        for _ in 0..<g.int(3...14) {
            switch g.int(0...9) {
            case 0: ws.append(g.pick(Gen.numbers))
            case 1: ws.append(g.pick(Gen.negations))
            default: ws.append(g.pick(Gen.words))
            }
        }
        var s = ws.joined(separator: g.chance(10) ? ", " : " ")
        if let f = s.first { s.replaceSubrange(s.startIndex...s.startIndex, with: String(f).uppercased()) }
        return s + g.pick([".", ".", ".", "!", "?", "…", ""])
    }

    fileprivate static func longText(_ g: inout XorShift64) -> String {
        var out = g.chance(10) ? g.pick([" ", "\n", "  \t"]) : ""
        for n in 0..<g.int(1...40) {
            out += sentence(&g)
            out += n % 7 == 6 ? g.pick(["\n\n", "\n", "\n \n"]) : g.pick([" ", " ", "  ", "\n"])
        }
        if g.chance(30) { out = out.trimmingCharacters(in: .whitespacesAndNewlines) }
        return out
    }

    // fängt: Stück-Schneiden, das Zeichen, Leerraum oder Absätze verliert, oder Stücke über dem Wortlimit liefert
    @Test("≥ 500 Langtexte: join(split(t)) == t und jedes Stück hält das Wortlimit")
    func splitIsLossless() {
        for i in 0..<600 {
            let seed = XorShift64.caseSeed(Self.seed ^ 0x5B, i)
            var g = XorShift64(seed: seed)
            let text = Self.longText(&g)
            let maxWords = g.int(1...140)
            let pieces = ChunkedPolish.split(text, maxWords: maxWords)
            #expect(ChunkedPolish.join(pieces) == text, "verlustbehaftet: seed=\(seed) fall=\(i) max=\(maxWords)\n\(text.debugDescription)")
            let limit = max(8, maxWords)
            for p in pieces { #expect(p.words <= limit, "Stück zu lang (\(p.words) > \(limit)): seed=\(seed) fall=\(i)") }
            #expect(pieces.allSatisfy { $0.separator.allSatisfy(\.isWhitespace) }, "seed=\(seed) fall=\(i)")
        }
    }

    enum FakeMode: Int, CaseIterable { case identity, empty, whitespace, dropNumber, dropNegation, preamble, codeblock, truncate }

    static func numbers(_ s: String) -> [String] { ContentGuard.numbers(s).sorted() }
    static func negationCount(_ s: String) -> Int {
        s.lowercased().split { !($0.isLetter || $0 == "'") }.filter { ContentGuard.negations.contains(String($0)) }.count
    }

    /// Fake-Modell mit einem festen „Fehlerbild“ je Stück (aus Seed und Stücktext abgeleitet, also deterministisch)
    static func fake(_ piece: String, seed: UInt64) -> (text: String, mode: FakeMode) {
        var h: UInt64 = seed ^ 0xCBF2_9CE4_8422_2325
        for b in piece.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01B3 }
        let mode = FakeMode(rawValue: Int(h % UInt64(FakeMode.allCases.count)))!
        let ws = piece.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        switch mode {
        case .identity: return (piece, mode)
        case .empty: return ("", mode)
        case .whitespace: return (" \n\t ", mode)
        case .dropNumber:
            guard let at = ws.firstIndex(where: { !ContentGuard.numbers($0).isEmpty }) else { return (piece, .identity) }
            return (ws.enumerated().filter { $0.offset != at }.map(\.element).joined(separator: " "), mode)
        case .dropNegation:
            guard let at = ws.firstIndex(where: { negationCount($0) > 0 }) else { return (piece, .identity) }
            return (ws.enumerated().filter { $0.offset != at }.map(\.element).joined(separator: " "), mode)
        case .preamble: return ("Hier ist der bereinigte Text: " + piece, mode)
        case .codeblock: return ("```\n" + piece + "\n```", mode)
        case .truncate: return (ws.prefix(max(1, ws.count / 3)).joined(separator: " "), mode)
        }
    }

    // fängt: ein Polisher-Stück, das Zahl, Verneinung oder Inhalt still verliert und trotzdem als poliert übernommen wird
    @Test("≥ 500 Langtexte gegen ein feindliches Modell: nichts geht still verloren, Verstöße kommen unpoliert durch")
    func chunkedPolishNeverShortensSilently() async {
        for i in 0..<520 {
            let seed = XorShift64.caseSeed(Self.seed ^ 0xC4, i)
            var g = XorShift64(seed: seed)
            let raw = Self.longText(&g)
            let maxWords = g.int(8...60)
            let out = await ChunkedPolish.run(raw, maxWords: maxWords, pieceBudgetMs: 10_000, totalBudgetMs: 120_000, slot: nil,
                                              unpolished: { $0 }) { piece, _ in
                let f = Self.fake(piece, seed: seed)
                return ChunkedPolish.PieceResult(text: f.text, polished: true)
            }
            let ctx = "seed=\(seed) fall=\(i) max=\(maxWords)"
            let pieces = ChunkedPolish.split(raw, maxWords: maxWords)
            #expect(out.pieces.count == pieces.count, "\(ctx)")
            for (p, r) in zip(pieces, out.pieces) where !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let mode = Self.fake(p.text, seed: seed).mode
                if r.polished {
                    #expect(ContentGuard.validatePolish(raw: p.text, polished: r.text) == nil, "Verstoß übernommen: \(ctx) modus=\(mode)")
                    #expect(Self.numbers(r.text) == Self.numbers(p.text), "Zahl verloren: \(ctx) modus=\(mode)\n\(p.text)\n→ \(r.text)")
                    #expect(Self.negationCount(r.text) >= Self.negationCount(p.text), "Verneinung verloren: \(ctx) modus=\(mode)")
                } else {
                    #expect(r.text == p.text, "Rückfall ist nicht das Original: \(ctx) modus=\(mode)")
                }
                switch mode {
                case .empty, .whitespace, .preamble, .codeblock:
                    #expect(!r.polished, "Halluzination/leer übernommen: \(ctx) modus=\(mode)")
                case .dropNumber, .dropNegation:
                    #expect(!r.polished, "Zahl/Verneinung gestrichen und übernommen: \(ctx) modus=\(mode)\n\(p.text)")
                case .identity, .truncate:
                    break
                }
            }
            // ganzer Text: alle Zahlen und Verneinungen überleben, Separatoren bleiben unverändert
            #expect(Self.numbers(out.text) == Self.numbers(raw), "Zahlen im Gesamttext: \(ctx)")
            #expect(Self.negationCount(out.text) >= Self.negationCount(raw), "Verneinungen im Gesamttext: \(ctx)")
            if zip(pieces, out.pieces).allSatisfy({ $0.1.text == $0.0.text }) {
                #expect(out.text == raw, "ohne Politur muss der Text exakt bleiben: \(ctx)")
            }
        }
    }
}
