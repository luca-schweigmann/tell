import Foundation
import TellCore

/// „Energie & Dehnung“ mit synthetischer Stimme (16-kHz-Sinus, bekannte Wortlängen), ohne Modell und Mikrofon.
@MainActor
enum ExpressiveVoiceSelfTest {
    /// Gesprochenes Wort: Token-Texte, Dauer der Stimme, Pause danach, Lautstärke.
    private struct Spoken {
        var pieces: [String]
        var seconds: Double
        var gap = 0.06
        var amplitude = 6_000.0
    }

    private struct Take {
        var tokens: [(start: Double, end: Double, conf: Float)] = []
        var pieces: [String] = []
        var samples: [Int16] = []
    }

    /// 0,3 s Stille, Wörter als Sinus mit leisem Rauschboden, 0,5 s Stille.
    private static func take(_ words: [Spoken]) -> Take {
        var out = Take()
        func silence(_ s: Double) { for i in 0..<Int((s * 16_000).rounded()) { out.samples.append(Int16((i % 7) - 3)) } }
        silence(0.3)
        for w in words {
            let start = Double(out.samples.count) / 16_000
            for i in 0..<Int((w.seconds * 16_000).rounded()) {
                out.samples.append(Int16(w.amplitude * sin(2 * .pi * 180 * Double(i) / 16_000)))
            }
            let step = w.seconds / Double(w.pieces.count)
            for (n, p) in w.pieces.enumerated() {
                out.pieces.append(p)
                out.tokens.append((start: start + Double(n) * step, end: start + Double(n + 1) * step, conf: 1))
            }
            silence(w.gap)
        }
        silence(0.5)
        return out
    }

    private static func letsGo(_ go: Double, amplitude: Double = 6_000) -> Take {
        take([Spoken(pieces: [" Let", "'", "s"], seconds: 0.22), Spoken(pieces: [" go", "."], seconds: go, amplitude: amplitude)])
    }

    private static func apply(_ text: String, _ t: Take, mode: Mode = .chat, enabled: Bool = true, exclaim: Bool = true) -> String {
        ExpressiveVoice.apply(text: text, tokens: t.tokens, pieces: t.pieces, samples: t.samples, mode: mode, enabled: enabled,
                              allowExclamation: exclaim)
    }

    static func run(report: (String, Bool, String) -> Void) async {
        func check(_ name: String, _ cases: [(got: String, want: String)]) {
            let bad = cases.filter { $0.got != $0.want }.map { "'\($0.got)' statt '\($0.want)'" }
            report(name, bad.isEmpty, bad.isEmpty ? cases.map(\.got).joined(separator: " | ") : bad.joined(separator: "; "))
        }

        check("Dehnung: kurz bleibt, 0,70 s → gooo!, 1,45 s → gooooooo!, 2,0 s gedeckelt", [
            (apply("Let's go.", letsGo(0.22)), "Let's go."),
            (apply("Let's go.", letsGo(0.70)), "Let's gooo!"),
            (apply("Let's go.", letsGo(1.45)), "Let's gooooooo!"),
            (apply("Let's go.", letsGo(2.4)), "Let's gooooooooo!"),
        ])
        let ja = take([Spoken(pieces: [" Ja", ","], seconds: 1.0), Spoken(pieces: [" das"], seconds: 0.2),
                       Spoken(pieces: [" ist"], seconds: 0.18), Spoken(pieces: [" meg", "a", "."], seconds: 0.38)])
        check("Dehnung: gehaltenes „Ja“ am Satzanfang, Rest normal", [(apply("Ja, das ist mega.", ja), "Jaaaaa, das ist mega!")])

        let long = letsGo(1.5)
        check("Dehnung: nie in .code, aus = unverändert, ohne Wortzeiten unverändert", [
            (apply("Let's go.", long, mode: .code), "Let's go."),
            (apply("Let's go.", long, enabled: false), "Let's go."),
            (ExpressiveVoice.apply(text: "Let's go.", tokens: [], pieces: [], samples: long.samples, mode: .chat), "Let's go."),
            (ExpressiveVoice.apply(text: "Let's go.", tokens: long.tokens, pieces: Array(long.pieces.dropLast()), samples: long.samples,
                                   mode: .chat), "Let's go."),
        ])

        let google = take([Spoken(pieces: [" Go", "ogle"], seconds: 1.5), Spoken(pieces: [" go", "ing"], seconds: 1.5)])
        check("Dehnung: „Google going“, „go-Karts“, „go.com“ nie; abweichende Anzahl → unverändert", [
            (apply("Google going", google), "Google going"),
            (apply("Google going", letsGo(1.5)), "Google going"),
            (apply("Die go-Karts auf go.com", letsGo(1.5)), "Die go-Karts auf go.com"),
            (apply("Go, go.", letsGo(1.5)), "Go, go."),
        ])

        let twice = take([Spoken(pieces: [" Go", ","], seconds: 0.25), Spoken(pieces: [" go", "."], seconds: 1.0)])
        let caps = letsGo(1.0)
        let comeOn = take([Spoken(pieces: [" On"], seconds: 1.0), Spoken(pieces: [" come"], seconds: 0.2),
                           Spoken(pieces: [" on", "."], seconds: 1.0)])
        check("Dehnung: Reihenfolge der Vorkommen, GROSS bleibt GROSS, „on“ nur in „come on“, Frage bleibt Frage", [
            (apply("Go, go.", twice), "Go, gooooo!"),
            (apply("LET'S GO.", caps), "LET'S GOOOOO!"),
            (apply("On come on.", comeOn), "On come ooooon!"),
            (apply("Let's go?", caps), "Let's gooooo?"),
            (apply("Let's go...", caps), "Let's gooooo..."),
            (apply("Let's go", caps), "Let's gooooo!"),
        ])

        let early = take([Spoken(pieces: [" Ja", "."], seconds: 1.0), Spoken(pieces: [" Rechnung"], seconds: 0.5),
                          Spoken(pieces: [" folgt", "."], seconds: 0.4)])
        check("Dehnung: „!“ nur im gedehnten letzten Satz, nie wenn der Satz hinter dem Cursor weitergeht", [
            (apply("Ja. Rechnung folgt.", early), "Jaaaaa. Rechnung folgt."),
            (apply("Let's go", caps, exclaim: false), "Let's gooooo"),
            (apply("Let's go ", caps), "Let's gooooo "),
        ])

        let loud = take([Spoken(pieces: [" Das"], seconds: 0.3, amplitude: 4_000), Spoken(pieces: [" ist"], seconds: 0.3, amplitude: 4_000),
                         Spoken(pieces: [" echt"], seconds: 0.4, amplitude: 4_000), Spoken(pieces: [" geil", "."], seconds: 0.5, amplitude: 11_000)])
        // Parakeet-Ende reicht bis zum nächsten Token (Pause dazwischen): ohne hörbare Stimme keine Dehnung
        var paused = letsGo(0.22)
        paused.tokens[paused.tokens.count - 1].end += 1.5
        paused.samples += [Int16](repeating: 0, count: 32_000)
        check("Dehnung: laut gerufenes Schlusswort → nur „!“; Pause im Token-Ende dehnt nichts", [
            (apply("Das ist echt geil.", loud), "Das ist echt geil!"),
            (apply("Let's go.", paused), "Let's go."),
        ])

        // durch die ganze Pipeline: gleiche Erkennung liefert Text, Wortzeiten und Pegel
        let held = letsGo(0.70)
        let local: DictationPipeline.LocalTranscribe = { [pieces = held.pieces, tokens = held.tokens] _, _ in
            var o = LocalSTT.Output(text: "Let's go.", ms: 5)
            o.pieces = pieces; o.tokens = tokens
            return o
        }
        var results: [String] = []
        for (mode, on, app) in [(Mode.chat, true, "x"), (.code, true, "x"), (.chat, false, "x"),
                                (.code, true, "com.t3tools.t3code"), (.code, true, "com.mitchellh.ghostty")] {
            let r = PipelineSelfTest.Rig()
            var q = r.req(app, raw: true, mode: mode)
            q.expressiveVoice = on
            _ = await r.pipeline(local: local).run(samples: held.samples, q)
            results.append(r.pasted.first ?? "-")
        }
        check("Pipeline: Dehnung nach Politur; .code und Schalter aus lassen den Text", [
            // Chat ohne Dehnung: Kontext-Chamäleon setzt einen einzelnen Satz ohne Schlusspunkt
            (results[0], "Let's gooo!"), (results[1], "Let's go."), (results[2], "Let's go"),
        ])
        // Live-Hinweis 29.11.: T3 Code gilt in der Modus-Tabelle als Editor; geschrieben wird dort in den Agent-Chat
        check("Pipeline: Dehnung in T3 Code (Agent-Chat) an, im Terminal weiter aus", [
            (results[3].hasPrefix("Let's gooo") ? "gedehnt" : results[3], "gedehnt"),
            (results[4].contains("goo") ? results[4] : "ungedehnt", "ungedehnt"),
        ])

        let minute = take((0..<80).map { Spoken(pieces: [$0 == 79 ? " go" : " Wort"], seconds: 0.25) })
        let text = String(repeating: "Wort ", count: 79) + "go."
        _ = apply(text, minute)
        let t0 = Date()
        _ = apply(text, minute)
        let ms = Date().timeIntervalSince(t0) * 1000
        report("Dehnung: ~25 s Audio schnell genug (Debug-Build < 250 ms)", ms < 250,
               String(format: "%.1f ms für %.1f s Audio", ms, Double(minute.samples.count) / 16_000))
    }
}
