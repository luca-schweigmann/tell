import Foundation
import Testing
@testable import TellCore

/// Dieselben Fälle prüft `tell-core-rs` in `asr/outcome.rs`.
@Suite("contract/asr-outcome-v1.json: Ergebnis, Schriften, Sprachwahl, zweiter Lauf")
struct TranscriptionResultTests {
    private struct Contract: Decodable {
        struct Params: Decodable {
            let min_seconds, min_chars_per_second, floor_quantile, loud_quantile: Double
            let margin_db, min_db: Float
            let frame_ms, pause_frames, min_piece_frames: Int
        }
        struct Selection: Decodable { let input: String; let languages: [String]; let engine: String; let scripts: [String]? }
        struct Foreign: Decodable { let languages, text: String; let script: String? }
        struct Rerun: Decodable { let seconds: Double; let languages, text: String; let rerun: Bool }
        struct Split: Decodable { let why: String; let frames: [[Float]]; let cuts: [Int] }
        struct Choose: Decodable { let languages, first: String; let pieces: [String]; let text: String }
        struct Outcome: Decodable { let languages: String; let recognized: String?; let speech: Bool; let status, text: String }
        let params: Params
        let scripts: [String: [String]]
        let languages: [String: [String]?]
        let selection: [Selection]
        let foreign: [Foreign]
        let rerun: [Rerun]
        let split: [Split]
        let choose: [Choose]
        let outcome: [Outcome]
    }

    private struct Broken: Error {}

    private let contract: Contract

    init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        contract = try JSONDecoder().decode(Contract.self, from: Data(contentsOf: root.appendingPathComponent("contract/asr-outcome-v1.json")))
    }

    @Test("Tabellen und Schwellen")
    func tables() {
        let p = contract.params
        #expect(p.min_seconds == PauseRerun.minSeconds && p.min_chars_per_second == PauseRerun.minCharsPerSecond)
        #expect(p.floor_quantile == PauseRerun.floorQuantile && p.loud_quantile == PauseRerun.loudQuantile)
        #expect(p.margin_db == PauseRerun.marginDb && p.min_db == PauseRerun.minDb)
        #expect(p.frame_ms == PauseRerun.frameMs && SpeechGate.frame == 16 * p.frame_ms)
        #expect(p.pause_frames == PauseRerun.pauseFrames && p.min_piece_frames == PauseRerun.minPieceFrames)
        #expect(contract.scripts.count == LanguageSelection.table.count)
        for script in LanguageSelection.table {
            #expect(contract.scripts[script.name] == script.ranges.map { String(format: "%04X-%04X", $0.lowerBound, $0.upperBound) }, "\(script.name)")
        }
        for (code, scripts) in contract.languages { #expect(LanguageSelection.scripts(of: code) == scripts, "\(code)") }
        for code in LanguageSelection.offered { #expect(LanguageSelection.scripts(of: code) != nil, "\(code) ohne Schrift") }
    }

    @Test("Sprachwahl: alte Einzelwerte und Listen")
    func selection() {
        #expect(!contract.selection.isEmpty)
        for c in contract.selection {
            let s = LanguageSelection(c.input)
            #expect(s.codes == c.languages && s.engineLanguage == c.engine && s.scripts == c.scripts, "\(c.input)")
            #expect(LanguageSelection(s.stored) == s, "gespeichert und gelesen: \(c.input)")
        }
        #expect(LanguageSelection(nil) == LanguageSelection())
        for code in LanguageSelection.offered {
            #expect(LanguageSelection(code).stored == code && LanguageSelection(code).engineLanguage == code)
        }
    }

    @Test("An- und abwählen: ohne die letzte und mit allen wieder automatisch")
    func toggling() {
        var s = LanguageSelection("de").toggling("en")
        #expect(s.stored == "de,en")
        s = s.toggling("de")
        #expect(s.stored == "en")
        #expect(s.toggling("en").stored == "auto")
        #expect(LanguageSelection(Array(LanguageSelection.offered.dropFirst())).toggling("ar").stored == "auto")
    }

    @Test("Fremde Schrift")
    func foreign() {
        #expect(!contract.foreign.isEmpty)
        for c in contract.foreign { #expect(LanguageSelection(c.languages).foreignScript(in: c.text) == c.script, "\(c.languages): \(c.text)") }
    }

    @Test("Zweiter Lauf: Entscheidung, Schnitte, Wahl")
    func rerun() {
        #expect(!contract.rerun.isEmpty && !contract.split.isEmpty && !contract.choose.isEmpty)
        for c in contract.rerun {
            #expect(PauseRerun.isNeeded(text: c.text, seconds: c.seconds, languages: .init(c.languages)) == c.rerun, "\(c.seconds) s: \(c.text)")
        }
        for c in contract.split {
            let db = c.frames.flatMap { [Float](repeating: $0[0], count: Int($0[1])) }
            #expect(PauseRerun.cuts(db) == c.cuts, "\(c.why)")
        }
        for c in contract.choose {
            #expect(PauseRerun.choose(first: c.first, pieces: c.pieces, languages: .init(c.languages)) == c.text, "\(c.first)")
        }
    }

    @Test("Ergebnis: Status, Text, keine erfundene Konfidenz")
    func outcome() {
        #expect(!contract.outcome.isEmpty)
        for c in contract.outcome {
            let r = c.recognized.map { TranscriptionResult.judge($0, languages: .init(c.languages), speech: { c.speech }) } ?? .failed(Broken())
            #expect(r.status.rawValue == c.status && r.text == c.text, "\(c.recognized ?? "Fehler")")
            #expect(r.confidence == nil && (r.reason == nil) == (r.status == .ok))
        }
        #expect(TranscriptionResult.judge("Hallo.", confidence: 0.9, languages: .init(), speech: { true }).confidence == 0.9)
    }

    // MARK: Ablauf

    /// Ton und Pause abwechselnd: Pegel, Sekunden
    private func audio(_ parts: [(Float, Double)]) -> [Float] {
        parts.flatMap { part in (0..<Int(part.1 * 16_000)).map { $0 % 2 == 0 ? part.0 : -part.0 } }
    }

    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Int] = []
        var lengths: [Int] { lock.withLock { all } }
        /// Nummer dieses Stücks
        func add(_ length: Int) -> Int { lock.withLock { all.append(length); return all.count - 1 } }
    }

    /// Text nach dem zweiten Lauf und die Länge jedes erkannten Stücks
    private func complete(_ first: String, _ samples: [Float], _ pieces: [String?], _ languages: String = "de,en") async throws -> (String, [Int]) {
        let runs = Runs()
        let rerun = try await PauseRerun.complete(first, samples: samples, languages: .init(languages), budget: 60) { piece in
            guard let text = pieces[runs.add(piece.count)] else { throw Broken() }
            return text
        }
        #expect(!rerun.timedOut)
        return (rerun.text, runs.lengths)
    }

    private var twoSentences: [Float] { audio([(0.1, 3), (0, 1), (0.1, 3)]) }

    @Test("Ein verlorener Satz kommt zurück, kein Sample fehlt")
    func lostSentence() async throws {
        let (text, runs) = try await complete("Ich komme morgen.", twoSentences, ["Ich komme morgen.", "Please send me the file."])
        #expect(text == "Ich komme morgen. Please send me the file.")
        #expect(runs.count == 2 && runs.reduce(0, +) == twoSentences.count)
    }

    @Test("Normale Diktate, kurze Clips, Stille und Reden ohne Pause laufen kein zweites Mal")
    func untouched() async throws {
        let normal = "Das ist ein ganz normaler Satz mit genug Text, damit nichts passiert."
        for (first, samples) in [(normal, twoSentences), ("Ja.", audio([(0.1, 1.5), (0, 0.6), (0.1, 1.5)])),
                                 ("Ja.", audio([(0.1, 6)])), ("", audio([(0, 6)])), ("うん。", twoSentences)] {
            let (text, runs) = try await complete(first, samples, [])
            #expect(text == first && runs.isEmpty, "\(first)")
        }
    }

    @Test("Schlechterer oder gescheiterter zweiter Lauf: der erste Text bleibt")
    func keepsFirst() async throws {
        for pieces: [String?] in [["Ich komme.", nil], ["Ich", ""], ["Ich komme.", "何でしょう"]] {
            #expect(try await complete("Ich komme.", twoSentences, pieces).0 == "Ich komme.")
        }
    }

    @Test("Fehlt ein Teilstück, ersetzt auch ein längeres Fragment nie das ganze Diktat")
    func failedMiddlePieceKeepsWholeDictation() async throws {
        let samples = audio([(0.1, 2), (0, 1), (0.1, 2), (0, 1), (0.1, 2)])
        let first = "Alle drei Sätze."
        let (text, runs) = try await complete(first, samples, ["Der erste Satz allein ist schon länger.", nil, "Der dritte."])
        #expect(text == first)
        #expect(runs.count == 2)
    }

    /// Dieselben Töne prüft `contract_split_through_the_whole_function` in `asr/outcome.rs`
    @Test("Vertragsfälle als Ton durch die ganze Funktion")
    func splitThroughTheWholeFunction() async throws {
        for c in contract.split {
            let samples = c.frames.flatMap { part -> [Float] in
                let level = Float(pow(10, Double(part[0]) / 20))
                return (0..<Int(part[1]) * 320).map { $0 % 2 == 0 ? level : -level }
            }
            let (_, runs) = try await complete("Ja.", samples, [String?](repeating: "Ja.", count: c.cuts.count + 1))
            var ends: [Int] = []
            for length in runs { ends.append((ends.last ?? 0) + length) }
            #expect(ends == (c.cuts.isEmpty ? [] : c.cuts.map { $0 * 320 } + [samples.count]), "\(c.why)")
        }
    }

    @Test("Schon 300 ms Pause bringen den zweiten Satz zurück")
    func shortestPause() async throws {
        let samples = audio([(0.1, 2), (0.000_316, 0.3), (0.1, 2)])
        let (text, runs) = try await complete("Ja.", samples, ["Ja.", "Please send it."])
        #expect(text == "Ja. Please send it." && runs == [107 * 320, 108 * 320])
    }

    // MARK: Hängender zweiter Lauf

    /// Hört auf keinen Abbruch, wie Core ML: endet erst, wenn der Test es freigibt
    private final class Stuck: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false
        private(set) var started = 0
        func hang() async {
            await withCheckedContinuation { c in
                let now = lock.withLock { () -> Bool in
                    started += 1
                    if !open { held.append(c) }
                    return open
                }
                if now { c.resume() }
            }
        }
        var isRunning: Bool { lock.withLock { started > 0 } }
        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                open = true
                defer { held = [] }
                return held
            }
            all.forEach { $0.resume() }
        }
    }

    @Test("Hängt der zweite Lauf, kommt der erste Text pünktlich zurück", .timeLimit(.minutes(1)))
    func hangingRunKeepsFirst() async throws {
        let stuck = Stuck()
        defer { stuck.release() }
        let started = ContinuousClock.now
        let rerun = try await PauseRerun.complete("Ja.", samples: twoSentences, languages: .init(), budget: 0.2) { _ in
            await stuck.hang()
            return "Ein viel längerer Text, der zu spät kommt."
        }
        #expect(rerun == .init(text: "Ja.", timedOut: true))
        #expect(stuck.isRunning && ContinuousClock.now - started < .seconds(10))
    }

    @Test("Bricht der Nutzer ab, endet auch ein hängender zweiter Lauf sofort mit Abbruch", .timeLimit(.minutes(1)))
    func cancellation() async throws {
        let stuck = Stuck()
        defer { stuck.release() }
        let samples = twoSentences
        let dictation = Task {
            try await PauseRerun.complete("Ja.", samples: samples, languages: .init(), budget: 600) { _ in
                await stuck.hang()
                return "Zu spät."
            }
        }
        while !stuck.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        dictation.cancel()
        await #expect(throws: CancellationError.self) { _ = try await dictation.value }
    }

    @Test("Bricht die Erkennung von selbst ab, ist das kein Abbruch des Nutzers: der erste Text bleibt")
    func decoderCancellation() async throws {
        let rerun = try await PauseRerun.complete("Ja.", samples: twoSentences, languages: .init(), budget: 60) { _ in throw CancellationError() }
        #expect(rerun == .init(text: "Ja."))
    }

    @Test("Ohne Restzeit kein zweiter Lauf; die übliche Frist bleibt unter 30 s")
    func budget() async throws {
        let stuck = Stuck()
        let rerun = try await PauseRerun.complete("Ja.", samples: twoSentences, languages: .init(), budget: 0) { _ in
            await stuck.hang()
            return "Nie."
        }
        #expect(rerun == .init(text: "Ja.") && !stuck.isRunning)
        #expect(PauseRerun.budget(audioSeconds: 4) == 6 && PauseRerun.budget(audioSeconds: 600) == 30)
    }
}
