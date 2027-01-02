import Foundation

/// Bleibt auf diesem Gerät: Datei oder Ordner samt Inhalt aus Time Machine und iCloud-Backup heraushalten.
public enum BackupExclusion {
    /// So gut es geht. Die Kennung hängt an der Datei und geht verloren, sobald sie ersetzt oder neu angelegt wird.
    public static func apply(to url: URL) {
        try? require(on: url)
    }

    /// Wirft, wenn die Kennung danach nicht nachweislich sitzt. Für alles, was sonst nicht geschrieben werden darf.
    public static func require(on url: URL) throws {
        guard (try? isExcluded(url)) != true else { return }
        var file = URL(fileURLWithPath: url.path)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try file.setResourceValues(excluded)
        guard try isExcluded(url) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Frische URL: `URL` merkt sich Ressourcenwerte über ein Umbenennen hinweg.
    private static func isExcluded(_ url: URL) throws -> Bool {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }
}
