import CryptoKit
import Foundation
import Security

/// Woher der 256-bit-Schlüssel des Journals kommt. Produktiv: Schlüsselbund (`KeychainJournalKey`), Tests: im Speicher.
public protocol JournalKeyStore: Sendable {
    /// Liefert den Schlüssel; legt ihn beim ersten Aufruf an. nil = Schlüssel nicht verfügbar (dann wird nichts geschrieben).
    func key() -> SymmetricKey?
}

/// Schlüssel nur im Speicher (Tests, Selftest, Render).
public final class InMemoryJournalKey: JournalKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SymmetricKey?
    public init(_ key: SymmetricKey = SymmetricKey(size: .bits256)) { stored = key }
    public func key() -> SymmetricKey? { lock.withLock { stored } }
    /// Simuliert einen verlorenen oder gesperrten Schlüsselbund
    public func revoke() { lock.withLock { stored = nil } }
}

/// Schlüssel im Login-Schlüsselbund des Nutzers (`kSecClassGenericPassword`), nur auf diesem Gerät
/// (`…ThisDeviceOnly`, nie iCloud-Schlüsselbund, kein Backup-Export). Die CLI und `tell-mcp` lesen denselben Eintrag;
/// Nur interaktive Clients dürfen macOS nach der Freigabe fragen.
public struct KeychainJournalKey: JournalKeyStore {
    public static let defaultService = "de.lucaschweigmann.tell.journal"
    public let service: String
    public let account: String

    private let allowInteraction: Bool

    public init(service: String = KeychainJournalKey.defaultService, account: String = "meetings-v1",
                allowInteraction: Bool = true) {
        self.allowInteraction = allowInteraction
        self.service = service; self.account = account
    }

    private var query: [String: Any] {
        var attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                         kSecAttrService as String: service, kSecAttrAccount as String: account]
        if !allowInteraction { attributes[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        return attributes
    }

    /// Die App schreibt jede Sekunde. Der Server muss eine spätere Sperre auch nach einem erfolgreichen Zugriff sehen.
    private static let cache = KeyCache()
    final class KeyCache: @unchecked Sendable {
        let lock = NSLock()
        var keys: [String: SymmetricKey] = [:]
    }

    public func key() -> SymmetricKey? {
        let id = "\(service)|\(account)"
        if allowInteraction, let k = Self.cache.lock.withLock({ Self.cache.keys[id] }) { return k }
        guard let k = loadOrCreate(read: read, add: { SecItemAdd($0 as CFDictionary, nil) }) else { return nil }
        if allowInteraction { Self.cache.lock.withLock { Self.cache.keys[id] = k } }
        return k
    }

    func loadOrCreate(read: ([String: Any]) -> (OSStatus, Data?), add insert: ([String: Any]) -> OSStatus) -> SymmetricKey? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        func existing(_ result: (OSStatus, Data?)) -> SymmetricKey? {
            guard result.0 == errSecSuccess, let data = result.1, data.count == 32 else { return nil }
            return SymmetricKey(data: data)
        }
        let result = read(lookup)
        guard result.0 == errSecItemNotFound else { return existing(result) }
        let fresh = SymmetricKey(size: .bits256)
        var add = query
        add[kSecValueData as String] = fresh.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        add[kSecAttrLabel as String] = "Tell Meetings Journal"
        let status = insert(add)
        if status == errSecDuplicateItem { return existing(read(lookup)) }   // anderer Prozess war schneller
        return status == errSecSuccess ? fresh : nil
    }

    private func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status, out as? Data)
    }
}

/// AES-256-GCM-Hülle für Journal-Dateien. Format: 4 Byte Magic `TJ1\0` + CryptoKit `combined` (Nonce ‖ Chiffrat ‖ Tag).
/// Die Datei-ID geht als zusätzliche authentifizierte Daten ein: Eine Datei unter fremdem Namen (vertauscht, kopiert)
/// lässt sich nicht öffnen.
public struct JournalCipher: Sendable {
    public static let magic = Data([0x54, 0x4A, 0x31, 0x00])   // "TJ1\0"
    public let keys: any JournalKeyStore

    public init(keys: any JournalKeyStore) { self.keys = keys }

    public enum Failure: Error, Equatable { case keyUnavailable, notSealed, tampered }

    public func seal(_ plain: Data, id: String) throws -> Data {
        guard let k = keys.key() else { throw Failure.keyUnavailable }
        let box = try AES.GCM.seal(plain, using: k, authenticating: Data(id.utf8))
        guard let combined = box.combined else { throw Failure.tampered }
        return Self.magic + combined
    }

    public func open(_ sealed: Data, id: String) throws -> Data {
        guard Self.isSealed(sealed) else { throw Failure.notSealed }
        guard let k = keys.key() else { throw Failure.keyUnavailable }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(Self.magic.count))
            return try AES.GCM.open(box, using: k, authenticating: Data(id.utf8))
        } catch { throw Failure.tampered }
    }

    public static func isSealed(_ d: Data) -> Bool { d.count > magic.count + 28 && d.prefix(magic.count) == magic }
}

/// Speicherplatz-Wächter (Reliability P0 #8): unter 2 GB am tatsächlichen Zielvolume warnen, unter der Reserve für den
/// Journalabschluss keine Audiodateien mehr schreiben. Unbekannte Kapazität bleibt unbekannt (nie „ok“ geraten).
public enum DiskSpace {
    public static let warnBelow: Int64 = 2_000_000_000
    /// Reserve, die für Journal und sauberen Abschluss frei bleiben muss
    public static let reserve: Int64 = 200_000_000

    public enum State: Sendable, Equatable {
        case ok(Int64)
        /// unter 2 GB: warnen, weiter aufnehmen
        case low(Int64)
        /// unter der Reserve: Audio anhalten, Text weiter sichern
        case critical(Int64)
        case unknown
    }

    public static func evaluate(_ free: Int64?) -> State {
        guard let f = free, f >= 0 else { return .unknown }
        if f < reserve { return .critical(f) }
        if f < warnBelow { return .low(f) }
        return .ok(f)
    }

    /// Freier Platz am Volume von `url` (der Ordner muss nicht existieren, es zählt der nächste vorhandene Elternordner).
    public static func free(at url: URL) -> Int64? {
        var u = url.standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: u.path), u.pathComponents.count > 1 { u.deleteLastPathComponent() }
        let available = try? u.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        #if os(macOS) || os(iOS)
        if let available, case .ok = evaluate(Int64(available)) { return Int64(available) }
        if let v = try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let c = v.volumeAvailableCapacityForImportantUsage, c > 0 { return c }
        #endif
        return available.map { Int64($0) }
    }

    /// „noch 1,8 GB“ (deutsches Komma, eine Nachkommastelle)
    public static func label(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb < 1 { return "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
        return String(format: "%.1f GB", gb).replacingOccurrences(of: ".", with: ",")
    }

    /// Satz für die Kopfleiste, nil = nichts zu sagen
    public static func notice(_ s: State, recordingAudio: Bool) -> String? {
        switch s {
        case .ok: return nil
        case .unknown: return recordingAudio ? "Freier Speicher unbekannt" : nil
        case .low(let b): return "Speicher knapp, noch \(label(b))"
        case .critical(let b):
            return recordingAudio ? "Speicher fast voll (\(label(b))), Audio angehalten, Text wird weiter gesichert" : "Speicher fast voll, noch \(label(b))"
        }
    }
}
