import CryptoKit
import Foundation

// SyncKey (D-017 · S2): konto-freies Pairing. Wurzel = 128 bit Zufall = 12 BIP39-Wörter (Standard-Wortliste,
// 4-bit-Prüfsumme). Aus der Wurzel leitet HKDF-SHA256 (Salz `tell-sync/v2`) alle Teilschlüssel ab:
// `vault_id` (öffentlich für den Relay), `relay_token` (Server speichert nur SHA-256), `bundle_key` (TSB1),
// `peer_auth` (Bonjour-LAN) und lokal `replica`. Byte-genaue Spezifikation und Vektoren: `contract/tsb1.md`.

public struct SyncKey: Sendable, Equatable {
    public static let rootBytes = 16
    public static let hkdfSalt = Data("tell-sync/v2".utf8)

    /// Einmal je `SyncKey`-Instanz abgeleitete Schlüssel & Metadaten (rein unveränderlich nach `init`).
    private final class Derived: @unchecked Sendable {
        let vaultIDBytes: Data
        let relayTokenBytes: Data
        let bundleKeyBytes: Data
        let peerAuthBytes: Data
        let replicaBytes: Data

        let bundleKey: SymmetricKey
        let peerAuthKey: SymmetricKey
        let replicaKey: SymmetricKey
        let vaultID: String
        let vaultIDUTF8: Data
        let relayToken: String
        let relayTokenSHA256: String

        init(root: Data) {
            let ikm = SymmetricKey(data: root)
            func hkdf(_ label: Label) -> Data {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: SyncKey.hkdfSalt,
                                       info: Data(label.rawValue.utf8), outputByteCount: label.length)
                    .withUnsafeBytes { Data($0) }
            }
            let v = hkdf(.vaultID)
            let rt = hkdf(.relayToken)
            let bk = hkdf(.bundleKey)
            let pa = hkdf(.peerAuth)
            let rep = hkdf(.replica)

            vaultIDBytes = v
            relayTokenBytes = rt
            bundleKeyBytes = bk
            peerAuthBytes = pa
            replicaBytes = rep

            bundleKey = SymmetricKey(data: bk)
            peerAuthKey = SymmetricKey(data: pa)
            replicaKey = SymmetricKey(data: rep)
            let vid = v.hex
            vaultID = vid
            vaultIDUTF8 = Data(vid.utf8)
            let tok = rt.hex
            relayToken = tok
            relayTokenSHA256 = Data(SHA256.hash(data: Data(tok.utf8))).hex
        }
    }

    /// 128-bit-Wurzel. Geheim: nie loggen, nie in einen Transport.
    let root: Data
    private let cache: Derived

    public enum Failure: Error, Equatable {
        case invalidRoot, wrongWordCount(Int), unknownWord(String), checksum, invalidURI
    }

    public init(rootData: Data) throws {
        guard rootData.count == Self.rootBytes else { throw Failure.invalidRoot }
        root = rootData
        cache = Derived(root: rootData)
    }

    public static func == (lhs: SyncKey, rhs: SyncKey) -> Bool { lhs.root == rhs.root }

    public static func random() -> SyncKey {
        try! SyncKey(rootData: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
    }

    /// Wurzel-Bytes für den Schlüsselbund bzw. die 0600-Schlüsseldatei
    public var rootData: Data { root }

    // MARK: HKDF

    public enum Label: String, CaseIterable, Sendable {
        case vaultID = "vault-id", relayToken = "relay-token", bundleKey = "bundle-key", peerAuth = "peer-auth", replica = "replica"
        var length: Int { self == .vaultID ? 16 : 32 }
    }

    func derived(_ label: Label) -> Data {
        switch label {
        case .vaultID: cache.vaultIDBytes
        case .relayToken: cache.relayTokenBytes
        case .bundleKey: cache.bundleKeyBytes
        case .peerAuth: cache.peerAuthBytes
        case .replica: cache.replicaBytes
        }
    }

    func derive(_ label: Label) -> SymmetricKey {
        switch label {
        case .bundleKey: cache.bundleKey
        case .peerAuth: cache.peerAuthKey
        case .replica: cache.replicaKey
        case .vaultID: SymmetricKey(data: cache.vaultIDBytes)
        case .relayToken: SymmetricKey(data: cache.relayTokenBytes)
        }
    }

    var bundleKey: SymmetricKey { cache.bundleKey }
    var peerAuthKey: SymmetricKey { cache.peerAuthKey }
    var replicaKey: SymmetricKey { cache.replicaKey }
    var vaultIDUTF8: Data { cache.vaultIDUTF8 }

    /// Öffentliche Tresor-ID (32 Hex). Der Relay adressiert damit das Durable Object.
    public var vaultID: String { cache.vaultID }

    /// Bearer-Token für Tell Relay (64 Hex). Der Server speichert nur `relayTokenSHA256`.
    public var relayToken: String { cache.relayToken }

    public var relayTokenSHA256: String { cache.relayTokenSHA256 }

    // MARK: BIP39

    /// 12 Wörter (BIP39 Englisch): 128 bit Wurzel + 4 bit SHA-256-Prüfsumme
    public var words: [String] {
        let checksum = Data(SHA256.hash(data: root))[0] >> 4
        var bits = [Bool]()
        for byte in root { for i in (0..<8).reversed() { bits.append((byte >> UInt8(i)) & 1 == 1) } }
        for i in (0..<4).reversed() { bits.append((checksum >> UInt8(i)) & 1 == 1) }
        return (0..<12).map { w in
            let index = bits[(w * 11)..<(w * 11 + 11)].reduce(0) { ($0 << 1) | ($1 ? 1 : 0) }
            return BIP39.words[index]
        }
    }

    public var phrase: String { words.joined(separator: " ") }

    /// Aus 12 Wörtern (Leerzeichen, Bindestriche oder Zeilen; Groß-/Kleinschreibung egal; eindeutige 4-Buchstaben-Präfixe
    /// genügen, wie bei BIP39 vorgesehen). Prüfsumme wird geprüft: Tippfehler fallen auf, statt einen fremden Tresor zu öffnen.
    public init(phrase: String) throws {
        let parts = phrase.precomposedStringWithCompatibilityMapping.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "," }).map(String.init)
        try self.init(words: parts)
    }

    public init(words: [String]) throws {
        guard words.count == 12 else { throw Failure.wrongWordCount(words.count) }
        var bits = [Bool]()
        for w in words {
            guard let index = BIP39.index(of: w) else { throw Failure.unknownWord(w) }
            for i in (0..<11).reversed() { bits.append((index >> i) & 1 == 1) }
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<128 where bits[i] { bytes[i / 8] |= 1 << UInt8(7 - i % 8) }
        let checksum = bits[128..<132].reduce(UInt8(0)) { ($0 << 1) | ($1 ? 1 : 0) }
        guard Data(SHA256.hash(data: Data(bytes)))[0] >> 4 == checksum else { throw Failure.checksum }
        try self.init(rootData: Data(bytes))
    }
}

// MARK: - Pairing per QR

/// Inhalt des 5-s-QR-Codes: `tell-sync://v1/<wort1-…-wort12>` (optional `?relay=<https-URL>` für einen eigenen Relay).
public struct SyncPairing: Sendable, Equatable {
    public static let scheme = "tell-sync"
    public var key: SyncKey
    public var relay: URL?

    public init(key: SyncKey, relay: URL? = nil) { self.key = key; self.relay = relay }

    public var uri: String {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "v1"
        c.path = "/" + key.words.joined(separator: "-")
        if let relay { c.queryItems = [URLQueryItem(name: "relay", value: relay.absoluteString)] }
        return c.string ?? ""
    }

    public init(uri: String) throws {
        guard let c = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == Self.scheme, c.host == "v1" else { throw SyncKey.Failure.invalidURI }
        key = try SyncKey(phrase: String(c.path.drop(while: { $0 == "/" })))
        if let r = c.queryItems?.first(where: { $0.name == "relay" })?.value {
            guard let url = URL(string: r), url.scheme == "https", url.host != nil else { throw SyncKey.Failure.invalidURI }
            relay = url
        } else {
            relay = nil
        }
    }
}

// MARK: - Wortliste

enum BIP39 {
    static let words: [String] = BIP39Wordlist.joined.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    private static let lookup: [String: Int] = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($1, $0) })
    private static let prefixes: [String: Int] = {
        var map: [String: Int] = [:]
        for (i, w) in words.enumerated() where w.count >= 4 { map[String(w.prefix(4))] = i }
        return map
    }()

    static func index(of word: String) -> Int? {
        if let i = lookup[word] { return i }
        guard word.count >= 4, let i = prefixes[String(word.prefix(4))], words[i].hasPrefix(word) else { return nil }
        return i
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}
