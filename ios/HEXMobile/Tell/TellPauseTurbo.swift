import Foundation
import TellCore

/// Labs › Schneller fertig bei langen Diktaten (D-020 Turbo), in the App Group. Off until
/// its before/after on the real-voice test set (`bench/real/`) shows it beats one pass.
nonisolated struct TellPauseTurboSettings {
    static let enabledKey = "experiments.pauseTurbo"
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults?.bool(forKey: Self.enabledKey) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Self.enabledKey) }
    }
}

/// Where a long dictation is cut while it's still recording, like the Mac's pause
/// pre-transcription (`StreamCut`): in the middle of a pause of at least `minPause`, never
/// before `minSegment` of speech, so short dictations stay one pass and every cut lands in
/// silence, between words. Silence is quieter than `silenceRMS` or twice the stretch's own
/// noise floor (a car, a café). Without any pause for `forceAfter`, in its quietest 120 ms,
/// which in running speech is a gap between words, as on the Mac; that also bounds what
/// waits in memory.
nonisolated struct TellPauseChunker: Sendable {
    static let rate = 16_000
    /// 10 ms frames.
    static let frame = 160

    var minPause: TimeInterval = 0.7
    var minSegment: TimeInterval = 8
    var forceAfter: TimeInterval = 45
    var silenceRMS: Float = StreamCut.pauseRMS

    /// The cut in `pending` (samples from its start, which is the last cut), or nil to keep
    /// collecting. Everything before the cut is final.
    func cut(in pending: [Int16]) -> Int? {
        let frames = pending.count / Self.frame
        let minFrames = Int(minSegment * 100)
        guard frames > minFrames else { return nil }
        var rms = [Float](repeating: 0, count: frames)
        pending.withUnsafeBufferPointer { samples in
            for f in 0..<frames {
                var sum: Float = 0
                for i in (f * Self.frame)..<((f + 1) * Self.frame) {
                    let v = Float(samples[i]) / 32_768
                    sum += v * v
                }
                rms[f] = (sum / Float(Self.frame)).squareRoot()
            }
        }
        // The noise floor: the quietest tenth of the frames.
        let floor = rms.sorted()[frames / 10]
        let silence = max(silenceRMS, floor * 2)
        // The first pause of `minPause` after `minSegment`: cut in its middle.
        let pauseFrames = Int(minPause * 100)
        var runStart: Int?
        for f in 0..<frames {
            if rms[f] < silence {
                if runStart == nil { runStart = f }
                if let start = runStart, f - start + 1 >= pauseFrames, start + (f - start + 1) / 2 >= minFrames {
                    // Extend to the pause's end (or what has arrived of it).
                    var end = f
                    while end + 1 < frames, rms[end + 1] < silence { end += 1 }
                    return (start + (end - start + 1) / 2) * Self.frame
                }
            } else {
                runStart = nil
            }
        }
        // No pause: past `forceAfter`, in the quietest 120 ms of its last 5 s.
        let forceFrames = Int(forceAfter * 100)
        guard frames >= forceFrames else { return nil }
        let window = 12
        let from = max(minFrames, forceFrames - 500)
        let last = forceFrames - window
        guard last >= from else { return nil }
        var best = from
        var bestEnergy = Float.infinity
        for f in from...last {
            var energy: Float = 0
            for g in f..<(f + window) { energy += rms[g] }
            if energy < bestEnergy {
                bestEnergy = energy
                best = f
            }
        }
        return (best + window / 2) * Self.frame
    }

    /// Every cut over a whole recording, fed as it would arrive (`step` samples at a time).
    func cuts(over samples: [Int16], step: Int = rate) -> [Int] {
        var cuts: [Int] = []
        var committed = 0
        var have = 0
        while have < samples.count {
            have = min(samples.count, have + step)
            while let cut = cut(in: Array(samples[committed..<have])) {
                committed += cut
                cuts.append(committed)
            }
        }
        return cuts
    }

    /// The pieces' texts as one: trimmed, empties dropped, one space between.
    static func stitch(_ parts: [String]) -> String {
        StreamCut.join(parts)
    }
}

/// Reads the 16-bit mono PCM an `AVAudioRecorder` is still writing to a WAV file: finds the
/// `data` chunk once, then returns what was added since the last read. Trusts no chunk size
/// while recording (the recorder writes them at the end).
nonisolated struct TellGrowingWAV {
    private var dataOffset: UInt64?
    private var readTo: UInt64 = 0
    private var leftover: UInt8?
    private(set) var unsupported = false

    mutating func readNew(from url: URL) -> [Int16] {
        guard !unsupported, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        if dataOffset == nil {
            guard let head = try? handle.read(upToCount: 16_384), let found = Self.dataOffset(in: head) else { return [] }
            guard let format = found.format, format == (channels: 1, rate: 16_000, bits: 16) else {
                unsupported = true
                return []
            }
            dataOffset = found.offset
            readTo = found.offset
        }
        guard (try? handle.seek(toOffset: readTo)) != nil, let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        readTo += UInt64(data.count)
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count + 1)
        if let leftover { bytes.append(leftover) }
        bytes.append(contentsOf: data)
        leftover = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        return stride(from: 0, to: bytes.count, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
    }

    static func dataOffset(in head: Data) -> (offset: UInt64, format: (channels: Int, rate: Int, bits: Int)?)? {
        let bytes = [UInt8](head)
        guard bytes.count >= 12, bytes[0..<4] == [0x52, 0x49, 0x46, 0x46] else { return nil }
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var i = 12
        var format: (channels: Int, rate: Int, bits: Int)?
        while i + 8 <= bytes.count {
            let id = String(decoding: bytes[i..<(i + 4)], as: UTF8.self)
            let size = u32(i + 4)
            if id == "fmt ", i + 24 <= bytes.count {
                format = (u16(i + 10), u32(i + 12), u16(i + 22))
            }
            if id == "data" { return (UInt64(i + 8), format) }
            i += 8 + size + (size % 2)
        }
        return nil
    }
}

/// Turbo for the Tell app's long dictations: while the recorder writes, each finished
/// stretch up to a pause (`TellPauseChunker`) is transcribed in the background, one after
/// another, so at Stop only the last stretch is left. Only in the app, where iOS leaves room
/// for it, never in the keyboard extension (`isAllowed`). Whatever goes wrong (a stretch
/// fails, nothing was cut, nothing was heard), `finish` returns nil and the whole recording
/// is transcribed in one pass as before: no dictation loses words to Turbo.
@MainActor
final class TellPauseTurbo {
    typealias Transcribe = @Sendable (URL) async throws -> String

    static func isAllowed(
        engine: DictationEngine,
        enabled: Bool = TellPauseTurboSettings().isEnabled,
        inExtension: Bool = CoreMLCompileGuard.isAppExtension
    ) -> Bool {
        guard enabled, !inExtension else { return false }
        return engine == .parakeetV2 || engine == .parakeetUltra
    }

    private let source: URL?
    private let transcribe: Transcribe
    private let chunker: TellPauseChunker
    private let directory: URL
    private var reader = TellGrowingWAV()
    private var pending: [Int16] = []
    private var pieces: [Task<String?, Never>] = []
    private var poll: Task<Void, Never>?

    /// Pieces handed to the transcriber so far.
    var piecesStarted: Int { pieces.count }

    init(
        source: URL?,
        chunker: TellPauseChunker = TellPauseChunker(),
        directory: URL = FileManager.default.temporaryDirectory,
        transcribe: @escaping Transcribe
    ) {
        self.source = source
        self.chunker = chunker
        self.directory = directory
        self.transcribe = transcribe
    }

    /// Reads the growing recording every `interval`.
    func start(every interval: Duration = .seconds(1)) {
        guard let source else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.ingest(self.reader.readNew(from: source))
            }
        }
    }

    func ingest(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        pending.append(contentsOf: samples)
        while let cut = chunker.cut(in: pending), cut > 0, cut <= pending.count {
            enqueue(Array(pending[0..<cut]))
            pending.removeFirst(cut)
        }
    }

    /// Stops reading and drops what's in flight (a cancelled or replaced dictation).
    func cancel() {
        poll?.cancel()
        poll = nil
        pieces.forEach { $0.cancel() }
        pieces.removeAll()
        pending.removeAll()
    }

    /// After the recorder stopped: the last stretch, then every piece's text joined. nil
    /// means transcribe the whole recording instead.
    func finish() async -> String? {
        poll?.cancel()
        poll = nil
        if let source { ingest(reader.readNew(from: source)) }
        guard !pieces.isEmpty, !reader.unsupported else {
            cancel()
            return nil
        }
        if !pending.isEmpty {
            enqueue(pending)
            pending.removeAll()
        }
        var texts: [String] = []
        for piece in pieces {
            guard let text = await piece.value else {
                cancel()
                return nil
            }
            texts.append(text)
        }
        pieces.removeAll()
        let joined = TellPauseChunker.stitch(texts)
        return joined.isEmpty ? nil : joined
    }

    private func enqueue(_ samples: [Int16]) {
        let previous = pieces.last
        let url = directory.appendingPathComponent("tell-turbo-\(UUID().uuidString).wav")
        let transcribe = transcribe
        pieces.append(Task.detached(priority: .userInitiated) {
            // One piece at a time, in order: the transcriber's model isn't shared.
            _ = await previous?.value
            guard !Task.isCancelled else { return nil }
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                try WavWriter.write(samples: samples, to: url)
                return try await transcribe(url)
            } catch let error as NoSpeechError where error.meansNoSpeech {
                return ""
            } catch {
                return nil
            }
        })
    }
}
