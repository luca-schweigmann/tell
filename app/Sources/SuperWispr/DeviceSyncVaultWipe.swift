import Foundation

/// Auftrag für einen alten Tresor, der nach einem Schlüsselwechsel noch auf einem Transport geleert werden muss.
/// Überlebt einen Neustart, bis jeder alte Transport bestätigt leer ist. Die alte Schlüsselwurzel liegt genauso
/// geschützt wie `sync.key` selbst: atomar in einer 0600-Datei im 0700-Sync-Ordner, niemals im Klartext-Log.
struct PendingVaultWipe: Codable, Equatable, Sendable {
    enum RemoteKind: String, Codable, Sendable {
        case relay
        case folder
    }

    /// Beschreibt genau den Transport, auf dem der alte Tresor lag, damit ein später geänderter Relay oder Ordner
    /// den alten Tresor nicht verfehlt.
    struct Remote: Codable, Equatable, Sendable {
        var kind: RemoteKind
        var location: String

        init(kind: RemoteKind, location: String) {
            self.kind = kind
            self.location = location
        }
    }

    var id: String
    var oldKeyRoot: Data
    var vaultPrefix: String
    var remotes: [Remote]
}

/// Kleiner sicherer Speicher für die Auftragsliste. `nil` heißt nur „nicht vorhanden“; jeder andere Lesefehler wirft,
/// damit eine unlesbare Liste niemals still überschrieben wird.
protocol PendingVaultWipeStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data?) throws
}

/// Persistenter Speicher neben `sync.key` (gleicher Ordner, 0700; Datei 0600; atomarer Tausch über eine Temp-Datei).
/// Andere Fehler als „Datei fehlt“ werfen und landen sichtbar im Sync-Status.
struct FilePendingVaultWipeStore: PendingVaultWipeStore {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func read() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            let ns = error as NSError
            let missing = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError)
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
            if missing { return nil }
            throw error
        }
    }

    func write(_ data: Data?) throws {
        guard let data else {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                let ns = error as NSError
                let missing = (ns.domain == NSCocoaErrorDomain
                    && (ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError))
                    || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
                if !missing { throw error }
            }
            return
        }
        try Self.atomicWrite(data, to: url)
    }

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(tmp.path, url.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
        chmod(url.path, 0o600)
    }
}
