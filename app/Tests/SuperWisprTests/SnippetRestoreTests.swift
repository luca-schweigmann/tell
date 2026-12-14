import Foundation
import Testing
@testable import SuperWispr

@Suite struct SnippetRestoreTests {
    /// Exportieren, aus Versehen löschen, Datei importieren: Das Snippet muss wieder da sein (genau einmal).
    @Test func exportedSnippetComesBackAfterDeleting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snippets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnippetStore(url: dir.appendingPathComponent("snippets.json"), device: "test")
        guard case .added(let sn) = store.upsert(trigger: "meine adresse", text: "Musterweg 1") else { Issue.record("nicht angelegt"); return }
        let backup = try #require(SnippetStore.exportData(store.load()).flatMap(SnippetStore.parse))

        #expect(store.remove(id: sn.id) && store.active.isEmpty)
        #expect(store.merge(backup).added == 1)
        #expect(store.active.map(\.text) == ["Musterweg 1"])
        #expect(store.merge(backup).isEmpty)

        // inzwischen neu angelegt und geändert: die alte Sicherung macht kein Doppel daraus
        store.remove(id: sn.id)
        store.upsert(trigger: "Meine Adresse", text: "Neuweg 2")
        store.merge(backup)
        #expect(store.active.map(\.text) == ["Neuweg 2"])
    }
}
