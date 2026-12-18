import Foundation

/// Shared App Group container (`group.app.usetell.tell`) for lightweight atomic JSON/spool files
/// shared between `TellIOS` and `TellKeyboard`. Never hosts SQLite in the keyboard extension (`D-017` S4).
nonisolated enum TellAppGroup {
    static let identifier = KeyboardBridge.appGroup

    static var containerURL: URL {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return url
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let fallback = base.appendingPathComponent("TellAppGroupFallback", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    /// One App Group store for this process, shared by TellIOS and TellKeyboard. Creating
    /// `UserDefaults(suiteName:)` on every poll hits `cfprefsd` at keyboard rate; every
    /// App Group settings type reuses this handle.
    nonisolated(unsafe) static let sharedGroupDefaults: UserDefaults? = UserDefaults(suiteName: identifier)

    static var defaults: UserDefaults {
        sharedGroupDefaults ?? .standard
    }
}

nonisolated extension JSONEncoder {
    static var tell: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

nonisolated extension JSONDecoder {
    static var tell: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
