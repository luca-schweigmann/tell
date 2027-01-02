import Foundation
import TellCore
import TellSync
import XCTest
@testable import SuperWispr

/// Sync-Fehler erscheinen als ruhige deutsche Sätze, nie als Rohtext mit Pfad, Adresse oder Typname.
@MainActor
final class SyncFailureTextTests: XCTestCase {
    private static let path = "/var/tmp/probe/tell.db", token = "geheim-4711"

    private func cocoa(_ code: CocoaError.Code, underlying: NSError? = nil) -> NSError {
        var info: [String: Any] = [NSFilePathErrorKey: Self.path, NSLocalizedDescriptionKey: "The file \(Self.path) couldn’t be opened."]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: NSCocoaErrorDomain, code: code.rawValue, userInfo: info)
    }
    private func posix(_ code: Int32) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    private func status(_ code: Int) -> NSError { NSError(domain: NSOSStatusErrorDomain, code: code) }

    /// Fehler und ein Wort, das im Text stehen muss
    private var known: [(Error, String)] {
        let network: [(Error, String)] = [
         (URLError(.notConnectedToInternet), "Internetverbindung"), (URLError(.timedOut), "nicht erreichbar"),
         (URLError(.cannotFindHost, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://relay.example/\(Self.token)"]), "nicht erreichbar"),
         (URLError(.serverCertificateUntrusted), "sichere Verbindung"), (URLError(.cancelled), "abgebrochen"), (CancellationError(), "abgebrochen"),
         (URLError(.badServerResponse), "unerwartet geantwortet")]
        let transport: [(Error, String)] = [
         (SyncTransportError.unauthorized, "abgelehnt"), (SyncTransportError.forbidden, "abgelehnt"),
         (SyncTransportError.quotaExceeded, "voll"), (SyncTransportError.tooLarge, "zu groß"),
         (SyncTransportError.conflict, "anderes Gerät"), (SyncTransportError.http(503), "nicht erreichbar"),
         (SyncTransportError.http(418), "unerwartet geantwortet"), (SyncTransportError.notFound, "unerwartet geantwortet"),
         (SyncTransportError.invalidResponse, "unerwartet geantwortet")]
        let vault: [(Error, String)] = [
         (TellSyncStore.Failure.notEnabled, "nicht eingerichtet"), (TellSyncStore.Failure.writeFailed, "nicht speichern"),
         (TellSyncStore.Failure.unreadableKey, "nicht lesbar"), (TellSyncStore.Failure.vaultChangeUnresolved, "Schlüsselwechsel"),
         (TellSyncStore.Failure.syncInProgress, "läuft gerade"), (TellSyncStore.Failure.rotationInProgress, "läuft gerade"),
         (TellSyncStore.Failure.privacyBlocked, "Geschützte Daten")]
        let data: [(Error, String)] = [
         (SyncEnvelope.Failure.tampered, "nicht lesen"), (SyncEnvelope.Failure.tooLarge, "zu groß"),
         (SyncEngine.Failure.snapshotVerificationFailed, "nicht vollständig"),
         (SyncDatabaseBridge.Failure.unreadableSnapshotElement(Self.token), "nicht lesen"),
         (SyncDatabaseBridge.Failure.protectedDatabase, "Geschützte Daten"),
         (TellDatabase.Failure.open("unable to open \(Self.path)"), "nicht lesen"), (TellDatabase.Failure.sql(Self.token), "nicht lesen"),
         (LocalGlossaryStore.SyncFailure.readFailed, "nicht lesen"), (LocalGlossaryStore.SyncFailure.writeFailed, "nicht speichern"),
         (SnippetStore.SyncFailure.readFailed, "nicht lesen"), (SnippetStore.SyncFailure.writeFailed, "nicht speichern"),
         (FolderSyncTransport.Failure.notRegularFile, "Sync-Ordner"), (SyncKey.Failure.invalidRoot, "Schlüssel"),
         (SyncReplica.Refusal.protectedProfile, "Geschützte Daten")]
        let system: [(Error, String)] = [
         (cocoa(.fileWriteOutOfSpace), "kein Speicherplatz"), (cocoa(.fileWriteNoPermission), "Zugriffsrechte"),
         (cocoa(.fileReadNoPermission), "Zugriffsrechte"), (cocoa(.fileReadNoSuchFile), "fehlt"),
         (cocoa(.fileReadUnknown), "nicht lesen"), (cocoa(.fileWriteUnknown), "nicht speichern"),
         (cocoa(.fileWriteUnknown, underlying: posix(ENOSPC)), "kein Speicherplatz"),
         (cocoa(.fileReadUnknown, underlying: posix(EACCES)), "Zugriffsrechte"),
         (POSIXError(.EACCES), "Zugriffsrechte"), (posix(ECONNREFUSED), "nicht erreichbar"), (posix(ENETDOWN), "Internetverbindung"),
         (status(-25_308), "Schlüsselbund"), (status(-25_293), "Schlüsselbund"), (status(-34_018), "Schlüsselbund")]
        return network + transport + vault + data + system
    }

    private func assertCalm(_ text: String, _ error: Error) {
        for raw in [Self.path, Self.token, "/", "://", "—", "–", "Error", "error", "couldn", "Failure", "Domain", "TellSync", "errSec"] {
            XCTAssertFalse(text.contains(raw), "„\(raw)“ steht in „\(text)“ für \(error)")
        }
        XCTAssertNotEqual(text, error.localizedDescription)
        XCTAssertTrue(text.hasSuffix("."), text)
        XCTAssertLessThan(text.count, 130, text)
    }

    func testKnownFailuresAreCalmGermanSentences() {
        for (error, word) in known {
            let text = DeviceSync.failureMessage(error)
            XCTAssertTrue(text.contains(word), "„\(word)“ fehlt in „\(text)“ für \(error)")
            assertCalm(text, error)
        }
    }

    func testUnknownFailureNeverShowsItsRawText() {
        let raw = NSError(domain: "com.example.\(Self.token)", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "Failure at \(Self.path) with \(Self.token)"])
        let text = DeviceSync.failureMessage(raw)
        assertCalm(text, raw)
        XCTAssertTrue(text.contains("unerwarteter Fehler"), text)
        // fremde OSStatus-Werte sind kein Schlüsselbund-Problem
        XCTAssertEqual(DeviceSync.failureMessage(status(-50)), text)
    }

    /// Echter Weg: Die Datenbank lässt sich nicht öffnen, die Statuszeile bleibt trotzdem frei von Rohtext.
    func testUnreadableDatabaseShowsGermanStatus() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-sync-text-\(UUID().uuidString)", isDirectory: true)
        let suite = "sync-text-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let database = root.appendingPathComponent("data/\(TellDatabase.standardFileName)", isDirectory: true)
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        let sync = DeviceSync(home: root, folder: .some(nil), relay: .some(nil), device: "probe", defaults: defaults,
                              glossary: LocalGlossaryStore(url: root.appendingPathComponent("data/glossary.json")),
                              snippets: SnippetStore(url: root.appendingPathComponent("snippets/snippets.json"), device: "probe"),
                              settings: Settings(defaults: defaults), scheduleInitialSync: false)
        _ = await sync.createKey()
        _ = await sync.syncNow()
        guard case .failed(let text) = sync.phase else { return XCTFail("erwartete Fehler, war \(sync.phase)") }
        XCTAssertTrue(text.contains("nicht lesen"), text)
        XCTAssertEqual(sync.statusLine, "Abgleich fehlgeschlagen: \(text)")
        assertCalm(text, TellDatabase.Failure.open(database.path))
    }
}
