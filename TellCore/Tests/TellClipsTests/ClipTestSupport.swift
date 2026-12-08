import Foundation
@testable import TellClips
import TellCore

// Test-Hilfen für Fixtures ohne echte Aufnahme. Produktiv gibt es keinen Weg an `ClipExporter.export` vorbei.

extension ClipPackage {
    /// Vorlage einer fertigen Exportdatei in Fixtures (wie eine eigene `share-<uuid>.mp4` dieses Pakets)
    var shareURL: URL { url.appendingPathComponent("\(Self.sharePrefix)00000000-0000-0000-0000-000000000000.mp4") }
}

extension ClipStore {
    /// Fixture hat Video/Transkript nach `register` geschrieben: Siegel wie beim Aufnahmeende neu an den Inhalt binden
    func bindContentForTesting(_ package: ClipPackage) throws {
        try ClipProfileSeal.reseal(id: package.id, in: package.url, store: self)
    }
}

extension ClipExporter {
    /// Fertige MP4 als eigene Exportdatei übernehmen (Kopie als `share-<uuid>.mp4`, Hash wie beim echten Export).
    /// Lässt sich nicht kopieren (Ordner schreibgeschützt, Vorlage fehlt): die Vorlage selbst.
    static func adoptForTesting(_ mp4: URL, in package: ClipPackage) -> Result {
        let dest = package.url.appendingPathComponent("\(ClipPackage.sharePrefix)\(UUID().uuidString.lowercased()).mp4")
        let url = (try? FileManager.default.copyItem(at: mp4, to: dest)) != nil ? dest : mp4
        return Result(url: url, duration: package.manifest.trim.length, videoFrames: 0, zoomed: false,
                      sha256: ClipProfileSeal.sha256(of: url))
    }
}

extension ClipUploader {
    /// Wie die App: je Upload eine eigene Exportdatei (hier eine Kopie der Fixture-Vorlage `shareURL`)
    func upload(_ package: ClipPackage, store: ClipStore, onStep: @escaping @Sendable (Step) -> Void = { _ in }) async throws -> ClipShareLink {
        try await upload(package, export: ClipExporter.adoptForTesting(package.shareURL, in: package), store: store, onStep: onStep)
    }
}
