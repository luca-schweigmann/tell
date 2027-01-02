import Foundation
import TellCore

enum LocalFiles {
    /// Ton, Meetings, Tresorschlüssel und alles aus „Nur auf diesem Mac“ gehören in kein Backup. Der normale Verlauf
    /// bleibt drin (kein Diktat geht verloren), ebenso `sync/sharing.json` mit den Datenschutz-Sperren.
    /// Läuft beim Start und nach jedem Diktat: holt die Kennung für Dateien älterer Versionen und das rotierende
    /// Latenzlog nach. Aufnahmen, Geräteverlauf, Meetings und Tresorschlüssel bekommen sie schon beim Anlegen.
    static func keepOutOfBackup(home: URL = TellHome.url, latencyLog: URL = LatencyLog.url) {
        for path in ["data/recordings", "data/device-recordings", "data/device-history.db", "data/device-history.db-wal",
                     "data/device-history.db-shm", "data/device-dictations.jsonl", "data/meetings", "sync/sync.key"] {
            BackupExclusion.apply(to: home.appendingPathComponent(path))
        }
        BackupExclusion.apply(to: latencyLog)
    }
}
