import Foundation
import Testing
@testable import TellCore

/// Parität der nativen Nachbearbeitung mit dem früheren Python-Daemon (Tell ≤ 5.0): jeder Fall aus `tests/daemon`
/// (snap_terms, disambiguate_context, collapse_repetition_loops, Roh-Modus Ende-zu-Ende, glossary_learn.extract),
/// eingefroren aus dem Python-Original (Tell ≤ 5.0, git-Historie bis `71d0cb3`). Die Rust-Suite liest dieselbe Datei.
/// Beim korrigierten Bildschirmbeleg gilt in Swift die neue Erwartung und ohne Beleg weiterhin die alte.
@Suite("Parität mit dem Python-Daemon")
struct PostprocessParityTests {
    struct Case: @unchecked Sendable {
        var fn: String
        var text = ""
        var terms: [String] = []
        var screen: [String] = []
        var aliases: [String: String] = [:]
        var expected: Any
        var expectedWithEvidence: String?
        var raw = ""
        var corrected = ""
    }

    static let cases: [Case] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/postprocess_parity.json")
        guard let data = try? Data(contentsOf: url), let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return rows.map { o in
            Case(fn: o["fn"] as? String ?? "", text: o["text"] as? String ?? "", terms: o["terms"] as? [String] ?? [],
                 screen: o["screen"] as? [String] ?? [], aliases: o["aliases"] as? [String: String] ?? [:],
                 expected: o["expected"] ?? "", expectedWithEvidence: o["expectedWithEvidence"] as? String,
                 raw: o["raw"] as? String ?? "", corrected: o["corrected"] as? String ?? "")
        }
    }()

    @Test func fixtureIsThere() {
        #expect(Self.cases.count >= 300)
        for fn in ["snap", "disambiguate", "loops", "full", "learn"] { #expect(Self.cases.contains { $0.fn == fn }, "\(fn)") }
    }

    @Test func snapTermsMatchesPython() {
        var bad: [String] = []
        for c in Self.cases where c.fn == "snap" {
            let got = TermSnapper.snap(c.text, terms: c.terms, screen: c.screen).text
            if got != c.expected as? String { bad.append("„\(c.text)“ → „\(got)“ statt „\(c.expected)“") }
        }
        #expect(bad.isEmpty, "\(bad.count) Abweichungen: \(bad.prefix(8).joined(separator: " · "))")
    }

    /// Die fünf rein privaten Altregeln (Kurs, Führungszeit/EA, Ben, Frida) sind wie in `tell-core-rs` bewusst
    /// entfernt; alle allgemeinen Fälle müssen exakt übereinstimmen.
    @Test func disambiguationMatchesPython() {
        let privateRemoved = ["Bulletproof Bag", "Verfügungszeit", "EEAs", "Bennett", "Frieda"]
        var bad: [String] = [], general = 0
        for c in Self.cases where c.fn == "disambiguate" && !privateRemoved.contains(where: c.text.contains) {
            general += 1
            let got = ContextDisambiguator.apply(c.text, screenTerms: c.screen).text
            if got != c.expected as? String { bad.append("„\(c.text)“ → „\(got)“ statt „\(c.expected)“") }
        }
        #expect(general > 0)
        #expect(bad.isEmpty, "\(bad.count) Abweichungen: \(bad.prefix(8).joined(separator: " · "))")
    }

    @Test func noPrivateRulesShipInPublicBuilds() {
        #expect(ContextDisambiguator.apply("Point Cloud testen") == "Point Cloud testen")
        #expect(ContextDisambiguator.apply("Frieda Agent antwortet") == "Frieda Agent antwortet")
        #expect(ContextDisambiguator.apply("Die Verfügungszeit im Team planen") == "Die Verfügungszeit im Team planen")
        #expect(ContextDisambiguator.apply("Bennett hat im Chat geantwortet") == "Bennett hat im Chat geantwortet")
        #expect(ContextDisambiguator.apply("Bulletproof Bag im Kurs") == "Bulletproof Bag im Kurs")
    }

    @Test func repetitionLoopsMatchPython() {
        var bad: [String] = []
        for c in Self.cases where c.fn == "loops" {
            let got = LocalPostprocess.collapseLoops(c.text).text
            if got != c.expected as? String { bad.append("„\(c.text)“ → „\(got)“ statt „\(c.expected)“") }
        }
        #expect(bad.isEmpty, "\(bad.count) Abweichungen: \(bad.prefix(8).joined(separator: " · "))")
    }

    @Test func rawModeEndToEndMatchesPython() {
        var bad: [String] = []
        for c in Self.cases where c.fn == "full" {
            let got = LocalPostprocess.process(c.text, terms: c.terms, aliases: c.aliases, screenTerms: c.screen)
            if let expected = c.expectedWithEvidence {
                #expect(got == expected)
                let withoutEvidence = LocalPostprocess.process(c.text, terms: c.terms, aliases: c.aliases)
                #expect(withoutEvidence == (c.expected as? String))
            } else if got != c.expected as? String {
                bad.append("„\(c.text)“ → „\(got)“ statt „\(c.expected)“")
            }
        }
        #expect(bad.isEmpty, "\(bad.count) Abweichungen: \(bad.joined(separator: " · "))")
    }

    @Test func correctionExtractMatchesPython() {
        var bad: [String] = []
        for c in Self.cases where c.fn == "learn" {
            let want = (c.expected as? [[String: Any]] ?? []).map {
                CorrectionLearning.Mapping(heard: $0["heard"] as? String ?? "", canonical: $0["canonical"] as? String ?? "",
                                           strong: $0["strong"] as? Bool ?? false)
            }
            let got = CorrectionLearning.extract(raw: c.raw, corrected: c.corrected)
            if got != want { bad.append("„\(c.raw)“ → \(got) statt \(want)") }
        }
        #expect(bad.isEmpty, "\(bad.joined(separator: " · "))")
    }

    // MARK: Kontext-Fälle, die nie kippen dürfen (0 falsch Positive)

    @Test func claudeCloudBoardSportKettlebell() {
        #expect(LocalPostprocess.process("Cloud Code und Cloud Opus testen") == "Claude Code und Claude Opus testen")
        #expect(LocalPostprocess.process("Mein Cloud-Abo ist fast am Limit.") == "Mein Claude-Abo ist fast am Limit.")
        #expect(LocalPostprocess.process("Leg das einfach ins Sport.") == "Leg das einfach ins Board.")
        #expect(LocalPostprocess.process("Im HYROX-Kurs brauchen wir noch zwei Cadillacs.") == "Im HYROX-Kurs brauchen wir noch zwei Kettlebells.")
        for keep in ["Die Dateien liegen in der Cloud als Backup.", "Wir gehen heute Abend zum Sport.", "Alle Trainer sind an Bord.",
                     "Er fährt einen alten Cadillac in der Garage.", "Weil es in der Google Cloud liegt.", "Open https://cloud.google.com/docs",
                     "Mr. Bennett wohnt in London.", "Tante Frieda kommt am Sonntag zu Besuch."] {
            #expect(LocalPostprocess.process(keep) == keep, "\(keep)")
        }
    }

    @Test func historyRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-hist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = DictationHistory(url: dir.appendingPathComponent("history.db"))
        let a = try #require(h.record(app: "x", mode: "chat", raw: "ähm hallo", text: "Hallo", sttMs: 12, polishMs: 0.2))
        let b = try #require(h.record(app: nil, mode: nil, raw: "zwei", text: "Zwei", sttMs: nil, polishMs: nil))
        #expect(b == a + 1)
        #expect(h.setCorrected(id: a, corrected: "Hallo Welt"))
        #expect(h.row(id: a)?.corrected == "Hallo Welt")
        #expect(h.search().map(\.id) == [b, a])
        #expect(h.search("welt").map(\.id) == [a])
        #expect(h.count() == 2)
        let mode = (try FileManager.default.attributesOfItem(atPath: h.url.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test func learnCorrectionWritesGlossaryAndCorrections() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-learn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalGlossaryStore(url: dir.appendingPathComponent("glossary.json"))
        let l = store.learnCorrection(raw: "das läuft auf super base", polished: "Das läuft auf super base.", corrected: "Das läuft auf Supabase.")
        #expect(l.map(\.canonical) == ["Supabase"] && l.first?.aliasSet == false)   // schwach: Begriff sofort, Alias beim 2. Mal
        #expect(store.load().terms == ["Supabase"] && store.load().aliases["super base"] == nil)
        let again = store.learnCorrection(raw: "das läuft auf super base", polished: "Das läuft auf super base.", corrected: "Das läuft auf Supabase.")
        #expect(again.first?.aliasSet == true && store.load().aliases["super base"] == "Supabase")
        #expect(LocalPostprocess.process("läuft auf super base", terms: store.load().terms, aliases: store.load().aliases) == "läuft auf Supabase")
        let lines = (try? String(contentsOf: store.correctionsURL, encoding: .utf8))?.split(separator: "\n") ?? []
        #expect(lines.count == 2)
    }

    /// Ein Satz, der auf ein Hauptwort endet, hat dieses Wort bei jeder Korrektur fälschlich gelernt („nachricht. → Nachricht“).
    @Test func closingFullStopTeachesNothing() {
        let raw = "Das läuft auf super base und oben steht eine kurze Nachricht."
        #expect(CorrectionLearning.extract(raw: raw, corrected: raw).isEmpty)
        #expect(CorrectionLearning.extract(raw: raw, corrected: raw.replacingOccurrences(of: "super base", with: "Supabase")).map(\.canonical) == ["Supabase"])
        #expect(CorrectionLearning.extract(raw: "Wir nutzen Fussel.", corrected: "Wir nutzen Vercel.").map(\.heard) == ["fussel"])
    }

    @Test func typicalDictationIsUnderOneMillisecond() {
        let terms = ["Gemma 4", "FIELD-Notes", "TrailMap", "ATLAS", "Stripe", "Supabase", "Find My Notes", "LUMA", "Vercel", "GitHub",
                     "Claude Code", "Codex", "GBrain", "Hermes", "Colab", "LFM3", "T3 Code", "Pull Request", "WhatsApp", "Probetraining"]
            + (0..<58).map { "Begriff\($0)" }
        let aliases = Dictionary(uniqueKeysWithValues: (0..<51).map { ("alias \($0)", "Ziel\($0)") })
        let text = "Also ich möchte, dass wir die Superbase Migration heute noch fertig machen, und danach schauen wir uns an, wie "
            + "Trail Map die Ergebnisse liefert, damit das Team morgen früh direkt weiterarbeiten kann. Frag mal Cloud Code dazu."
        _ = LocalPostprocess.process(text, terms: terms, aliases: aliases)
        let ms = (0..<41).map { _ -> Double in
            let t = DispatchTime.now().uptimeNanoseconds
            _ = LocalPostprocess.process(text, terms: terms, aliases: aliases)
            return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        }.sorted()
        let out = LocalPostprocess.process(text, terms: terms, aliases: aliases)
        #expect(out.contains("Supabase-Migration") || out.contains("Supabase Migration"))
        #expect(out.contains("TrailMap") && out.contains("Claude Code"))
        let limitMs: Double = ProcessInfo.processInfo.environment["CI"] != nil ? 3.0 : 1.0
        #expect(ms[ms.count / 2] < limitMs, "Median \(ms[ms.count / 2]) ms")   // Debug-Build: Release liegt etwa 5× darunter
    }
}
