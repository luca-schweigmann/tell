import Foundation
import Testing
@testable import TellCore

@Suite("Custom-Vocabulary")
struct CustomVocabularyTests {
    private static let domainVocabulary = CustomVocabulary(entries: [
        .init(term: "POINT"),
        .init(term: "Miro"),
        .init(term: "Nordmann", spoken: ["nord mann"]),
        .init(term: "GBrain", spoken: ["g brain"]),
        .init(term: "T3 Code"),
        .init(term: "pstack", spoken: ["p-sack"]),
        .init(term: "SuperWispr", spoken: ["super wisper"]),
        .init(term: "Tell"),
        .init(term: "voice-mlrun", spoken: ["voice ml run"])
    ])

    @Test func exactDomainAndAgentTerms() {
        let vocabulary = Self.domainVocabulary
        let mixed = "Frag point zu miro und gbrain über t3 code, p-sack, super wisper, tell und voice ml run."
        let canonical = "Frag POINT zu Miro und GBrain über T3 Code, pstack, SuperWispr, Tell und voice-mlrun."

        #expect(vocabulary.apply(to: mixed) == canonical)
        #expect(LocalPostprocess.process(mixed, vocabulary: vocabulary) == canonical)
        #expect(vocabulary.apply(to: "nordmann und nord mann") == "Nordmann und Nordmann")
        #expect(vocabulary.exactMappings["point"] == "POINT")
        #expect(vocabulary.exactMappings["p-sack"] == "pstack")
    }

    @Test func normalGermanWordsAndWordPartsStayUntouched() {
        let vocabulary = Self.domainVocabulary
        let clean = "Wir haben heute einen Punkt erreicht, den Motor gestartet und das Gehirn benutzt."
        #expect(vocabulary.apply(to: clean) == clean)
        #expect(LocalPostprocess.process(clean, vocabulary: vocabulary) == clean)

        let parts = "pointer appointment PointCloud Sack p-sackung"
        #expect(vocabulary.apply(to: parts) == parts)
        #expect(LocalPostprocess.process(parts, vocabulary: vocabulary) == parts)
    }

    @Test func longerPhrasesWinDeterministically() {
        let vocabulary = CustomVocabulary(entries: [
            .init(term: "Code"),
            .init(term: "T3"),
            .init(term: "T3 Code")
        ])
        #expect(vocabulary.apply(to: "t3 code") == "T3 Code")
        #expect(vocabulary.apply(to: "t3 und code") == "T3 und Code")
        #expect(LocalPostprocess.process("t3 code", vocabulary: vocabulary) == "T3 Code")
    }

    @Test func normalizationDedupAndSorting() throws {
        let vocabulary = CustomVocabulary(entries: [
            .init(term: "POINT", spoken: ["  point   cloud ", "p-punkt", "P-Punkt"]),
            .init(term: "GBrain", spoken: ["G  Brain", "g brain"]),
            .init(term: "Miro"),
            .init(term: "   "),
            .init(term: "POINT", spoken: ["p-punkt", "punkt gesprochen"]),
            .init(term: String(repeating: "x", count: LocalGlossaryStore.maxTermLength + 1)),
            .init(term: "Zeile\nkaputt")
        ])
        #expect(vocabulary.terms == ["GBrain", "Miro", "POINT"])
        let gbrain = try #require(vocabulary.entries.first(where: { $0.term == "GBrain" }))
        #expect(gbrain.spoken == ["g brain"])
        let point = try #require(vocabulary.entries.first(where: { $0.term == "POINT" }))
        #expect(point.spoken == ["p-punkt", "point cloud", "punkt gesprochen"])
    }

    @Test func roundTripPersistenceAndFileStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-vocab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("data/vocabulary.json")
        let store = CustomVocabularyStore(url: file)
        #expect(store.load().isEmpty)

        let original = CustomVocabulary(entries: [
            .init(term: "Miro"),
            .init(term: "pstack", spoken: ["p-sack"]),
            .init(term: "POINT", spoken: ["point gesprochen"])
        ])
        #expect(store.save(original))
        #expect(store.load() == original)

        let data = try #require(store.exportData())
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"format\" : \"tell-custom-vocabulary\""))
        #expect(text.contains("\"entries\""))
        #expect(text.hasSuffix("\n"))
        #expect(CustomVocabulary.parse(data) == original)
        #expect(CustomVocabulary.parse(Data("kaputt".utf8)) == nil)

        let mode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let broken = dir.appendingPathComponent("broken/vocabulary.json")
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kein json".utf8).write(to: broken)
        #expect(CustomVocabularyStore(url: broken).load().isEmpty)
    }

    @Test func legacyGlossaryParseAndMergeKeepsExistingWins() throws {
        let legacy = Data(#"{"terms":["POINT","T3 Code"],"aliases":{"p-sack":"pstack","g brain":"GBrain"}}"#.utf8)
        let parsed = try #require(CustomVocabulary.parse(legacy))
        #expect(parsed.terms == ["GBrain", "POINT", "pstack", "T3 Code"])
        #expect(parsed.aliases == ["g brain": "GBrain", "p-sack": "pstack"])

        var current = CustomVocabulary(entries: [
            .init(term: "POINT"),
            .init(term: "Miro", spoken: ["miro gesprochen"])
        ])
        let first = current.merge(parsed)
        #expect(first.addedTerms == 3)
        #expect(first.addedSpoken == 2)
        #expect(first.skipped == 1)
        #expect(current.terms == ["GBrain", "Miro", "POINT", "pstack", "T3 Code"])
        #expect(current.aliases == ["g brain": "GBrain", "miro gesprochen": "Miro", "p-sack": "pstack"])

        let conflict = CustomVocabulary(entries: [
            .init(term: "POINT", spoken: ["p-sack", "neu alias"]),
            .init(term: "Tell")
        ])
        let second = current.merge(conflict)
        #expect(second.addedTerms == 1)
        #expect(second.addedSpoken == 1)
        #expect(second.skipped == 2)
        #expect(current.aliases["p-sack"] == "pstack")
        #expect(current.aliases["neu alias"] == "POINT")
    }

    @Test func fileImportMergesIdempotently() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-vocab-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CustomVocabularyStore(url: dir.appendingPathComponent("data/vocabulary.json"))
        let data = Data(#"{"format":"tell-custom-vocabulary","version":1,"entries":[{"term":"POINT","spoken":["point gesprochen"]},{"term":"pstack","spoken":["p-sack"]}]}"#.utf8)

        let result = try #require(store.importData(data))
        #expect(result.addedTerms == 2)
        #expect(result.addedSpoken == 2)
        #expect(store.load().terms == ["POINT", "pstack"])
        #expect(store.load().aliases["p-sack"] == "pstack")
        let again = try #require(store.importData(data))
        #expect(again.isEmpty)
        #expect(store.importData(Data("nope".utf8)) == nil)
    }

    @Test func pipelineVocabularyIsOptInAndBackwardCompatible() throws {
        let vocabulary = CustomVocabulary(entries: [
            .init(term: "POINT"),
            .init(term: "pstack", spoken: ["p-sack"])
        ])
        let raw = "Ähm, leg p-sack für point an."
        #expect(LocalPostprocess.process(raw) == "Leg p-sack für point an.")
        #expect(LocalPostprocess.process(raw, vocabulary: vocabulary) == "Leg pstack für POINT an.")
        let result = LocalPostprocess.run(raw, vocabulary: vocabulary)
        #expect(result.text == "Leg pstack für POINT an.")
        #expect(result.loops == 0)
        #expect(LocalPostprocess.process("versel und point", terms: ["Vercel"], aliases: ["versel": "Vercel"],
                                         vocabulary: vocabulary) == "Vercel und POINT")

        let glossary = vocabulary.glossaryData
        #expect(glossary.terms == ["POINT", "pstack"])
        #expect(glossary.aliases == ["p-sack": "pstack"])
        #expect(CustomVocabulary(glossary) == vocabulary)
    }
}
