import Foundation
import Testing
@testable import TellCore

/// Verhaltensvertrag mit dem Rust-Kern: `contract/learning-vectors.json` und `contract/postprocess-vectors.json`.
/// Rust liest dieselben Dateien in `crossplatform/tell-core-rs/tests/contract.rs`.
@Suite("contract/: Lernen und Nachbearbeitung wie in tell-core-rs")
struct ContractTextTests {
    struct Learning: Decodable {
        struct Pair: Decodable, Equatable { let heard, canonical: String; let strong: Bool }
        struct Extract: Decodable { let name, raw, corrected: String; let expected: [Pair] }
        struct Changed: Decodable { let name, polished, corrected: String; let expected: [String] }
        struct Strength: Decodable { let heard, fixed: String; let expected: Bool? }
        struct Correction: Decodable { let raw, polished, corrected: String; let onlyUserChanges: Bool? }
        /// Genau ein Feld ist gesetzt. `unlearnLast`: „Rückgängig“ für alles, was der letzte Lernschritt gemeldet hat.
        struct Step: Decodable { let addTerm: String?; let learn: [[String]]?; let correct: Correction?; let unlearnLast: Bool? }
        struct Store: Decodable { let name: String; let steps: [Step]; let terms: [String]; let aliases: [String: String] }
        let format: String
        let version: Int
        let extract: [Extract]
        let changedWords: [Changed]
        let learnStrength: [Strength]
        let store: [Store]
    }

    struct Postprocess: Decodable {
        struct Case: Decodable { let name, text, expected: String; let terms, screen: [String]; let aliases: [String: String] }
        let format: String
        let version: Int
        let cases: [Case]
    }

    private func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return try JSONDecoder().decode(type, from: Data(contentsOf: root.appendingPathComponent("contract/\(name)")))
    }

    private func learning() throws -> Learning {
        let v = try load(Learning.self, "learning-vectors.json")
        try #require(v.format == "tell-learning-vectors" && v.version == 1)
        return v
    }

    @Test func extractChangedWordsAndStrength() throws {
        let v = try learning()
        #expect(!v.extract.isEmpty && !v.changedWords.isEmpty && !v.learnStrength.isEmpty)
        for c in v.extract {
            let got = CorrectionLearning.extract(raw: c.raw, corrected: c.corrected)
                .map { Learning.Pair(heard: $0.heard, canonical: $0.canonical, strong: $0.strong) }
            #expect(got == c.expected, "\(c.name)")
        }
        for c in v.changedWords {
            #expect(CorrectionLearning.changedWords(polished: c.polished, corrected: c.corrected) == Set(c.expected), "\(c.name)")
        }
        for c in v.learnStrength {
            #expect(LocalGlossaryStore.learnStrength(heard: c.heard, fixed: c.fixed) == c.expected, "\(c.heard) → \(c.fixed)")
        }
    }

    @Test func storeSequences() throws {
        let v = try learning()
        #expect(!v.store.isEmpty)
        for c in v.store {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-contract-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let store = LocalGlossaryStore(url: LocalGlossaryStore.url(in: home))
            var last: [LocalGlossaryStore.Learned] = []
            for step in c.steps {
                if let term = step.addTerm {
                    #expect(store.addTerm(term), "\(c.name)")
                } else if let pairs = step.learn {
                    last = store.learn(pairs.map { (heard: $0[0], fixed: $0[1]) })
                } else if let x = step.correct {
                    last = store.learnCorrection(raw: x.raw, polished: x.polished, corrected: x.corrected,
                                                 onlyUserChanges: x.onlyUserChanges ?? false)
                } else {
                    try #require(step.unlearnLast == true, "\(c.name)")
                    store.unlearn(last)
                }
            }
            let got = store.load()
            #expect(got.terms == c.terms && got.aliases == c.aliases, "\(c.name)")
        }
    }

    @Test func postprocessEndToEnd() throws {
        let v = try load(Postprocess.self, "postprocess-vectors.json")
        try #require(v.format == "tell-postprocess-vectors" && v.version == 1)
        #expect(!v.cases.isEmpty)
        for c in v.cases {
            let got = LocalPostprocess.process(c.text, terms: c.terms, aliases: c.aliases, screenTerms: c.screen)
            #expect(got == c.expected, "\(c.name): „\(c.text)“")
        }
    }
}
