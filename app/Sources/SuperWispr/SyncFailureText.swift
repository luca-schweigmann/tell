import Foundation
import TellCore
import TellSync

/// Sichtbare Texte für gescheiterten Abgleich und gescheitertes Einschalten. Rohtexte des Systems nennen Pfade, Adressen oder
/// englische Fehlernamen. Sie erscheinen nie, ins Protokoll kommen nur Domain und Code.
extension DeviceSync {
    nonisolated static func failureMessage(_ error: Error) -> String {
        let ns = error as NSError
        NSLog("Tell: Sync-Fehler %@ %ld", ns.domain, ns.code)
        return knownFailure(error) ?? systemFailure(ns) ?? FailureText.unknown
    }

    private enum FailureText {
        static let unknown = "Ein unerwarteter Fehler ist aufgetreten. Bitte versuche es noch einmal."
        static let busy = "Es läuft gerade noch ein Abgleich. Bitte warte kurz und versuche es noch einmal."
        static let cancelled = "Der Vorgang wurde abgebrochen."
        static let protected = "Geschützte Daten bleiben auf diesem Mac. Der Abgleich wurde deshalb angehalten."
        static let tooLarge = "Ein Eintrag ist zu groß für den Abgleich."
        static let unreadableRemote = "Daten aus dem Abgleich ließen sich nicht lesen. Bitte versuche es noch einmal."
        static let unreadableLocal = "Tell konnte die Daten auf diesem Mac nicht lesen. Bitte starte Tell neu und versuche es noch einmal."
        static let unwritable = "Tell konnte auf diesem Mac nicht speichern. Bitte prüfe den freien Speicherplatz."
        static let diskFull = "Auf diesem Mac ist kein Speicherplatz mehr frei."
        static let noAccess = "Tell darf nicht auf den Speicherort zugreifen. Bitte prüfe die Zugriffsrechte."
        static let missing = "Eine Datei für den Abgleich fehlt. Bitte versuche es noch einmal."
        static let keychain = "Der Schlüsselbund hat den Zugriff nicht freigegeben. Bitte entsperre deinen Mac und versuche es noch einmal."
        static let offline = "Es besteht keine Internetverbindung. Bitte prüfe dein Netzwerk."
        static let unreachable = "Der Sync-Server ist gerade nicht erreichbar. Bitte versuche es später noch einmal."
        static let insecure = "Es kam keine sichere Verbindung zum Sync-Server zustande."
        static let denied = "Der Sync-Server hat den Zugriff abgelehnt. Bitte kopple dieses Gerät neu."
        static let serverFull = "Der Speicher auf dem Sync-Server ist voll."
        static let badAnswer = "Der Sync-Server hat unerwartet geantwortet. Bitte versuche es später noch einmal."
    }

    /// Eigene Fehlertypen. Alle Fälle stehen einzeln da: Ein neuer Fall bricht den Bau, statt still beim Rohtext zu landen.
    nonisolated private static func knownFailure(_ error: Error) -> String? {
        switch error {
        case is CancellationError: return FailureText.cancelled
        case let e as TellSyncStore.Failure:
            switch e {
            case .notEnabled: return "Der Geräte-Sync ist auf diesem Mac nicht eingerichtet."
            case .writeFailed: return FailureText.unwritable
            case .unreadableKey: return "Der Sync-Stand auf diesem Mac ist nicht lesbar. Bitte trenne den Sync auf diesem Mac und kopple neu."
            case .vaultChangeUnresolved: return "Der letzte Schlüsselwechsel ist noch nicht abgeschlossen. Bitte starte Tell neu und versuche es noch einmal."
            case .rotationInProgress, .syncInProgress: return FailureText.busy
            case .rotationVerificationFailed: return "Der neue Tresor ließ sich nicht vollständig prüfen. Bitte versuche es noch einmal."
            case .privacyBlocked: return FailureText.protected
            case .invalidRemoteID: return FailureText.unknown
            }
        case let e as SyncTransportError:
            switch e {
            case .unauthorized, .forbidden: return FailureText.denied
            case .tooLarge: return FailureText.tooLarge
            case .quotaExceeded: return FailureText.serverFull
            case .conflict: return "Ein anderes Gerät gleicht gerade ab. Bitte versuche es noch einmal."
            case .http(let status): return status >= 500 || status == 429 ? FailureText.unreachable : FailureText.badAnswer
            case .notFound, .invalidResponse: return FailureText.badAnswer
            case .invalidName, .unsealed: return FailureText.unknown
            }
        case let e as SyncEnvelope.Failure:
            switch e {
            case .malformed, .tampered, .invalidRecords: return FailureText.unreadableRemote
            case .tooLarge: return FailureText.tooLarge
            }
        case let e as SyncEngine.Failure:
            switch e {
            case .unreadableRecord, .unencodableRecord: return FailureText.unreadableLocal
            case .snapshotVerificationFailed: return "Der Abgleich ließ sich nicht vollständig prüfen. Bitte versuche es noch einmal."
            }
        case let e as SyncReplica.Refusal:
            switch e {
            case .protectedProfile: return FailureText.protected
            case .clockExhausted: return FailureText.unknown
            }
        case let e as SyncDatabaseBridge.Failure:
            switch e {
            case .protectedDatabase: return FailureText.protected
            case .unreadableSnapshotElement: return FailureText.unreadableLocal
            }
        case let e as TellDatabase.Failure:
            switch e {
            case .protectedFromSync, .protectedProfile: return FailureText.protected
            case .open, .sql, .wrongFileName, .wrongKind: return FailureText.unreadableLocal
            }
        case let e as LocalGlossaryStore.SyncFailure:
            switch e {
            case .readFailed: return FailureText.unreadableLocal
            case .writeFailed: return FailureText.unwritable
            }
        case let e as SnippetStore.SyncFailure:
            switch e {
            case .readFailed: return FailureText.unreadableLocal
            case .writeFailed: return FailureText.unwritable
            }
        case let e as FolderSyncTransport.Failure:
            switch e {
            case .tooLarge: return FailureText.tooLarge
            case .invalidName, .notRegularFile: return "Im Sync-Ordner liegt eine Datei, die Tell nicht lesen kann."
            }
        case is SyncKey.Failure: return "Der Schlüssel ist ungültig. Bitte prüfe deine 12 Wörter."
        default: return nil
        }
    }

    /// Netz, Dateien und Schlüsselbund. Nennt der äußere Fehler nichts Genaues, zählt der zugrunde liegende (`depth` begrenzt).
    nonisolated private static func systemFailure(_ e: NSError, depth: Int = 0) -> String? {
        if let exact = exactSystemFailure(e) { return exact }
        if depth < 4, let inner = e.userInfo[NSUnderlyingErrorKey] as? NSError,
           let text = systemFailure(inner, depth: depth + 1) { return text }
        switch e.domain {
        case NSURLErrorDomain: return FailureText.unreachable
        case NSCocoaErrorDomain where (256..<512).contains(e.code): return FailureText.unreadableLocal
        case NSCocoaErrorDomain where (512..<1024).contains(e.code): return FailureText.unwritable
        default: return nil
        }
    }

    nonisolated private static func exactSystemFailure(_ e: NSError) -> String? {
        switch e.domain {
        case NSURLErrorDomain:
            switch URLError.Code(rawValue: e.code) {
            case .cancelled: return FailureText.cancelled
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return FailureText.offline
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired: return FailureText.insecure
            case .userAuthenticationRequired: return FailureText.denied
            case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData: return FailureText.badAnswer
            default: return nil
            }
        case NSCocoaErrorDomain:
            switch CocoaError.Code(rawValue: e.code) {
            case .userCancelled: return FailureText.cancelled
            case .fileWriteOutOfSpace: return FailureText.diskFull
            case .fileReadNoPermission, .fileWriteNoPermission, .fileWriteVolumeReadOnly: return FailureText.noAccess
            case .fileNoSuchFile, .fileReadNoSuchFile: return FailureText.missing
            case .fileReadCorruptFile, .coderReadCorrupt, .coderValueNotFound, .propertyListReadCorrupt: return FailureText.unreadableLocal
            default: return nil
            }
        case NSPOSIXErrorDomain:
            switch Int32(truncatingIfNeeded: e.code) {
            case ENOSPC, EDQUOT: return FailureText.diskFull
            case EACCES, EPERM, EROFS: return FailureText.noAccess
            case ENOENT: return FailureText.missing
            case ECANCELED: return FailureText.cancelled
            case ENETDOWN, ENETUNREACH: return FailureText.offline
            case ECONNREFUSED, ECONNRESET, ECONNABORTED, EHOSTUNREACH, EHOSTDOWN, ETIMEDOUT, ENOTCONN, EPIPE: return FailureText.unreachable
            case EIO, EMFILE, ENFILE: return FailureText.unreadableLocal
            default: return nil
            }
        case NSOSStatusErrorDomain:
            // Security.framework: Schlüsselbund −25240 bis −25330, abgebrochen −128, fehlende Berechtigung −34018
            return (-25_330 ... -25_240).contains(e.code) || e.code == -128 || e.code == -34_018 ? FailureText.keychain : nil
        default: return nil
        }
    }
}
