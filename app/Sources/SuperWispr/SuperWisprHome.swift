import Foundation
import TellCore

/// Feste Orte von SuperWispr. Alles liegt auf der internen SSD unter
/// `~/Library/Application Support/SuperWispr/` (Override: `SUPERWISPR_HOME`), nie auf einer externen Platte:
/// macOS fragt sonst bei jedem Start „Wechseldatenträger“ und die Erkennung fällt auf Whisper zurück.
enum SuperWisprHome {
    /// Standard: Parakeet Ultra (test400 auf Lucas Stimme: WER 5,6 % statt 11,1 % bei gleicher Latenz). v3 bleibt Rückfall,
    /// falls der Ultra-Ordner fehlt. Override zum Messen: `SUPERWISPR_ASR_MODEL=<Ordnername>`.
    static let asrModelPreference = ["parakeet-ultra", "parakeet-tdt-0.6b-v3"]
    static let ctcModelName = "parakeet-ctc-110m-coreml"

    /// Gleicher Ort wie `TellHome.url` (TellCore), damit Glossar, Spool und Verlauf in App und Kern übereinstimmen.
    static var url: URL { TellHome.url }

    static var models: URL { url.appendingPathComponent("models", isDirectory: true) }
    /// Alle Modellordner in Wunschreihenfolge (Override zuerst).
    static var asrModelDirs: [URL] {
        let env = ProcessInfo.processInfo.environment["SUPERWISPR_ASR_MODEL"].flatMap { $0.isEmpty ? nil : [$0] } ?? []
        return (env + asrModelPreference).map { models.appendingPathComponent($0, isDirectory: true) }
    }
    /// Nur vollständige Ordner (alle Pflichtdateien da); `LocalSTT.loadPreferred` probiert sie der Reihe nach.
    static func completeModelDirs(_ dirs: [URL]) -> [URL] { dirs.filter { LocalSTT.missingFiles(in: $0).isEmpty } }
    static var asrModelCandidates: [URL] { completeModelDirs(asrModelDirs) }
    static var asrModelDir: URL { asrModelCandidates.first ?? asrModelDirs[0] }
    static var ctcModelDir: URL { models.appendingPathComponent(ctcModelName, isDirectory: true) }

    /// `--model-dir` akzeptiert einen Ordnernamen unter `<home>/models` (z. B. `parakeet-ultra`) oder einen Pfad.
    static func resolveModelDir(_ arg: String?) -> URL {
        guard let arg, !arg.isEmpty else { return asrModelDir }
        if arg.contains("/") || arg.hasPrefix("~") {
            return URL(fileURLWithPath: (arg as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        return models.appendingPathComponent(arg, isDirectory: true)
    }

    /// true = Pfad liegt auf einem internen, nicht entfernbaren Datenträger (kein „Wechseldatenträger“-Dialog).
    static func isInternal(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath()
        if path.path.hasPrefix("/Volumes/") { return false }
        let v = try? path.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey])
        return (v?.volumeIsInternal ?? true) && !(v?.volumeIsRemovable ?? false)
    }

    /// Wert eines `--flag <wert>`-Arguments.
    static func arg(_ flag: String, in args: [String] = CommandLine.arguments) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// Eine Zeile pro Begriff; leere Zeilen und `#`-Kommentare werden übersprungen.
    static func readTerms(_ path: String) throws -> [String] {
        try String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}
