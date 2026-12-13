import Accelerate
import TellCore
import Foundation

/// Sprechende am Pegel erkennen: 10-ms-Rahmen in dBFS, Sprache = über Grundrauschen + 10 dB und über −45 dBFS
/// (dieselbe Schwelle wie das Sprach-Gate). Grundrauschen = 10-%-Perzentil der letzten 30 s.
/// Die strenge Fassung (`strict`) liegt 6 dB tiefer: Sie entscheidet beim Loslassen, ob wirklich nichts mehr gesagt
/// wurde (Treffer der Vor-Erkennung, Nachlauf sparen). Lieber ein Fehlschuss als eine verschluckte leise Silbe.
struct SpeechActivity: Sendable {
    static let frame = 160
    static let rate = 16_000
    static let strictBonus: Float = 6
    /// Grundrauschen aus höchstens so vielen Rahmen (30 s)
    static let floorFrames = 3000

    /// dBFS je vollem 10-ms-Rahmen
    private(set) var db: [Float] = []
    private var carry: [Int16] = []
    /// so viele Samples stecken in `db` (ohne angefangenen Rahmen)
    var samples: Int { db.count * Self.frame }

    mutating func append(_ s: some Collection<Int16>) {
        guard !s.isEmpty else { return }
        carry.append(contentsOf: s)
        let n = carry.count / Self.frame
        guard n > 0 else { return }
        var f = [Float](repeating: 0, count: Self.frame)
        db.reserveCapacity(db.count + n)
        carry.withUnsafeBufferPointer { p in
            for i in 0..<n {
                vDSP_vflt16(p.baseAddress! + i * Self.frame, 1, &f, 1, vDSP_Length(Self.frame))
                var ms: Float = 0
                vDSP_measqv(f, 1, &ms, vDSP_Length(Self.frame))
                ms /= 32768 * 32768
                db.append(ms > 1e-12 ? 10 * log10f(ms) : -120)
            }
        }
        carry.removeFirst(n * Self.frame)
    }

    init() {}
    init(_ s: some Collection<Int16>) { append(s) }

    var floorDb: Float {
        let w = db.suffix(Self.floorFrames)
        guard !w.isEmpty else { return -120 }
        let s = w.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * 0.10)))]
    }

    func threshold(strict: Bool = false) -> Float {
        let t = max(floorDb + SpeechGate.margin, SpeechGate.absMin)
        return strict ? t - Self.strictBonus : t
    }

    /// Rahmen am Ende ohne Sprache
    func trailingSilenceFrames(strict: Bool = false) -> Int {
        let thr = threshold(strict: strict)
        var n = 0
        for d in db.reversed() { if d > thr { break }; n += 1 }
        return n
    }

    /// Irgendein Sprach-Rahmen ab Sample `from` (auf den Rahmen abgerundet: ein angeschnittener Rahmen zählt mit)
    func hasSpeech(fromSample from: Int, strict: Bool = false) -> Bool {
        let start = max(0, from / Self.frame)
        guard start < db.count else { return false }
        let thr = threshold(strict: strict)
        return db[start...].contains { $0 > thr }
    }

    var hasAnySpeech: Bool { hasSpeech(fromSample: 0) }

    /// Fester Schnitt hinter dem Sprechende: letzter Sprach-Rahmen (strenge Schwelle) + 250 ms. nil = weniger als 250 ms
    /// Stille am Ende oder gar keine Sprache. Vor-Erkennung und regulärer Einzeldurchgang erkennen beide genau `[0, cut)`:
    /// Parakeet normiert die Merkmale über die Länge, schon 35 ms mehr Stille ändern sonst Groß-/Kleinschreibung oder
    /// Getrennt-/Zusammenschreibung. Mit demselben Schnitt ist der Treffer Bit für Bit derselbe Lauf.
    func cut(margin: Int = SpeculationPolicy.pauseFrames) -> Int? {
        // Die dB-Liste kennt nur volle 10-ms-Rahmen. Auch ein gerade
        // beginnender Laut muss Nachlauf UND finalen Schnitt verhindern.
        guard AudioStop.partialIsQuiet(carry, thresholdDB: SpeechGate.absMin - Self.strictBonus) else { return nil }
        let t = trailingSilenceFrames(strict: true)
        guard t >= margin, t < db.count else { return nil }
        return (db.count - t + margin) * Self.frame
    }

    /// Hebel 3: Nachlauf nur, wenn er etwas ändern kann. Gemessen auf test400: Bei 100–250 ms Stille am Ende ändern schon
    /// die fehlenden 35 ms Parakeets Ausgabe (+0,025 pp WER). Deshalb entfällt der Nachlauf nur, wenn der reguläre
    /// Einzeldurchgang ohnehin am festen Schnitt (Sprechende + `profile.pauseFrames * 10 ms`) erkennt: Die Nachlauf-Samples
    /// lägen hinter dem Schnitt und würden nie erkannt. Sonst bleibt alles wie bisher (35 ms, bitgleich zu vorher).
    static func needsTail(_ samples: ArraySlice<Int16>, profile: SpeculationProfile = .standard) -> Bool {
        guard samples.count <= SpeculationPolicy.maxSamples else { return true }
        return SpeculationPolicy.finalCut(SpeechActivity(samples), profile: profile) == nil
    }

    /// Umgebung: SUPERWISPR_ADAPTIVE_TAIL=0 schaltet den adaptiven Nachlauf ab (immer 35 ms, für A/B-Messungen)
    static var adaptiveTailEnabled: Bool { ProcessInfo.processInfo.environment["SUPERWISPR_ADAPTIVE_TAIL"] != "0" }
}

/// Abstimmung der Vor-Erkennung auf das aktive Sprachmodell.
/// Parakeet (ANE, p50 360 ms) bleibt unverändert bei 250 ms / 1,5 s / 100 ms; Cohere Metal 4 (GPU, Ø 34 ms)
/// verträgt ein engeres Stille-Fenster und schnelleren Takt für > 50 % Treffer unter 10 ms nach Key-Up.
struct SpeculationProfile: Equatable, Sendable {
    var pauseFrames: Int
    var minInterval: TimeInterval
    var pollMs: Int

    static let standard = SpeculationProfile(pauseFrames: 25, minInterval: 1.5, pollMs: 100)
    static let cohereMetal = SpeculationProfile(pauseFrames: 10, minInterval: 0.45, pollMs: 40)

    static func forBackend(_ backend: CohereBackend?) -> SpeculationProfile {
        backend == .metal ? .cohereMetal : .standard
    }
}

/// Wann ein Vorab-Lauf startet (rein, von App und `--latency-gate` gleich benutzt).
enum SpeculationPolicy {
    /// Standard-Stille hinter Sprache (250 ms, wie `StreamCut.pauseFrames`)
    static let pauseFrames = 25
    /// keiner unter 0,5 s Audio
    static let minSamples = SpeechActivity.rate / 2
    /// ab hier übernimmt das Streaming (`StreamCut.startAfter`), ein Einzeldurchgang wäre zu teuer
    static var maxSamples: Int { StreamCut.startAfter }
    /// höchstens ein Lauf je 1,5 s (Standard für Parakeet)
    static let minInterval: TimeInterval = 1.5

    /// Schnitt für einen Vorab-Lauf jetzt, oder nil
    static func start(_ a: SpeechActivity, now: TimeInterval, lastStart: TimeInterval?,
                      profile: SpeculationProfile = .standard) -> Int? {
        guard a.samples >= minSamples, a.samples <= maxSamples else { return nil }
        if let lastStart, now - lastStart < profile.minInterval { return nil }
        guard let c = a.cut(margin: profile.pauseFrames), c >= minSamples else { return nil }
        return c
    }

    /// Schnitt für den regulären Einzeldurchgang nach dem Loslassen (nil = ganzes Audio, wie bisher):
    /// nur für Alltagsdiktate bis 25 s, darüber übernimmt das Streaming bzw. der Einzeldurchgang auf allem.
    static func finalCut(_ a: SpeechActivity, profile: SpeculationProfile = .standard) -> Int? {
        guard enabled, a.samples <= maxSamples, let c = a.cut(margin: profile.pauseFrames), c >= minSamples else { return nil }
        return c
    }

    /// Umgebung: SUPERWISPR_SPECULATE=0 schaltet Vor-Erkennung und Stille-Schnitt ab (für A/B-Messungen)
    static var enabled: Bool { ProcessInfo.processInfo.environment["SUPERWISPR_SPECULATE"] != "0" }
}

/// Hebel 2: Spekulative Vor-Erkennung am Sprechende. Liegen beim Halten der Taste 250 ms Stille hinter Sprache, läuft
/// schon jetzt der reguläre Einzeldurchgang (gleicher Aufruf wie nach dem Loslassen, inklusive Vokabel-Boosting) auf
/// `[0, cut)`. Spricht Luca weiter, ändert sich der Schnitt und das Ergebnis wird verworfen (ein laufender Lauf endet von
/// selbst, sein Ergebnis zählt nicht). Beim Loslassen ist es nur dann ein Treffer, wenn der reguläre Schnitt exakt
/// derselbe ist: dann wäre der reguläre Lauf Bit für Bit derselbe Aufruf, er ist nur schon erledigt.
@MainActor
final class SpeculativeASR {
    typealias Transcribe = @Sendable ([Int16], [String]) async throws -> LocalSTT.Output

    struct Hit: Sendable {
        var output: LocalSTT.Output
        /// Samples, auf denen erkannt wurde
        var samples: Int
    }

    nonisolated static var enabled: Bool { SpeculationPolicy.enabled }

    private let read: (Int) -> [Int16]
    private let ready: @Sendable () async -> Bool
    private let transcribe: Transcribe
    private let clock: () -> TimeInterval
    let profile: SpeculationProfile
    /// Begriffe der Sitzung (ändern sich, sobald der Kontext gelesen ist); jedes Ergebnis trägt die eigenen
    var boostTerms: [String] = []
    var poll: Duration
    /// Frist beim Loslassen für einen noch laufenden Lauf
    var takeBudgetMs: Double = 400

    private var activity = SpeechActivity()
    /// Nach stop() unveränderlicher Stand inklusive angebrochenem 10-ms-Rahmen.
    /// Beim Loslassen fehlen dann nur die Samples seit dem letzten Poll.
    var stopActivity: (activity: SpeechActivity, fed: Int)? {
        stopped && fed > 0 && fed <= SpeculationPolicy.maxSamples ? (activity, fed) : nil
    }
    private var pcm: [Int16] = []
    private var fed = 0
    private var lastStart: TimeInterval?
    private var inFlight: Task<Void, Never>?
    private var inFlightCut = 0
    private var result: (cut: Int, terms: [String], output: LocalSTT.Output)?
    private var loop: Task<Void, Never>?
    private var stopped = false
    /// gestartete Läufe / verworfene Ergebnisse (weitergesprochen, Fehler)
    private(set) var runs = 0
    private(set) var discarded = 0

    init(read: @escaping (Int) -> [Int16], ready: @escaping @Sendable () async -> Bool, transcribe: @escaping Transcribe,
         profile: SpeculationProfile = .standard,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.read = read
        self.ready = ready
        self.transcribe = transcribe
        self.profile = profile
        self.poll = .milliseconds(profile.pollMs)
        self.clock = clock
        pcm.reserveCapacity(SpeculationPolicy.maxSamples)
    }

    func start() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let poll = self?.poll else { return }
                try? await Task.sleep(for: poll)
                guard !Task.isCancelled, let self, !self.stopped else { return }
                await self.tick()
            }
        }
    }

    func stop() {
        stopped = true
        loop?.cancel()
        loop = nil
    }

    private func feed(_ new: [Int16]) {
        guard !new.isEmpty else { return }
        activity.append(new)
        if fed < SpeculationPolicy.maxSamples { pcm.append(contentsOf: new.prefix(SpeculationPolicy.maxSamples - fed)) }
        fed += new.count
    }

    /// Ergebnis verwerfen, sobald sich der Schnitt ändert (wieder gesprochen)
    private func invalidateIfSpoken() {
        if let r = result, activity.cut(margin: profile.pauseFrames) != r.cut { result = nil; discarded += 1 }
    }

    /// Ein Durchgang der Schleife (im Test direkt aufrufbar). Startet höchstens einen Lauf, wartet ihn nicht ab.
    func tick() async {
        guard !stopped else { return }
        feed(read(fed))
        invalidateIfSpoken()
        guard inFlight == nil, result == nil,
              let cut = SpeculationPolicy.start(activity, now: clock(), lastStart: lastStart, profile: profile), cut <= pcm.count else { return }
        guard await ready(), !stopped, inFlight == nil, result == nil else { return }
        let window = Array(pcm[..<cut])
        let terms = boostTerms
        let transcribe = self.transcribe
        let pauseFrames = profile.pauseFrames
        lastStart = clock()
        runs += 1
        inFlightCut = cut
        inFlight = Task { @MainActor [weak self] in
            let out = try? await transcribe(window, terms)
            guard let self else { return }
            self.inFlight = nil
            if let out, self.activity.cut(margin: pauseFrames) == cut { self.result = (cut, terms, out) } else { self.discarded += 1 }
        }
    }

    /// Nach dem Loslassen mit allen Samples: Treffer (fertiger Text für `[0, finalCut)`) oder nil (regulärer Weg).
    /// `finalCut` ist der Schnitt, den der reguläre Einzeldurchgang nehmen würde (`SpeculationPolicy.finalCut`).
    func take(final samples: [Int16], terms: [String]) async -> Hit? {
        stop()
        if fed < samples.count { feed(Array(samples[fed...])) }
        invalidateIfSpoken()
        let finalCut = SpeculationPolicy.finalCut(activity, profile: profile)
        // laufender Lauf: nur abwarten, wenn er noch ein Treffer werden kann (sonst gleich der reguläre Weg)
        if let t = inFlight, finalCut == inFlightCut {
            if case .timedOut = await LocalSTT.withBudget(ms: takeBudgetMs, { await t.value }) { return nil }
            invalidateIfSpoken()
        }
        guard let r = result, let finalCut, r.cut == finalCut, r.cut <= samples.count,
              // Entscheidend ist das tatsächliche Ergebnis, auch bei Parakeet-Rückfall unter Cohere.
              r.terms == terms || r.output.engine == CohereBackend.metal.statusName || r.output.engine == CohereBackend.coreML.statusName,
              !r.output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Hit(output: r.output, samples: r.cut)
    }

    /// Schnitt des regulären Einzeldurchgangs auf dem schon gelesenen Audio (nach `take`)
    var finalCut: Int? { SpeculationPolicy.finalCut(activity, profile: profile) }

    /// Schleife ohne Ergebnis beenden (Abbruch)
    func cancel() { stop(); result = nil }

    /// Laufenden Vorab-Lauf abwarten (Bench auf virtueller Uhr)
    func settle() async { await inFlight?.value }
}
