import Foundation
import TellCore

/// Erkennung schon beim Sprechen (lange Diktate, ab 25 s): alle ~0,6 s wird geprüft, ob genug unbestätigtes Audio
/// an einer Pause geschnitten werden kann; das Stück läuft dann mit Kontext auf der Neural Engine. Beim Loslassen
/// bleibt nur der Rest (meist wenige Sekunden). Fehlt ein Stück oder ging etwas schief, gibt `finish` nil ->
/// volle Erkennung wie bisher.
@MainActor
final class StreamingASR {
    /// Fenster -> Token mit Startzeit relativ zum Fenster
    typealias Transcribe = @Sendable ([Int16]) async throws -> [StreamCut.Piece]

    /// Zum Messen abschaltbar: SUPERWISPR_STREAMING=0
    nonisolated static var enabled: Bool { ProcessInfo.processInfo.environment["SUPERWISPR_STREAMING"] != "0" }
    /// Frist je Erkennung (Stück oder Rest) wie in der Pipeline; hängt die Neural Engine -> volle Erkennung am Ende
    var budgetMs: @Sendable (Double) -> Double = { DictationPipeline.localDeadline(audioSeconds: $0) * 1000 }

    struct Result: Sendable {
        var text: String
        /// Erkennung des Rests nach dem Loslassen
        var tailMs: Double
        var tailSeconds: Double
        var chunks: Int
        /// Rest schon in der Sprechpause vor dem Loslassen erkannt (Rest-Vorab, kein Lauf nach dem Loslassen)
        var prepared = false
        /// Rest endete am festen Schnitt (Sprechende + 250 ms) statt am Aufnahmeende
        var silenceCut = false
        /// Wörter mit Zeiten ab Aufnahmebeginn (App-Shot-Verweise)
        var words: [StreamCut.Word] = []
    }

    /// Exakter Bereichsleser (App: `AudioCapture.snapshotSamples(in:)`), damit Streaming-Ticks
    /// nur das angefragte Fenster kopieren statt Rest oder linken Kontext doppelt mitzuschleppen.
    private let readRange: (Range<Int>) -> [Int16]
    private let sampleCount: (() -> Int)?
    private let transcribe: Transcribe
    private let ready: @Sendable () async -> Bool
    private(set) var committedOffset = 0
    /// bestätigte Wörter (absolute Zeit) und die Wörter des letzten Fensters hinter dem Schnitt
    private(set) var words: [StreamCut.Word] = []
    private var spill: [StreamCut.Word] = []
    private(set) var chunks = 0
    /// bestätigte Bereiche (Sample-Indizes), lückenlos ab 0
    private(set) var regions: [Range<Int>] = []
    private(set) var failed = false
    /// Rewrite (Auswahl umschreiben) oder Parakeet-Vokabel-Boosting: nichts bestätigen, in einem Stück erkennen.
    /// Cohere streamt trotz aktivem Glossar weiter; das Glossar greift am Ende auf den ganzen Text.
    var enabled = true
    var poll: Duration = .milliseconds(600)
    /// Turbo: Takt für Pegel und Rest-Vorab (Stücke weiter nur jeden `poll`)
    var fastPoll: Duration = .milliseconds(100)
    private var stopped = false
    /// Turbo: Pegel der ganzen Aufnahme (Sprechende erkennen), wie `SpeculativeASR`
    private var activity = SpeechActivity()
    private var fed = 0
    /// Turbo: Rest `[committedOffset, cut)` schon erkannt, während Luca still war
    private var prepared: (committed: Int, cut: Int, words: [StreamCut.Word])?
    private var lastPrepare: TimeInterval?
    private(set) var prepareRuns = 0
    private let clock: () -> TimeInterval
    private var loop: Task<Void, Never>?
    private var inFlight: Task<Void, Never>?

    init(read: @escaping (Int) -> [Int16], ready: @escaping @Sendable () async -> Bool, transcribe: @escaping Transcribe,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         readRange: ((Range<Int>) -> [Int16])? = nil,
         sampleCount: (() -> Int)? = nil) {
        self.readRange = readRange ?? { range in
            let slice = read(range.lowerBound)
            guard range.upperBound != Int.max else { return slice }
            let count = min(slice.count, max(0, range.upperBound - range.lowerBound))
            return count == slice.count ? slice : Array(slice.prefix(count))
        }
        self.sampleCount = sampleCount
        self.ready = ready
        self.transcribe = transcribe
        self.clock = clock
    }

    func start() {
        let turbo = StreamTurbo.enabled
        loop = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                guard let self else { return }
                let every = turbo ? max(1, Int((self.poll / self.fastPoll).rounded())) : 1
                try? await Task.sleep(for: turbo ? self.fastPoll : self.poll)
                guard !Task.isCancelled else { return }
                n += 1
                // gleiche Stück-Schnitte wie ohne Turbo (alle `poll`), dazwischen nur Pegel und Rest-Vorab
                if n % every == 0 { await self.tick() }
                if turbo { await self.prepareTick() }
            }
        }
    }

    /// Turbo aktiv und schon ein Stück bestätigt: `finish` schneidet bei Stille am Sprechende, Nachlauf unnötig
    var usesSilenceCut: Bool { StreamTurbo.enabled && enabled && !failed && chunks > 0 }

    /// Bisher erkannter Anteil (Samples): bestätigte Stücke plus Rest-Vorab
    var preparedOffset: Int { max(committedOffset, prepared?.committed == committedOffset ? prepared?.cut ?? 0 : 0) }

    /// Turbo-Takt (im Test und Bench direkt aufrufbar): Pegel nachführen; liegen ≥ 250 ms Stille hinter Sprache und ist
    /// seit dem letzten Stück genug Neues da, den Rest `[committedOffset, Sprechende + 250 ms)` schon jetzt erkennen.
    /// Das Fenster ist exakt dasselbe, das `finish` beim Loslassen am selben Schnitt rechnen würde (Bit für Bit gleicher Lauf).
    func prepareTick() async {
        guard !stopped, enabled, !failed, inFlight == nil else { return }
        feedActivity(readRange(fed..<Int.max))
        guard chunks > 0, let cut = activity.cut(), cut - committedOffset >= StreamCut.rate / 2, cut <= fed else { return }
        if let p = prepared, p.committed == committedOffset, p.cut == cut { return }
        if let last = lastPrepare, clock() - last < StreamTurbo.prepareInterval { return }
        guard await ready(), !stopped, enabled, !failed, inFlight == nil else { return }
        let start = tailStart(end: cut)
        let window = readRange(start..<cut)
        guard window.count >= cut - start else { return }
        let committed = committedOffset
        lastPrepare = clock()
        prepareRuns += 1
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            if let words = try? await self.tail(window: window, start: start, committed: committed),
               self.committedOffset == committed {
                self.prepared = (committed, cut, words)
            }
        }
        inFlight = t
        await t.value
        inFlight = nil
    }

    /// Anfang des Rest-Fensters: 2 s linker Kontext. Mit `StreamTurbo.fitWindow` (Standard aus) nie mehr als ein
    /// Encoder-Fenster (15 s) insgesamt; darüber rechnet FluidAudio zwei überlappende Läufe (gemessen 130–190 ms statt
    /// ~70 ms). Mindestens `StreamTurbo.minLeft` Kontext bleibt immer.
    func tailStart(end: Int) -> Int {
        guard StreamTurbo.fitWindow else { return max(0, committedOffset - StreamCut.leftContext) }
        let left = max(StreamTurbo.minLeft, min(StreamCut.leftContext, StreamTurbo.maxWindow - (end - committedOffset)))
        return max(0, committedOffset - left)
    }

    private func feedActivity(_ new: [Int16]) {
        guard !new.isEmpty else { return }
        activity.append(new)
        fed += new.count
    }

    /// Rest-Fenster `[start, …)` erkennen und an die bestätigten Wörter fügen (Wörter ab `committed`).
    private func tail(window w: [Int16], start: Int, committed: Int) async throws -> [StreamCut.Word] {
        let window = Self.paddedForModel(w)
        let rate = Double(StreamCut.rate)
        let pieces = try await transcribe(window)
        guard !pieces.isEmpty else { throw StreamingError.emptySegment }
        return StreamCut.merge(prev: words, spill: spill, next: StreamCut.words(pieces, offset: Double(start) / rate),
                               cut: Double(committed) / rate)
    }

    /// Modell braucht ≥ 0,3 s; vorab reservierter Puffer vermeidet ein zweites Reallokieren beim Auffüllen.
    private static func paddedForModel(_ window: [Int16]) -> [Int16] {
        let minimum = StreamCut.rate / 2
        guard window.count < minimum else { return window }
        var padded = window
        padded.reserveCapacity(minimum)
        padded.append(contentsOf: repeatElement(Int16(0), count: minimum - window.count))
        return padded
    }

    /// Ein Durchgang der Schleife (im Test direkt aufrufbar). Wartet ein laufendes Stück ab.
    func tick() async {
        guard !stopped, enabled, !failed, inFlight == nil else { return }
        // Mindestlänge VOR dem 600-ms-Audio-Snapshot: bei Aufnahmen unter 25 s wird kein einziges Sample kopiert
        // (sonst würde bei einem 20-s-Diktat 20+ Mal das ganze Audio über den Heap kopiert).
        if let sampleCount {
            let available = sampleCount() - committedOffset
            guard available >= StreamCut.startAfter else { return }
        }
        guard await ready(), !stopped, enabled else { return }
        let pending = readRange(committedOffset..<Int.max)
        guard !pending.isEmpty, committedOffset + pending.count >= StreamCut.startAfter,
              let cut = StreamCut.cutPoint(pending) else { return }
        let start = max(0, committedOffset - StreamCut.leftContext)
        let lead = committedOffset - start
        let right = min(StreamCut.rightContext, pending.count - cut)
        let windowEnd = lead + cut + right
        let window: [Int16]
        if lead == 0 {
            window = windowEnd == pending.count ? pending : Array(pending[..<windowEnd])
        } else {
            // Exact range: only the window [left context, cut + right context], never the trailing recording.
            let slice = readRange(start..<(start + windowEnd))
            guard slice.count >= lead + cut else { return }
            window = slice.count == windowEnd ? slice : Array(slice.prefix(windowEnd))
        }
        let rate = Double(StreamCut.rate)
        let offset = Double(start) / rate, cutAt = Double(committedOffset) / rate, end = Double(committedOffset + cut) / rate
        let region = committedOffset..<(committedOffset + cut)
        committedOffset += cut
        let transcribe = self.transcribe
        // eigener Task: ein Stopp bricht das laufende Stück nicht ab, `finish` wartet es ab
        let t = Task { @MainActor [weak self] in
            do {
                let pieces = try await transcribe(window)
                guard let self else { return }
                // Sprachhaltiges Segment, aber der Erkenner liefert leer: Cursor NICHT weiterschieben
                // (A → leer → C darf nie „A C“ werden), sondern vollständige Fallback-Erkennung erzwingen.
                let all = StreamCut.words(pieces, offset: offset)
                let fresh = StreamCut.merge(prev: self.words, spill: self.spill, next: all.filter { $0.t < end }, cut: cutAt)
                guard !pieces.isEmpty, !fresh.isEmpty else {
                    if self.committedOffset == region.upperBound { self.committedOffset = region.lowerBound }
                    self.failed = true
                    NSLog("SuperWispr: Streaming-Stück leer, volle Erkennung beim Loslassen")
                    return
                }
                self.words += fresh
                self.spill = all.filter { $0.t >= end }
                self.regions.append(region)
                self.chunks += 1
            } catch {
                self?.failed = true
                NSLog("SuperWispr: Streaming-Stück fehlgeschlagen (%@), volle Erkennung beim Loslassen", error.localizedDescription)
            }
        }
        inFlight = t
        await t.value
        inFlight = nil
    }

    /// Schleife sofort anhalten (Taste los, Abbruch). Ein laufendes Stück läuft zu Ende.
    func stop() {
        stopped = true
        loop?.cancel()
        loop = nil
    }

    /// Nach dem Loslassen mit allen Samples: laufendes Stück abwarten, nur den Rest (mit linkem Kontext) erkennen,
    /// zusammenfügen. nil = kein Streaming-Ergebnis (zu kurz, Fehler, Frist, leer) -> volle Erkennung.
    func finish(samples: [Int16]) async -> Result? {
        stop()
        if let t = inFlight {
            if case .timedOut = await LocalSTT.withBudget(ms: budgetMs(15), { await t.value }) {
                NSLog("SuperWispr: Streaming-Stück hängt, volle Erkennung")
                return nil
            }
        }
        guard enabled, !failed, chunks > 0, committedOffset <= samples.count else { return nil }
        let t0 = Date()
        // Turbo: fester Schnitt am Sprechende (wie der Einzeldurchgang < 25 s); stimmt er mit dem Rest-Vorab überein,
        // ist der Rest schon erkannt
        var end = samples.count, silenceCut = false
        if StreamTurbo.enabled {
            if fed < samples.count { feedActivity(Array(samples[fed...])) }
            if fed == samples.count, let c = activity.cut(), c <= samples.count {
                end = max(committedOffset, c); silenceCut = true
            }
            if silenceCut, let p = prepared, p.committed == committedOffset, p.cut == end {
                let text = StreamCut.collapseRepetitionLoops(StreamCut.text(words + p.words))
                guard !text.isEmpty else { return nil }
                return Result(text: text, tailMs: Date().timeIntervalSince(t0) * 1000,
                              tailSeconds: Double(samples.count - committedOffset) / Double(StreamCut.rate), chunks: chunks,
                              prepared: true, silenceCut: true, words: words + p.words)
            }
        }
        let tailSeconds = Double(samples.count - committedOffset) / Double(StreamCut.rate)
        var tail: [StreamCut.Word] = []
        if end - committedOffset >= StreamCut.rate / 10 {   // < 100 ms: nur Nachlauf in der Pause
            let start = StreamTurbo.enabled ? tailStart(end: end) : max(0, committedOffset - StreamCut.leftContext)
            let window = Self.paddedForModel(Array(samples[start..<end]))
            let rate = Double(StreamCut.rate)
            let offset = Double(start) / rate, cutAt = Double(committedOffset) / rate
            let transcribe = self.transcribe, pcm = window
            let res = await LocalSTT.withBudget(ms: budgetMs(Double(window.count) / Double(StreamCut.rate))) {
                () async -> Swift.Result<[StreamCut.Piece], Error> in
                do { return .success(try await transcribe(pcm)) } catch { return .failure(error) }
            }
            guard case .done(.success(let pieces)) = res, !pieces.isEmpty else {
                NSLog("SuperWispr: Streaming-Rest fehlgeschlagen, leer oder Frist, volle Erkennung")
                return nil
            }
            tail = StreamCut.merge(prev: words, spill: spill, next: StreamCut.words(pieces, offset: offset), cut: cutAt)
        }
        let text = StreamCut.collapseRepetitionLoops(StreamCut.text(words + tail))
        guard !text.isEmpty else { return nil }
        return Result(text: text, tailMs: Date().timeIntervalSince(t0) * 1000, tailSeconds: tailSeconds, chunks: chunks,
                      silenceCut: silenceCut, words: words + tail)
    }
}

enum StreamingError: Error, LocalizedError {
    case noTimings
    case emptySegment
    var errorDescription: String? {
        switch self {
        case .noTimings: return "Erkennung ohne Zeitstempel"
        case .emptySegment: return "Leeres Streaming-Stück"
        }
    }
}

extension LocalSTT {
    /// Streaming-Fenster: Token mit Startzeit, ohne Gate und ohne Boosting (Kontext-Wörter werden danach verworfen).
    func pieces(samples: [Int16]) async throws -> [StreamCut.Piece] {
        let o = try await transcribe(samples: LocalSTT.floats(samples), gate: .off, timestamps: true)
        if o.text.isEmpty { return [] }
        // ohne Zeitstempel lässt sich der Kontext nicht abschneiden -> Fehler, volle Erkennung beim Loslassen
        guard o.pieces.count == o.tokens.count, !o.pieces.isEmpty else { throw StreamingError.noTimings }
        return zip(o.pieces, o.tokens).map { StreamCut.Piece(text: $0.0, start: $0.1.start) }
    }
}

/// Turbo für lange Diktate (Streaming ab 25 s): Pegel im 100-ms-Takt, Rest-Vorab in Sprechpausen, fester Schnitt am
/// Sprechende statt Nachlauf, Nachlauf-Timer ohne Verzug. Die Stück-Schnitte bleiben exakt wie ohne Turbo.
/// Messung und Entscheidung: `bench/real/long-dictation-turbo.md`. Zum Messen abschaltbar: SUPERWISPR_STREAM_TURBO=0
/// (Bench: `override`).
enum StreamTurbo {
    enum Mode: Sendable { case on, off }
    nonisolated(unsafe) static var override: Mode?
    static var enabled: Bool {
        if let override { return override == .on }
        return ProcessInfo.processInfo.environment["SUPERWISPR_STREAM_TURBO"] != "0"
    }
    /// Rest-Fenster auf ein Encoder-Fenster begrenzen (`tailStart`). Standard aus: auf dem Real-Voice-Testset (455 Clips)
    /// 10–20 ms schneller bei Resten ≥ 13 s, aber 7 Clips besser und 7 schlechter (einmal erfundenes Englisch am Ende)
    /// gegenüber 4/3 ohne. Zum Messen an: SUPERWISPR_STREAM_FIT=1 (`bench/real/long-dictation-turbo.md`).
    nonisolated(unsafe) static var fitOverride: Bool?
    static var fitWindow: Bool { fitOverride ?? (ProcessInfo.processInfo.environment["SUPERWISPR_STREAM_FIT"] == "1") }
    /// Rest-Vorab nur bei neuem Sprechende (geänderter Schnitt), höchstens alle 0,5 s (je Lauf ein Encoder-Fenster,
    /// ~40–80 ms Neural Engine)
    static let prepareInterval: TimeInterval = 0.5
    /// ein Encoder-Fenster von Parakeet (FluidAudio `ASRConstants.maxModelSamples`)
    static let maxWindow = 240_000
    /// Nachlauf-Timer mit enger Toleranz (Standard: das System darf 5–10 ms später wecken, gemessen 41–45 statt 35 ms)
    static var tailTolerance: Duration? { enabled ? .microseconds(500) : nil }
    /// so viel linker Kontext bleibt dem Rest mindestens
    static let minLeft = StreamCut.rate / 2
    /// Pegel-Grundrauschen braucht die letzten 30 s (`SpeechActivity.floorFrames`), plus ein Rahmen Reserve
    static let suffixSamples = SpeechActivity.floorFrames * SpeechActivity.frame + SpeechActivity.frame

    /// Ende einer langen Aufnahme, auf 10-ms-Rahmen ab Aufnahmebeginn ausgerichtet: dieselben Rahmen und dasselbe
    /// Grundrauschen wie die mitlaufende `SpeechActivity` des Streamings, also dieselbe Entscheidung über das Sprechende.
    static func alignedSuffixStart(count: Int) -> Int {
        max(0, (count - suffixSamples) / SpeechActivity.frame * SpeechActivity.frame)
    }

    /// Nachlauf (35 ms) nötig? < 25 s wie bisher (`SpeechActivity.needsTail`). Lange Aufnahme mit laufendem Streaming:
    /// nur ohne ≥ 250 ms Stille am Ende, denn sonst erkennt der Rest ohnehin nur bis Sprechende + 250 ms.
    static func needsTail(_ samples: [Int16], streaming: Bool) -> Bool {
        guard SpeechActivity.adaptiveTailEnabled else { return true }
        if samples.count <= SpeculationPolicy.maxSamples { return SpeechActivity.needsTail(samples[...]) }
        guard enabled, streaming else { return true }
        return SpeechActivity(samples[alignedSuffixStart(count: samples.count)...]).cut() == nil
    }
}
