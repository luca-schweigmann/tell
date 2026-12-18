import AVFAudio
import Accelerate
import Foundation

/// Erfundene Wörter auf Aufnahmen und in Pausen ohne Sprache. Apples deutsches `SpeechTranscriber`-Modell schreibt auf
/// Rauschen und in die Pause vor dem ersten Satz ein Wort, das niemand gesagt hat. Entschieden wird nie am Wort selbst,
/// nur am Ton in dem Zeitraum, in dem es gesprochen worden sein soll: Hebt sich dort nichts vom Grundrauschen ab, kann es
/// keiner gesagt haben. Im Zweifel bleibt das Wort stehen. Gemessen auf 2.227 synthetischen und freien Clips.
public enum InventedWords {
    public struct Word: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var confidence: Double
        public var text: String
        public init(start: Double, end: Double, confidence: Double, text: String = "") {
            self.start = start; self.end = end; self.confidence = confidence; self.text = text
        }
    }

    /// So viele hörbare 20-ms-Rahmen hat höchstens, was kein Wort ist: ein Tastenklick 1–3, ein kurzes „Gut.“ ≥ 7.
    public static let maxAudibleFrames = 3
    /// Ab so vielen hörbaren Rahmen in 0,6 s ist es wohl Sprache (schnelles Tippen: ≤ 10).
    public static let speechFrames = 14
    /// Ab hier ist sich die Engine sicher genug: das Wort bleibt.
    public static let sureConfidence = 0.9
    /// Erfundene Wörter beginnen mit der Aufnahme (gemessen: auf dem Mac bei 0, auf dem iPhone 13 bis 0,12 s).
    public static let latestStart = 0.3

    /// Wie weit sich jeder 20-ms-Rahmen vom Grundrauschen abhebt, in dB: das zweitstärkste von 13 Frequenzbändern, jedes
    /// gegen sein eigenes Grundrauschen. Der Gesamtpegel reicht nicht: in lautem, gleichmäßigem Lärm (Auto, Lüftung)
    /// ragt Sprache nur in einzelnen Bändern heraus. Blockweise gelesen, höchstens die erste Minute.
    public struct Audibility: Sendable {
        public static let frameSeconds = 0.02
        public static let longest: Double = 60
        static let margin: Float = 10
        static let faint: Float = 6
        static let clearSpeech: Float = 23
        static let shortestFloor = 15   // 0,3 s
        static let edges: [Double] = [150, 300, 450, 600, 800, 1000, 1300, 1600, 2000, 2500, 3100, 3800, 5000, 7000]

        /// dB über dem Grundrauschen, je Rahmen.
        public let excess: [Float]
        /// So weit ragt das Lauteste der Aufnahme heraus, ohne einzelne Klicks.
        let speech: Float
        /// Die ganze Aufnahme ist gelesen.
        public let isComplete: Bool

        /// nil, wenn die Datei nicht lesbar ist: dann wird nichts verworfen.
        public init?(url: URL) {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            self.init(format: file.processingFormat, length: file.length) { (try? file.read(into: $0)) != nil }
        }

        /// Der Anfang einer laufenden Aufnahme: 16 Bit, mono.
        public init?(pcm16 data: Data, sampleRate: Double) {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
            var at = 0
            self.init(format: format, length: AVAudioFramePosition(data.count / 2)) { buffer in
                let count = min(Int(buffer.frameCapacity), data.count / 2 - at)
                guard count > 0, let target = buffer.floatChannelData?[0] else { return false }
                data.withUnsafeBytes { raw in
                    for i in 0..<count { target[i] = Float(raw.loadUnaligned(fromByteOffset: (at + i) * 2, as: Int16.self)) / 32_768 }
                }
                buffer.frameLength = AVAudioFrameCount(count)
                at += count
                return true
            }
        }

        private init?(format: AVAudioFormat, length: AVAudioFramePosition, read: (AVAudioPCMBuffer) -> Bool) {
            guard length > 0 else { return nil }
            let frame = Int((format.sampleRate * Self.frameSeconds).rounded())
            let log2n = vDSP_Length(ceil(log2(Double(max(frame, 2)))))
            let n = 1 << Int(log2n)
            guard frame >= 64, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frame * 50)),
                  let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
            defer { vDSP_destroy_fftsetup(fft) }

            let bins = Self.edges.map { min(n / 2, max(1, Int(($0 / format.sampleRate * Double(n)).rounded(.up)))) }
            let bands = zip(bins, bins.dropFirst()).filter { $0 < $1 }.map { $0..<$1 }
            guard bands.count >= 2 else { return nil }
            var window = [Float](repeating: 0, count: frame)
            vDSP_hann_window(&window, vDSP_Length(frame), Int32(vDSP_HANN_DENORM))
            var padded = [Float](repeating: 0, count: n)
            var real = [Float](repeating: 0, count: n / 2), imag = real, power = real

            let end = min(length, AVAudioFramePosition(Self.longest * format.sampleRate))
            var levels: [Float] = []        // bands.count Werte je Rahmen
            var sounding: [Bool] = []       // digitale Stille ist nie hörbar
            levels.reserveCapacity(Int(end) / frame * bands.count)
            var position: AVAudioFramePosition = 0
            while position < end {
                guard read(buffer), buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return nil }
                position += AVAudioFramePosition(buffer.frameLength)
                for at in stride(from: 0, through: Int(buffer.frameLength) - frame, by: frame) {
                    var meanSquare: Float = 0
                    vDSP_measqv(samples + at * buffer.stride, vDSP_Stride(buffer.stride), &meanSquare, vDSP_Length(frame))
                    sounding.append(meanSquare > 1e-9)
                    guard meanSquare > 1e-9 else {
                        levels.append(contentsOf: repeatElement(-120, count: bands.count))
                        continue
                    }
                    vDSP_vmul(samples + at * buffer.stride, vDSP_Stride(buffer.stride), window, 1, &padded, 1, vDSP_Length(frame))
                    real.withUnsafeMutableBufferPointer { r in
                        imag.withUnsafeMutableBufferPointer { i in
                            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                            padded.withUnsafeBytes {
                                vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(n / 2))
                            }
                            vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                            vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(n / 2))
                        }
                    }
                    power.withUnsafeBufferPointer { p in
                        for band in bands {
                            var mean: Float = 0
                            vDSP_meanv(p.baseAddress! + band.lowerBound, 1, &mean, vDSP_Length(band.count))
                            levels.append(10 * log10f(mean + 1e-12))
                        }
                    }
                }
            }
            isComplete = end == length

            // Grundrauschen ohne die Nullen, die das Mikrofon vor seinem ersten Ton liefert. Nullen danach zählen mit: ein
            // Rauschfilter hat dort die Pausen geleert, sonst wäre die Sprache ihr eigenes Grundrauschen. Bleibt zu wenig
            // übrig, um es zu bestimmen, gilt alles als hörbar.
            let count = bands.count
            let heard = (sounding.firstIndex(of: true) ?? sounding.count)..<sounding.count
            let floors = (0..<count).map { b in
                heard.count < Self.shortestFloor ? -120 : SpeechGate.percentile(heard.map { levels[$0 * count + b] }, 0.20)
            }
            excess = sounding.indices.map { f in
                guard sounding[f] else { return 0 }
                var first = -Float.infinity, second = first
                for b in 0..<count {
                    let over = levels[f * count + b] - floors[b]
                    if over > first { (first, second) = (over, first) } else if over > second { second = over }
                }
                return second
            }
            speech = excess.sorted(by: >).dropFirst(4).first ?? 0
        }

        /// Ob zwischen `start` und `end` (Sekunden) sicher nichts gesagt wurde. Hebt sich die Sprache der Aufnahme nur
        /// wenig vom Lärm ab, kann ein echtes Wort fast darin verschwinden: dann gilt die strengere Grenze.
        public func isQuiet(from start: Double, to end: Double) -> Bool {
            let first = min(excess.count, max(0, Int(start / Self.frameSeconds)))
            let last = min(excess.count, max(first, Int((end / Self.frameSeconds).rounded(.up))))
            func frames(above level: Float) -> Int { excess[first..<last].reduce(0) { $0 + ($1 > level ? 1 : 0) } }
            guard frames(above: Self.margin) <= InventedWords.maxAudibleFrames else { return false }
            return speech >= Self.clearSpeech || holdsNoSpeech || frames(above: Self.faint) <= 2
        }

        /// Die meisten hörbaren Rahmen in 0,6 s am Stück.
        private var densest: Int {
            let width = 30
            var inside = 0, most = 0
            for f in excess.indices {
                inside += excess[f] > Self.margin ? 1 : 0
                if f >= width, excess[f - width] > Self.margin { inside -= 1 }
                most = max(most, inside)
            }
            return most
        }

        /// In der ganzen Aufnahme ist nichts, was ein Wort sein könnte: Stille, gleichmäßiges Rauschen, einzelne Klicks.
        /// Nie für Aufnahmen über `longest`.
        public var holdsNoSpeech: Bool { isComplete && densest <= InventedWords.maxAudibleFrames }

        /// Darin klingt etwas so lang und dicht wie Sprache. Dazwischen (kurzes Wort oder schnelles Tippen) ist es offen.
        public var soundsLikeSpeech: Bool { densest >= InventedWords.speechFrames }
    }

    /// Wie viele Wörter am Anfang erfunden sind: unsicher erkannt, ab dem ersten Augenblick, in ihrem Zeitraum nichts zu hören.
    /// Nur für Engines, deren Wortzeiten den Ton einschließen (Apples `SpeechTranscriber`). Parakeet und
    /// `DictationTranscriber` setzen sie knapp vor das Wort; dort träfe die Regel echte Wörter.
    ///
    /// `quietAfter`: so lange (s) muss es auch nach dem Wort still sein. Das Wortende reicht an das nächste Wort heran, ein
    /// knapp davor gesprochenes echtes Wort sähe sonst erfunden aus.
    public static func leading(_ words: [Word], quietAfter: Double = 0, in audio: @autoclosure () -> Audibility?) -> Int {
        guard let first = words.first, first.start < latestStart, first.confidence < sureConfidence, let audio = audio() else { return 0 }
        return words.prefix { word in
            word.start.isFinite && word.end > word.start && word.confidence < sureConfidence
                && audio.isQuiet(from: word.start, to: word.end + quietAfter)
        }.count
    }

    /// Dasselbe erfundene Wort noch einmal ganz am Ende. Das schreibt das Modell nur, wenn es die Aufnahme schon damit
    /// begonnen hat; ohne `leading` bleibt jedes letzte Wort stehen, denn leise Wortenden klingen oft wie Stille.
    public static func repeatedAtEnd(_ words: [Word], leading: Int, in audio: @autoclosure () -> Audibility?) -> Bool {
        func letters(_ word: Word) -> String { word.text.lowercased().filter(\.isLetter) }
        guard leading > 0, words.count > leading + 1, let last = words.last, last.confidence < sureConfidence,
              last.end > last.start, !letters(last).isEmpty, letters(last) == letters(words[0]), let audio = audio() else { return false }
        return audio.isComplete && audio.isQuiet(from: last.start, to: last.end)
    }

    /// Mehr Wörter erfindet keine Engine auf eine Aufnahme ohne Sprache (gemessen: höchstens 4).
    public static let mostInvented = 8

    /// Ob `text` aus einer Aufnahme ohne jede Sprache stammt. Leerer Text zählt dazu: dann muss keine zweite Engine raten.
    public static func isInvented(_ text: String, from url: URL) -> Bool {
        text.split(whereSeparator: \.isWhitespace).count <= mostInvented && Audibility(url: url)?.holdsNoSpeech == true
    }
}
