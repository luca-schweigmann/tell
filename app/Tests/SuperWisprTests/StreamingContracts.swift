@testable import SuperWispr
import Foundation
import TellCore

/// Streaming-Erkennung ohne Modell: Schnitte an Pausen, erzwungener Schnitt im Tal, 0 verlorene Samples,
/// Rückfall bei Fehlern, Diktate < 25 s in einem Durchgang, Pipeline übernimmt vorerkannten Text,
/// TDT-Schleifen („Bitte. Bitte. Bitte.“) werden zum ersten Wort.
@MainActor
enum StreamingContracts {
    /// Sprachähnliches Signal: Rauschen mit 4-Hz-Silbenhüllkurve; `pauses` (Start s, Dauer s) fast still (Raumrauschen).
    static func speech(seconds: Double, pauses: [(Double, Double)], seed: UInt64 = 42) -> [Int16] {
        let n = Int(seconds * 16_000)
        var x = seed, out = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            let r = Double(Int64(bitPattern: x >> 11) % 2_000_001 - 1_000_000) / 1_000_000   // -1…1
            let t = Double(i) / 16_000
            let inPause = pauses.contains { t >= $0.0 && t < $0.0 + $0.1 }
            let env = 0.05 + 0.95 * pow(sin(Double.pi * 4 * t), 2)
            let a = inPause ? 0.005 : 0.3 * env
            out[i] = Int16(max(-1, min(1, r * a)) * 32_767)
        }
        return out
    }

    static func rms(_ s: [Int16], at c: Int, half: Int = 80) -> Double {
        let lo = max(0, c - half), hi = min(s.count, c + half)
        guard hi > lo else { return 0 }
        let e = s[lo..<hi].reduce(0.0) { $0 + pow(Double($1) / 32_768, 2) }
        return (e / Double(hi - lo)).squareRoot()
    }

    /// Attrappe der Erkennung: alle 0,5 s (absolut 0,25 s, 0,75 s, …) ein Wort „wK“. Sie kennt den Fensteranfang
    /// über `offset` (vom Lesen gesetzt), so fällt jedes verlorene oder doppelte Wort an einer Schnittkante auf.
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var _sizes: [Int] = []
        private var _offset = 0
        var failOn: Int?
        var sizes: [Int] { lock.withLock { _sizes } }
        var offset: Int { get { lock.withLock { _offset } } set { lock.withLock { _offset = newValue } } }
        func pieces(_ pcm: [Int16]) throws -> [StreamCut.Piece] {
            try lock.withLock {
                _sizes.append(pcm.count)
                if let f = failOn, _sizes.count == f { throw FakeError() }
                var out: [StreamCut.Piece] = []
                var k = max(0, (_offset - 4_000 + 7_999) / 8_000)
                while k * 8_000 + 4_000 < _offset + pcm.count {
                    let abs = k * 8_000 + 4_000
                    if abs >= _offset {
                        out.append(.init(text: " w\(k)", start: Double(abs - _offset) / 16_000))
                        out.append(.init(text: ",", start: Double(abs - _offset) / 16_000 + 0.08))   // Satzzeichen hängt am Wort
                    }
                    k += 1
                }
                return out
            }
        }
    }

    static func replay(_ audio: [Int16], fake: Fake, enabled: Bool = true) async -> (StreamingASR, StreamingASR.Result?) {
        var have = 0
        let read: (Int) -> [Int16] = { off in fake.offset = off; return off < have ? Array(audio[off..<have]) : [] }
        let readRange: (Range<Int>) -> [Int16] = { range in
            fake.offset = range.lowerBound
            let lo = max(0, range.lowerBound), hi = min(have, range.upperBound)
            return lo < hi ? Array(audio[lo..<hi]) : []
        }
        let stream = StreamingASR(read: read, ready: { true }, transcribe: { try fake.pieces($0) }, readRange: readRange)
        stream.enabled = enabled
        while have < audio.count {
            have = min(audio.count, have + 16_000 * 6 / 10)
            await stream.tick()
        }
        // Rest-Fenster beginnt mit linkem Kontext (Turbo: höchstens ein Encoder-Fenster insgesamt)
        fake.offset = StreamTurbo.enabled ? stream.tailStart(end: audio.count) : max(0, stream.committedOffset - StreamCut.leftContext)
        return (stream, await stream.finish(samples: audio))
    }

    /// Wie in der App mit Turbo: Pegel und Rest-Vorab alle 100 ms, Stücke alle 600 ms, virtuelle Uhr.
    static func replayTurbo(_ audio: [Int16], fake: Fake, prepare: Bool = true) async -> (StreamingASR, Int, StreamingASR.Result?) {
        var have = 0
        let read: (Int) -> [Int16] = { off in fake.offset = off; return off < have ? Array(audio[off..<have]) : [] }
        let readRange: (Range<Int>) -> [Int16] = { range in
            fake.offset = range.lowerBound
            let lo = max(0, range.lowerBound), hi = min(have, range.upperBound)
            return lo < hi ? Array(audio[lo..<hi]) : []
        }
        let stream = StreamingASR(read: read,
                                  ready: { true }, transcribe: { try fake.pieces($0) }, clock: { Double(have) / 16_000 },
                                  readRange: readRange)
        var step = 0
        while have < audio.count {
            have = min(audio.count, have + 1_600)
            step += 1
            if step % 6 == 0 { await stream.tick() }
            if prepare { await stream.prepareTick() }
        }
        let before = fake.sizes.count
        fake.offset = stream.tailStart(end: audio.count)
        let r = await stream.finish(samples: audio)
        return (stream, fake.sizes.count - before, r)
    }

    /// Erwartete Wörter der Attrappe bis Sample `end`
    static func expected(_ count: Int, end: Int) -> String {
        (0..<count).filter { $0 * 8_000 + 4_000 < end }.map { "w\($0)," }.joined(separator: " ")
    }

    /// Turbo für lange Diktate: Rest-Vorab, fester Schnitt am Sprechende, Rest-Fenster ≤ 15 s, Nachlauf-Regel,
    /// Selbstkorrektur über eine Stück-Kante.
    static func runTurbo(report: (String, Bool, String) -> Void) async {
        StreamTurbo.override = .on
        defer { StreamTurbo.override = nil }
        // 40 s mit Pausen, am Ende 1,2 s still: der Rest ist beim Loslassen schon erkannt, kein Lauf mehr danach
        let pauses: [(Double, Double)] = stride(from: 3.0, to: 38, by: 3.3).map { ($0, 0.4) } + [(38.8, 1.2)]
        let audio = speech(seconds: 40, pauses: pauses, seed: 11)
        let fa = Fake(), fb = Fake()
        let (sa, runsA, ra) = await replayTurbo(audio, fake: fa)
        let (_, runsB, rb) = await replayTurbo(audio, fake: fb, prepare: false)
        let cut = SpeechActivity(audio).cut() ?? -1
        report("Streaming-Turbo: Rest-Vorab in der Pause, Loslassen ohne Erkennung, Text bitgleich zum Rest-Lauf am selben Schnitt",
               ra?.prepared == true && runsA == 0 && sa.prepareRuns >= 1 && rb?.prepared == false && rb?.silenceCut == true && runsB == 1
               && ra?.text == rb?.text && ra?.text == expected(audio.count, end: cut),
               "vorab \(ra?.prepared == true ? "ja" : "nein"), Läufe nach Loslassen \(runsA)/\(runsB), Schnitt \(String(format: "%.2f", Double(cut) / 16_000)) s, Vorab-Läufe \(sa.prepareRuns)")

        // Fehler-Injektion: jeder einzelne Lauf (Stück oder Rest-Vorab) schlägt einmal fehl. Stück-Fehler -> nil
        // (volle Erkennung beim Loslassen), Vorab-Fehler -> normaler Rest-Lauf. Nie ein halber Text.
        var injected = 0, lost: [Int] = []
        for n in 1...max(1, fa.sizes.count) {
            let f = Fake(); f.failOn = n
            let (st, _, r) = await replayTurbo(audio, fake: f)
            injected += 1
            if r == nil ? !st.failed : r?.text != expected(audio.count, end: cut) { lost.append(n) }
        }
        report("Streaming-Turbo: Fehler-Injektion in jedem der \(injected) Läufe → volle Erkennung oder vollständiger Text, nie Verlust",
               lost.isEmpty && injected >= 3, lost.isEmpty ? "" : "Verlust bei Lauf \(lost)")

        // 3 min mit Pausen und Rest-Vorab in jeder Pause: jedes Wort genau einmal (0 verloren, 0 doppelt)
        let long = speech(seconds: 180, pauses: stride(from: 7.0, to: 180, by: 4.1).map { ($0, 0.35) }, seed: 5)
        let fl = Fake()
        let (sl, _, rl) = await replayTurbo(long, fake: fl)
        let endL = SpeechActivity(long).cut() ?? long.count
        report("Streaming-Turbo: 3 min, \(sl.regions.count) Stücke, \(sl.prepareRuns) Vorab-Läufe, jedes Wort genau einmal",
               rl?.text == expected(long.count, end: rl?.silenceCut == true ? endL : long.count) && sl.regions.count >= 8,
               "Rest \(String(format: "%.1f", rl?.tailSeconds ?? -1)) s, vorab \(rl?.prepared == true ? "ja" : "nein")")

        // ohne Pause: der Rest kann 13–15 s lang sein; mit 2 s Kontext wären es zwei Encoder-Läufe (> 15 s).
        // Die Begrenzung ist gemessen und standardmäßig aus (`fitWindow`), die Regel selbst bleibt geprüft.
        let fitDefault = StreamTurbo.fitWindow
        StreamTurbo.fitOverride = true
        defer { StreamTurbo.fitOverride = nil }
        let nonstop = speech(seconds: 40.5, pauses: [])
        StreamTurbo.override = .off
        let f0 = Fake()
        _ = await replay(nonstop, fake: f0)
        StreamTurbo.override = .on
        let f1 = Fake()
        let (_, r1) = await replay(nonstop, fake: f1)
        let tail0 = f0.sizes.last ?? 0, tail1 = f1.sizes.last ?? 0
        report("Streaming-Turbo (opt-in): Rest-Fenster höchstens 15 s (ein Encoder-Lauf), Text vollständig, Standard aus",
               !fitDefault && tail0 > StreamTurbo.maxWindow && tail1 <= StreamTurbo.maxWindow && r1?.text == expected(nonstop.count),
               String(format: "Rest-Fenster ohne Turbo %.1f s, mit %.1f s", Double(tail0) / 16_000, Double(tail1) / 16_000))

        // Nachlauf: lange Aufnahme mit Streaming und Stille am Ende braucht keinen, mit Sprache am Ende schon;
        // das ausgerichtete Ende entscheidet genau wie die mitlaufende Pegel-Messung über die ganze Aufnahme
        let endSpeech = speech(seconds: 40, pauses: pauses.dropLast().map { $0 }, seed: 11)
        let full = SpeechActivity(audio).cut()
        let start = StreamTurbo.alignedSuffixStart(count: audio.count)
        let suffix = SpeechActivity(audio[start...]).cut().map { $0 + start }
        StreamTurbo.override = .off
        let offNeeds = StreamTurbo.needsTail(audio, streaming: true)
        StreamTurbo.override = .on
        report("Streaming-Turbo: Nachlauf nur bei Sprache am Ende (Stille ≥ 250 ms: Schnitt am Sprechende), Turbo aus = wie bisher",
               !StreamTurbo.needsTail(audio, streaming: true) && StreamTurbo.needsTail(endSpeech, streaming: true)
               && StreamTurbo.needsTail(audio, streaming: false) && offNeeds && full != nil && full == suffix && start % SpeechActivity.frame == 0,
               "Schnitt ganz \(full ?? -1), Ende \(suffix ?? -1)")

        // Selbstkorrektur über eine Stück-Kante: „am Mittwoch,“ im einen Stück, „nein warte, am Donnerstag“ im nächsten;
        // die Politur sieht das ganze Diktat und löst sie auf
        typealias W = StreamCut.Word
        let prev = [W(t: 24.1, text: " Wir"), W(t: 24.4, text: " treffen"), W(t: 24.7, text: " uns"), W(t: 24.9, text: " am"),
                    W(t: 25.1, text: " Mittwoch,")]
        let next = StreamCut.merge(prev: prev, spill: [W(t: 25.9, text: " nein")],
                                   next: [W(t: 25.12, text: " Mittwoch,"), W(t: 25.88, text: " nein"), W(t: 26.1, text: " warte,"),
                                          W(t: 26.5, text: " am"), W(t: 26.7, text: " Donnerstag.")], cut: 25.6)
        let raw = StreamCut.text(prev + next)
        let polished = await LocalPolisher(engine: .fastOnly).polish(raw, mode: .default, rawMode: false).text
        report("Streaming: Selbstkorrektur über eine Stück-Kante aufgelöst („am Mittwoch, | nein warte, am Donnerstag“)",
               raw == "Wir treffen uns am Mittwoch, nein warte, am Donnerstag." && polished == "Wir treffen uns am Donnerstag.",
               "'\(raw)' → '\(polished)'")
    }

    static func expected(_ count: Int) -> String {
        (0..<count).filter { $0 * 8_000 + 4_000 < count }.map { "w\($0)," }.joined(separator: " ")
    }

    static func run(report: (String, Bool, String) -> Void) async {
        await runTurbo(report: report)
        // Join: Leerzeichen sauber, leere Stücke raus
        let j = StreamCut.join(["Hallo  Welt. ", "", "  wie geht's", "\n", "gut"])
        report("Streaming: Stücke sauber zusammengefügt", j == "Hallo Welt. wie geht's gut", "'\(j)'")

        // 60 s Sprache mit Pausen alle ~3,3 s: jeder Schnitt liegt in einer Pause, ≥ 10 s pro Stück, 0 Samples verloren
        let pauses: [(Double, Double)] = stride(from: 3.0, to: 60, by: 3.3).map { ($0, 0.4) }
        let audio = speech(seconds: 60, pauses: pauses)
        let cuts = StreamCut.simulate(audio)
        let inPause = cuts.allSatisfy { c in
            let t = Double(c) / 16_000
            return pauses.contains { t > $0.0 + 0.02 && t < $0.0 + $0.1 - 0.02 }
        }
        let gaps = zip([0] + cuts, cuts).map { $1 - $0 }
        report("Streaming: 60 s mit Pausen → Schnitte nur in Pausen, Stücke ≥ 10 s, 2 s Audio bleibt rechts",
               cuts.count >= 2 && inPause && gaps.allSatisfy { $0 >= 10 * 16_000 } && cuts.allSatisfy { $0 + StreamCut.rightContext <= audio.count },
               cuts.map { String(format: "%.2f s", Double($0) / 16_000) }.joined(separator: ", "))

        // Wörter nur aus dem eigenen Bereich, Satzzeichen hängen am Wort davor
        let pcs: [StreamCut.Piece] = [.init(text: " Kontext", start: 0.5), .init(text: ".", start: 0.6), .init(text: " Hallo", start: 2.0),
                                      .init(text: " Wel", start: 2.4), .init(text: "t", start: 2.5), .init(text: ",", start: 2.6),
                                      .init(text: " rechts", start: 9.1)]
        let kept = StreamCut.keep(pcs, from: 2.0, to: 9.0)
        report("Streaming: Kontext-Wörter verworfen, Wortteile + Satzzeichen bleiben zusammen", kept == "Hallo Welt,", "'\(kept)'")
        // Kante: Zeitraster der zwei Fenster weicht ±80 ms ab -> kein Doppel, keine Lücke, echte Wiederholung bleibt
        typealias W = StreamCut.Word
        let prev = [W(t: 17.9, text: " dann"), W(t: 18.255, text: " wird")]
        let dup = StreamCut.merge(prev: prev, spill: [W(t: 18.4, text: " das")],
                                  next: [W(t: 18.1, text: " dann"), W(t: 18.27, text: " wird"), W(t: 18.45, text: " das")], cut: 18.26)
        let gapPrev = [W(t: 17.9, text: " dann")]
        let gap = StreamCut.merge(prev: gapPrev, spill: [W(t: 18.28, text: " wird"), W(t: 18.5, text: " es")],
                                  next: [W(t: 17.92, text: " dann"), W(t: 18.22, text: " wird"), W(t: 18.48, text: " es")], cut: 18.26)
        let rep = StreamCut.merge(prev: [W(t: 18.0, text: " wenn")], spill: [],
                                  next: [W(t: 18.0, text: " wenn"), W(t: 18.45, text: " wenn"), W(t: 18.7, text: " wir")], cut: 18.2)
        // „die Die“ aus Lucas Aufnahme: beide Fenster sahen „die“, Zeitraster 0,25 s versetzt, groß/klein verschieden
        let dieDie = StreamCut.merge(prev: [W(t: 7.62, text: " dass"), W(t: 7.86, text: " die")], spill: [],
                                     next: [W(t: 7.70, text: " dass"), W(t: 8.11, text: " Die"), W(t: 8.32, text: " Zahlen")], cut: 8.0)
        let dieText = StreamCut.text([W(t: 7.62, text: " dass"), W(t: 7.86, text: " die")] + dieDie)
        report("Streaming: Kante ohne Doppel („die Die“) und ohne Lücke, echte Wiederholung bleibt",
               StreamCut.text(prev + dup) == "dann wird das" && StreamCut.text(gapPrev + gap) == "dann wird es"
               && StreamCut.text([W(t: 18.0, text: " wenn")] + rep) == "wenn wenn wir" && dieText == "dass die Zahlen",
               "\(StreamCut.text(prev + dup)) | \(StreamCut.text(gapPrev + gap)) | \(StreamCut.text([W(t: 18.0, text: " wenn")] + rep)) | \(dieText)")

        // TDT-Schleife am Ende („Bitte. Bitte. Bitte. Bitte“) -> erstes Vorkommen; Doppelung und 3×-Betonung bleiben
        let loops: [(String, String)] = [
            ("bitte. Bitte. Bitte. Bitte", "bitte."),
            ("Schick mir das bitte. Bitte. Bitte. Bitte", "Schick mir das bitte."),
            ("Das ist sehr sehr gut, ja ja.", "Das ist sehr sehr gut, ja ja."),
            ("weiter, weiter, weiter", "weiter, weiter, weiter"),
            ("Danke danke danke.", "Danke danke danke."),
            ("Danke danke danke danke.", "Danke."),
            ("Okay okay okay okay, weiter so", "Okay, weiter so"),
            ("Die die die die Zahlen  stimmen", "Die Zahlen stimmen"),
            ("Kein Problem.", "Kein Problem."),
            ("…  ", "…  "),
        ]
        let badLoops = loops.filter { StreamCut.collapseRepetitionLoops($0.0) != $0.1 }
            .map { "'\($0.0)' → '\(StreamCut.collapseRepetitionLoops($0.0))'" }
        report("Streaming: Wiederholungs-Schleife ≥ 4× → erstes Wort, „sehr sehr“ und 3×-Betonung bleiben (\(loops.count) Fälle)", badLoops.isEmpty,
               badLoops.joined(separator: "; "))

        let f1 = Fake()
        let (s1, r1) = await replay(audio, fake: f1)
        let tiles = s1.regions.enumerated().allSatisfy { i, r in r.lowerBound == (i == 0 ? 0 : s1.regions[i - 1].upperBound) }
            && s1.regions.last?.upperBound == s1.committedOffset
        let maxWindow = f1.sizes.max() ?? 0
        report("Streaming: Koordinator mit Kontext, Stücke lückenlos, jedes Wort genau einmal (0 verloren, 0 doppelt)",
               r1 != nil && tiles && r1?.text == expected(audio.count) && (r1?.chunks ?? 0) >= 2
               // erstes Stück entsteht erst bei 25 s und darf bis kurz davor reichen (FluidAudio teilt intern wie im Einzeldurchgang)
               && maxWindow <= max(StreamCut.startAfter, StreamCut.leftContext + StreamCut.forceTo) + StreamCut.rightContext,
               "Bereiche \(s1.regions.map { String(format: "%.2f–%.2f", Double($0.lowerBound) / 16_000, Double($0.upperBound) / 16_000) }), "
               + "Fenster ≤ \(String(format: "%.1f", Double(maxWindow) / 16_000)) s, Rest \(String(format: "%.1f", r1?.tailSeconds ?? -1)) s")
        // 3 min nonstop mit gelegentlichen Pausen: lange Diktate verlieren nichts
        let long = speech(seconds: 180, pauses: stride(from: 7.0, to: 180, by: 11.3).map { ($0, 0.3) }, seed: 7)
        let f5 = Fake()
        let (s5, r5) = await replay(long, fake: f5)
        report("Streaming: 3 min, \(s5.regions.count) Stücke, jedes Wort genau einmal", r5?.text == expected(long.count) && s5.regions.count >= 8,
               "Rest \(String(format: "%.1f", r5?.tailSeconds ?? -1)) s")

        // ohne Pause 40 s am Stück: erzwungener Schnitt zwischen 12 und 15 s im Tal, nie auf der Spitze
        let nonstop = speech(seconds: 40, pauses: [])
        let forced = StreamCut.simulate(nonstop)
        let first = forced.first ?? 0
        let speechRMS = rms(nonstop, at: nonstop.count / 2, half: 8_000)
        let valley = rms(nonstop, at: first)
        report("Streaming: ohne Pause Schnitt im Tal zwischen 12 und 15 s", (12 * 16_000...15 * 16_000).contains(first) && valley < 0.25 * speechRMS,
               String(format: "Schnitt %.2f s, Pegel %.4f gegen Sprache %.4f", Double(first) / 16_000, valley, speechRMS))

        // Alltagsdiktate (< 25 s, auch Lucas 10,46-s-Aufnahme): kein Schnitt, ein Durchgang wie bisher
        let short = speech(seconds: 24.5, pauses: [(5.5, 0.5), (10.2, 0.4), (15.0, 0.5), (20.1, 0.4)])
        let ten = speech(seconds: 10.46, pauses: [(7.9, 0.3)])
        let f2 = Fake(), f6 = Fake()
        let (_, r2) = await replay(short, fake: f2)
        let (_, r6) = await replay(ten, fake: f6)
        report("Streaming: < 25 s in einem Durchgang (kein Stück, volle Erkennung)",
               StreamCut.startAfter == 25 * 16_000 && StreamCut.simulate(short).isEmpty && r2 == nil && f2.sizes.isEmpty
               && r6 == nil && f6.sizes.isEmpty, "\(f2.sizes) \(f6.sizes)")

        // Fehler in einem Stück -> nil (volle Erkennung), Parakeet-Boosting (enabled = false) -> nil
        let f3 = Fake(); f3.failOn = 1
        let (s3, r3) = await replay(audio, fake: f3)
        let f4 = Fake()
        let (_, r4) = await replay(audio, fake: f4, enabled: false)
        report("Streaming: Stück-Fehler oder Parakeet-Boosting → volle Erkennung", r3 == nil && s3.failed && r4 == nil && f4.sizes.isEmpty,
               "Fehler→\(r3 == nil ? "voll" : "stream") Boosting→\(r4 == nil ? "voll" : "stream")")

        // Pipeline übernimmt vorerkannten Text: keine zweite Erkennung, gleiche native Nachbearbeitung und Einfügen
        do {
            let r = PipelineContracts.Rig()
            let local: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "DOPPELT", ms: 999) }
            let out = await r.pipeline(local: local).run(samples: [Int16](repeating: 0, count: 16_000), r.req("x", mode: .chat),
                                                         recognized: ("erstes stück zweites stück", 70))
            let empty = await r.pipeline(local: local).run(samples: [Int16](repeating: 0, count: 16_000), r.req("x"), recognized: ("  ", 1))
            let loopLocal: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "Danke dir. Bitte. Bitte. Bitte. Bitte", ms: 70) }
            let r2 = PipelineContracts.Rig()
            let looped = await r2.pipeline(local: loopLocal).run(samples: StreamingContracts.speech(seconds: 2, pauses: []), r2.req("x", mode: .chat))
            report("Pipeline: Einzeldurchgang ohne TDT-Schleife („Bitte. Bitte. Bitte.“ → „Bitte.“)",
                   r2.pasted.first == "Danke dir. Bitte.", "\(r2.pasted) \(looped.kind)")
            report("Streaming: Pipeline nutzt vorerkannten Text, leer → volle Erkennung",
                   out.route == .neuralEngine && out.sttMs == 70 && r.pasted.first == "erstes stück zweites stück"
                   && empty.text == "DOPPELT", "\(r.pasted)")
        }
    }
}
