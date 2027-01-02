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
    /// Inkrementell sortiertes Gleitfenster der letzten `floorFrames` Werte (max. 3000 Floats, allokationsfrei im Takt)
    private var windowSorted: [Float] = []
    /// Gecachtes 10-%-Perzentil des Gleitfensters: O(1)-Lesezugriff ohne Sortieren pro `cut()`/`threshold()`.
    private var cachedFloorDb: Float = -120
    /// so viele Samples stecken in `db` (ohne angefangenen Rahmen)
    var samples: Int { db.count * Self.frame }

    mutating func append(_ s: some Collection<Int16>) {
        guard !s.isEmpty else { return }
        carry.append(contentsOf: s)
        let n = carry.count / Self.frame
        guard n > 0 else { return }
        let oldCount = db.count
        reserveFrames(n)
        var f = [Float](repeating: 0, count: Self.frame)
        carry.withUnsafeBufferPointer { p in
            for i in 0..<n {
                vDSP_vflt16(p.baseAddress! + i * Self.frame, 1, &f, 1, vDSP_Length(Self.frame))
                var ms: Float = 0
                vDSP_measqv(f, 1, &ms, vDSP_Length(Self.frame))
                ms /= 32768 * 32768
                db.append(ms > 1e-12 ? 10 * log10f(ms) : -120)
            }
        }
        dropFrames(n)
        updateFloor(from: oldCount)
    }

    /// Hot path for the 100-ms ticks: process frames straight from the snapshot without copying them into `carry` first.
    mutating func append(_ s: [Int16]) { s.withUnsafeBufferPointer { appendContiguous($0) } }
    mutating func append(_ s: ArraySlice<Int16>) { s.withUnsafeBufferPointer { appendContiguous($0) } }

    private mutating func appendContiguous(_ p: UnsafeBufferPointer<Int16>) {
        guard let base = p.baseAddress, !p.isEmpty else { return }
        guard carry.isEmpty else {
            carry.append(contentsOf: p)
            let n = carry.count / Self.frame
            guard n > 0 else { return }
            let oldCount = db.count
            reserveFrames(n)
            var f = [Float](repeating: 0, count: Self.frame)
            carry.withUnsafeBufferPointer { cp in
                for i in 0..<n {
                    vDSP_vflt16(cp.baseAddress! + i * Self.frame, 1, &f, 1, vDSP_Length(Self.frame))
                    var ms: Float = 0
                    vDSP_measqv(f, 1, &ms, vDSP_Length(Self.frame))
                    ms /= 32768 * 32768
                    db.append(ms > 1e-12 ? 10 * log10f(ms) : -120)
                }
            }
            dropFrames(n)
            updateFloor(from: oldCount)
            return
        }
        let n = p.count / Self.frame
        guard n > 0 else {
            carry.append(contentsOf: p)
            return
        }
        let oldCount = db.count
        reserveFrames(n)
        var f = [Float](repeating: 0, count: Self.frame)
        for i in 0..<n {
            vDSP_vflt16(base + i * Self.frame, 1, &f, 1, vDSP_Length(Self.frame))
            var ms: Float = 0
            vDSP_measqv(f, 1, &ms, vDSP_Length(Self.frame))
            ms /= 32768 * 32768
            db.append(ms > 1e-12 ? 10 * log10f(ms) : -120)
        }
        let used = n * Self.frame
        if used < p.count {
            carry.append(contentsOf: UnsafeBufferPointer(start: base + used, count: p.count - used))
        }
        updateFloor(from: oldCount)
    }

    /// Geometric growth keeps the 30-s dB ring amortised O(1); reserving exactly `count + n` each tick reallocated
    /// the whole array on every 100-ms tick for long dictations.
    private mutating func reserveFrames(_ n: Int) {
        let need = db.count + n
        guard need > db.capacity else { return }
        db.reserveCapacity(max(need, max(64, db.capacity * 2)))
    }

    private mutating func dropFrames(_ n: Int) {
        let used = n * Self.frame
        if used == carry.count { carry.removeAll(keepingCapacity: true) } else { carry.removeFirst(used) }
    }

    private mutating func rebuildWindowSorted() {
        let suffix = db.suffix(Self.floorFrames)
        if suffix.count > windowSorted.capacity {
            windowSorted.reserveCapacity(min(Self.floorFrames, max(suffix.count, max(64, windowSorted.capacity * 2))))
        }
        windowSorted.removeAll(keepingCapacity: true)
        windowSorted.append(contentsOf: suffix)
        windowSorted.sort()
    }

    /// Aktualisiert `windowSorted` und `cachedFloorDb` einmal je `append` (bitgleich zu `db.suffix(3000).sorted()`).
    private mutating func updateFloor(from oldCount: Int) {
        let added = db.count - oldCount
        guard added > 0 else { return }
        if added > 64 || oldCount == 0 {
            rebuildWindowSorted()
        } else {
            let targetCount = min(Self.floorFrames, db.count)
            if targetCount > windowSorted.capacity {
                windowSorted.reserveCapacity(min(Self.floorFrames, max(targetCount, max(64, windowSorted.capacity * 2))))
            }
            for i in oldCount..<db.count {
                let incoming = db[i]
                if i < Self.floorFrames {
                    let insIdx = Self.lowerBound(windowSorted, in: 0..<windowSorted.count, for: incoming)
                    windowSorted.insert(incoming, at: insIdx)
                } else {
                    let outgoing = db[i - Self.floorFrames]
                    if outgoing == incoming { continue }
                    let remIdx = Self.lowerBound(windowSorted, in: 0..<windowSorted.count, for: outgoing)
                    guard remIdx < windowSorted.count, windowSorted[remIdx] == outgoing else {
                        rebuildWindowSorted()
                        break
                    }
                    if incoming > outgoing {
                        let insIdx = Self.lowerBound(windowSorted, in: (remIdx + 1)..<windowSorted.count, for: incoming)
                        let target = insIdx - 1
                        if target > remIdx {
                            let moveCount = target - remIdx
                            windowSorted.withUnsafeMutableBufferPointer { buf in
                                guard let base = buf.baseAddress else { return }
                                _ = memmove(base + remIdx, base + remIdx + 1, moveCount * MemoryLayout<Float>.stride)
                            }
                        }
                        windowSorted[target] = incoming
                    } else {
                        let insIdx = Self.lowerBound(windowSorted, in: 0..<remIdx, for: incoming)
                        if insIdx < remIdx {
                            let moveCount = remIdx - insIdx
                            windowSorted.withUnsafeMutableBufferPointer { buf in
                                guard let base = buf.baseAddress else { return }
                                _ = memmove(base + insIdx + 1, base + insIdx, moveCount * MemoryLayout<Float>.stride)
                            }
                        }
                        windowSorted[insIdx] = incoming
                    }
                }
            }
        }
        if windowSorted.isEmpty {
            cachedFloorDb = -120
        } else {
            let idx = min(windowSorted.count - 1, max(0, Int(Double(windowSorted.count - 1) * 0.10)))
            cachedFloorDb = windowSorted[idx]
        }
    }

    private static func lowerBound(_ a: [Float], in range: Range<Int>, for value: Float) -> Int {
        var lo = range.lowerBound
        var hi = range.upperBound
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if a[mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    init() {}
    init(_ s: some Collection<Int16>) { append(s) }

    var floorDb: Float { cachedFloorDb }

    func threshold(strict: Bool = false) -> Float {
        let t = max(floorDb + SpeechGate.margin, SpeechGate.absMin)
        return strict ? t - Self.strictBonus : t
    }

    /// Anzahl lauter Rahmen (dieselbe Schwelle wie `SpeechGate`: Grundrauschen + 10 dB und über −45 dBFS).
    var loudFrames: Int { loudFrames(strict: false) }

    func loudFrames(strict: Bool) -> Int {
        let thr = threshold(strict: strict)
        return db.reduce(0) { $0 + ($1 > thr ? 1 : 0) }
    }

    /// Früh abbrechende Prüfung für `minLoudFrames` (scannt höchstens bis die Schwelle erreicht ist).
    func hasAtLeastLoudFrames(_ minimum: Int, strict: Bool = false) -> Bool {
        guard minimum > 0 else { return true }
        let thr = threshold(strict: strict)
        var count = 0
        for d in db where d > thr {
            count += 1
            if count >= minimum { return true }
        }
        return false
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
    /// Mindestens so viele 10-ms-Rahmen über der Sprachschwelle, bevor spekuliert wird (0 = alte Regel).
    var minLoudFrames: Int

    init(pauseFrames: Int, minInterval: TimeInterval, pollMs: Int, minLoudFrames: Int = 0) {
        self.pauseFrames = pauseFrames
        self.minInterval = minInterval
        self.pollMs = pollMs
        self.minLoudFrames = minLoudFrames
    }

    /// `SpeechGate.minLoudSeconds` in 10-ms-Rahmen von `SpeechActivity` (0,25 s = 25 Rahmen).
    static let gateLoudFrames = Int((SpeechGate.minLoudSeconds * Double(SpeechActivity.rate)
        / Double(SpeechActivity.frame)).rounded(.up))

    static let standard = SpeculationProfile(pauseFrames: 25, minInterval: 1.5, pollMs: 100)
    static let cohereMetal = SpeculationProfile(pauseFrames: 10, minInterval: 0.45, pollMs: 40,
                                                minLoudFrames: gateLoudFrames)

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
        // Metal-Spekulation erst ab derselben Lautdauer wie SpeechGate: Klicks/Rauschen lösen keinen Modelllauf aus.
        guard a.hasAtLeastLoudFrames(profile.minLoudFrames) else { return nil }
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
    /// gestartete Läufe / verworfene Ergebnisse (weitergesprochen, Fehler) / tatsächlich beim Loslassen verwendete Läufe
    private(set) var runs = 0
    private(set) var discarded = 0
    private(set) var used = 0
    /// Nach so vielen verworfenen Spekulationsläufen in einer Aufnahme wird die Spekulation adaptiv pausiert.
    nonisolated static let adaptivePauseAfter = 2
    private(set) var adaptivelyPaused = false
    var isAdaptivelyPaused: Bool { adaptivelyPaused }
    var isStopped: Bool { stopped }
    /// Kleine Diagnose: verwertete vs. verworfene Vorab-Läufe dieser Aufnahme.
    var stats: (used: Int, discarded: Int) { (used, discarded) }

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
                guard let self, !self.adaptivelyPaused else { return }
                let poll = self.poll
                try? await Task.sleep(for: poll)
                guard !Task.isCancelled, !self.stopped, !self.adaptivelyPaused else { return }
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
        let room = max(0, SpeculationPolicy.maxSamples - min(fed, SpeculationPolicy.maxSamples))
        if room > 0 {
            let take = new.prefix(room)
            activity.append(Array(take))
            pcm.append(contentsOf: take)
        }
        fed += new.count
    }

    private func checkAdaptivePause() {
        guard !adaptivelyPaused, discarded >= Self.adaptivePauseAfter else { return }
        adaptivelyPaused = true
        loop?.cancel()
        loop = nil
        NSLog("SuperWispr: Vor-Erkennung pausiert nach %d verworfenen Läufen (%d verwendet)", discarded, used)
    }

    /// Ergebnis verwerfen, sobald sich der Schnitt ändert (wieder gesprochen)
    private func invalidateIfSpoken() {
        if let r = result, activity.cut(margin: profile.pauseFrames) != r.cut {
            result = nil
            discarded += 1
            checkAdaptivePause()
        }
    }

    /// Ein Durchgang der Schleife (im Test direkt aufrufbar). Startet höchstens einen Lauf, wartet ihn nicht ab.
    func tick() async {
        guard !stopped, !adaptivelyPaused else { return }
        if fed > SpeculationPolicy.maxSamples {
            // Jenseits von 25 s übernimmt das Streaming; keine leeren Polls über eine 20-Minuten-Aufnahme.
            stop()
            return
        }
        feed(read(fed))
        if fed > SpeculationPolicy.maxSamples || activity.samples > SpeculationPolicy.maxSamples {
            stop()
            return
        }
        invalidateIfSpoken()
        guard !adaptivelyPaused, inFlight == nil, result == nil,
              let cut = SpeculationPolicy.start(activity, now: clock(), lastStart: lastStart, profile: profile), cut <= pcm.count else { return }
        guard await ready(), !stopped, !adaptivelyPaused, inFlight == nil, result == nil else { return }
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
            if let out, self.activity.cut(margin: pauseFrames) == cut {
                self.result = (cut, terms, out)
            } else {
                self.discarded += 1
                self.checkAdaptivePause()
            }
        }
    }

    /// Nach dem Loslassen mit allen Samples: Treffer (fertiger Text für `[0, finalCut)`) oder nil (regulärer Weg).
    /// `finalCut` ist der Schnitt, den der reguläre Einzeldurchgang nehmen würde (`SpeculationPolicy.finalCut`).
    func take(final samples: [Int16], terms: [String]) async -> Hit? {
        stop()
        guard samples.count <= SpeculationPolicy.maxSamples else { return nil }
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
              r.output.status == .notUnderstood || !r.output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        used += 1
        NSLog("SuperWispr: Vor-Erkennung verwendet (%d verwendet, %d verworfen)", used, discarded)
        return Hit(output: r.output, samples: r.cut)
    }

    /// Schnitt des regulären Einzeldurchgangs auf dem schon gelesenen Audio (nach `take`)
    var finalCut: Int? { SpeculationPolicy.finalCut(activity, profile: profile) }

    /// Schleife ohne Ergebnis beenden (Abbruch)
    func cancel() { stop(); result = nil }

    /// Laufenden Vorab-Lauf abwarten (Bench auf virtueller Uhr)
    func settle() async { await inFlight?.value }
}
