import AVFAudio
import Foundation
import os
import TellMeetings

/// Strictly RAM-only fixed-capacity circular buffer for Move 37 (`D-019 E1`):
/// holds up to `maxDurationSeconds` (default 60 s) of 16 kHz mono `Int16` PCM audio (~1.92 MB max)
/// while Tell's Warm Session keepalive is armed.
///
/// Hard invariants:
/// - ZERO disk I/O anywhere in this type (`FileManager` is never touched).
/// - Zeroes its backing memory immediately on `drain()` and `clear()` (e.g. when Warm Session expires).
/// - Thread-safe for real-time `AVAudioEngine` tap callbacks via `OSAllocatedUnfairLock`.
///
/// Build 21 (P0 #3): while a meeting records, the spool reads with `peek()` and only advances
/// with `commit(from:count:)` once the samples are on disk. Every sample carries a monotonic
/// sequence number, so audio the tap overwrote before it was written shows up as a gap
/// (`droppedFrames`, and a jump in `peek().start`) instead of vanishing silently.
///
/// Build 21 (P1 #10): hardware audio is resampled as one continuous stream. Input frames that do
/// not fill a whole output sample (4,096 frames at 48 kHz make 1,365⅓ samples at 16 kHz) and the
/// interpolation phase carry over to the next callback, so ten hours stay sample-accurate instead
/// of drifting by about 8.8 s.
nonisolated final class TellAudioRingBuffer: @unchecked Sendable {
    static let defaultSampleRate: Int = 16_000
    static let defaultMaxDurationSeconds: TimeInterval = 60.0

    let sampleRate: Int
    let capacitySamples: Int

    private struct State {
        var storage: [Int16] = []
        var writeIndex: Int = 0
        var count: Int = 0
        /// Sequence number one past the newest sample ever appended. Never goes back.
        var writeSequence: Int64 = 0
        /// Samples overwritten before anyone read them, since the last `take`/`drain`/`clear`.
        var droppedFrames: Int = 0
        /// Where the hardware stream's resampling stands between two callbacks.
        var resampler = StreamResampler()

        var readSequence: Int64 { writeSequence - Int64(count) }

        mutating func noteAppended(_ n: Int, capacity cap: Int) {
            let overflow = count + n - cap
            if overflow > 0 { droppedFrames += overflow }
            writeSequence += Int64(n)
            count = min(cap, count + n)
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var maxDurationSeconds: TimeInterval {
        TimeInterval(capacitySamples) / TimeInterval(sampleRate)
    }

    init(
        maxDurationSeconds: TimeInterval = TellAudioRingBuffer.defaultMaxDurationSeconds,
        sampleRate: Int = TellAudioRingBuffer.defaultSampleRate
    ) {
        self.sampleRate = max(1, sampleRate)
        self.capacitySamples = max(1, Int((max(0.01, maxDurationSeconds) * Double(self.sampleRate)).rounded()))
    }

    var bufferedSampleCount: Int {
        lock.withLock { $0.count }
    }

    var bufferedSeconds: TimeInterval {
        TimeInterval(bufferedSampleCount) / TimeInterval(sampleRate)
    }

    var isEmpty: Bool {
        bufferedSampleCount == 0
    }

    /// Samples the tap overwrote before they were read, since the last `take`, `drain` or `clear`.
    /// While a meeting records, anything above zero is audio that never reached the spool.
    var droppedFrames: Int {
        lock.withLock { $0.droppedFrames }
    }

    /// Sequence number one past the newest sample (monotonic across `take`/`drain`/`clear`).
    var writeSequence: Int64 {
        lock.withLock { $0.writeSequence }
    }

    /// Appends 16 kHz mono `Int16` PCM samples into the circular RAM buffer, overwriting
    /// the oldest samples once `capacitySamples` is reached.
    func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        samples.withUnsafeBufferPointer { append($0) }
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) {
        guard let base = samples.baseAddress, samples.count > 0 else { return }
        let n = samples.count
        let cap = capacitySamples

        lock.withLockUnchecked { state in
            if state.storage.count != cap {
                state.storage = [Int16](repeating: 0, count: cap)
                state.writeIndex = 0
                state.count = 0
            }

            if n >= cap {
                let startOffset = n - cap
                state.storage.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: base.advanced(by: startOffset), count: cap)
                }
                state.writeIndex = 0
                state.noteAppended(n, capacity: cap)
                return
            }

            let firstPart = min(n, cap - state.writeIndex)
            let secondPart = n - firstPart
            state.storage.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                dstBase.advanced(by: state.writeIndex).update(from: base, count: firstPart)
                if secondPart > 0 {
                    dstBase.update(from: base.advanced(by: firstPart), count: secondPart)
                }
            }
            state.writeIndex = (state.writeIndex + n) % cap
            state.noteAppended(n, capacity: cap)
        }
    }

    /// Converts an arbitrary hardware `AVAudioPCMBuffer` to 16 kHz mono `Int16` and appends it to RAM,
    /// continuing the stream of the previous buffer (P1 #10).
    @discardableResult
    func appendPCMBuffer(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let sourceRate = buffer.format.sampleRate
        let target = Double(sampleRate)
        if abs(sourceRate - target) < 0.5, buffer.int16ChannelData != nil, buffer.format.channelCount == 1 {
            // Already 16 kHz mono Int16: nothing to resample.
            let converted = Self.convertTo16kMonoInt16(buffer, targetSampleRate: target)
            lock.withLock { $0.resampler = StreamResampler() }
            if !converted.isEmpty { append(converted) }
            return converted
        }
        guard let mono = Self.monoFloat(buffer), sourceRate > 0 else { return [] }
        let converted = lock.withLock { state in
            AudioConvert.int16(state.resampler.resample(mono, from: sourceRate, to: target))
        }
        if !converted.isEmpty {
            append(converted)
        }
        return converted
    }

    /// The microphone's tap, about ten times a second: hardware Float32 mono at a whole
    /// multiple of 16 kHz (48 kHz on every iPhone) goes straight into the ring, averaged over
    /// the ratio exactly as `appendPCMBuffer` does, under the lock: no array, no allocation per
    /// buffer. Frames left over at the end of a buffer start the next one's first average (P1 #10).
    /// Any other format takes `appendPCMBuffer`.
    func appendHardwareBuffer(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let format = buffer.format
        let ratio = format.sampleRate / Double(sampleRate)
        let factor = Int(ratio.rounded())
        guard frames > 0, format.channelCount == 1, factor >= 1, abs(ratio - Double(factor)) < 0.000_1,
              let channel = buffer.floatChannelData?[0] else {
            appendPCMBuffer(buffer)
            return
        }
        let cap = capacitySamples
        lock.withLockUnchecked { state in
            state.resampler.continueBoxStream(sourceRate: format.sampleRate)
            let produced = (state.resampler.carryFrames + frames) / factor
            if state.storage.count != cap {
                state.storage = [Int16](repeating: 0, count: cap)
                state.writeIndex = 0
                state.count = 0
            }
            // A buffer longer than the ring keeps only its newest `cap` samples.
            let skipped = max(0, produced - cap)
            var emitted = 0
            var write = state.writeIndex
            var sum = state.resampler.carrySum
            var filled = state.resampler.carryFrames
            state.storage.withUnsafeMutableBufferPointer { destination in
                guard let base = destination.baseAddress else { return }
                for j in 0..<frames {
                    sum += channel[j]
                    filled += 1
                    guard filled == factor else { continue }
                    if emitted >= skipped {
                        let value = sum / Float(factor)
                        base[write] = Int16(max(-1, min(1, value)) * 32_767)
                        write += 1
                        if write == cap { write = 0 }
                    }
                    emitted += 1
                    sum = 0
                    filled = 0
                }
            }
            state.resampler.carrySum = sum
            state.resampler.carryFrames = filled
            guard produced > 0 else { return }
            state.writeIndex = write
            state.noteAppended(produced, capacity: cap)
        }
    }

    /// Returns a chronological snapshot (oldest → newest) without clearing the buffer.
    func snapshot() -> [Int16] {
        lock.withLock { state in
            Self.orderedSamples(from: state, capacity: capacitySamples)
        }
    }

    /// Unread samples, oldest first, without consuming them. `start` is the sequence number of the
    /// first one; `upTo` leaves out anything appended at or after that sequence number.
    func peek(upTo cutoff: Int64? = nil) -> (start: Int64, samples: [Int16]) {
        lock.withLock { state in
            let start = state.readSequence
            var ordered = Self.orderedSamples(from: state, capacity: capacitySamples)
            if let cutoff, cutoff < state.writeSequence {
                ordered.removeLast(min(ordered.count, Int(state.writeSequence - max(cutoff, start))))
            }
            return (start, ordered)
        }
    }

    /// Consumes (and zeroes) the samples `peek()` returned once they are safely on disk.
    /// Samples the tap overwrote meanwhile were still written, so they no longer count as dropped.
    func commit(from start: Int64, count: Int) {
        guard count > 0 else { return }
        let end = start + Int64(count)
        let cap = capacitySamples
        lock.withLock { state in
            let read = state.readSequence
            if read > start {
                let rescued = Int(min(read, end) - start)
                state.droppedFrames = max(0, state.droppedFrames - rescued)
            }
            guard end > read, state.storage.count == cap else { return }
            let consumed = Int(end - read)
            let first = (state.writeIndex - state.count + cap) % cap
            state.storage.withUnsafeMutableBufferPointer { storage in
                let head = min(consumed, cap - first)
                storage[first..<(first + head)].update(repeating: 0)
                if consumed > head { storage[0..<(consumed - head)].update(repeating: 0) }
            }
            state.count -= consumed
        }
    }

    /// Returns all buffered samples in chronological order (oldest → newest), zeroes the backing
    /// RAM storage immediately, and resets the buffer to empty.
    func drain() -> [Int16] {
        lock.withLock { state in
            let ordered = Self.orderedSamples(from: state, capacity: capacitySamples)
            Self.zeroAndRelease(&state)
            return ordered
        }
    }

    /// Allocates the backing RAM before the tap needs it.
    func reserve() {
        lock.withLock { state in
            guard state.storage.count != capacitySamples else { return }
            state = State(
                storage: [Int16](repeating: 0, count: capacitySamples),
                writeSequence: state.writeSequence
            )
        }
    }

    /// `drain()` that keeps the (zeroed) backing RAM, so the tap never has to allocate it again.
    func take() -> [Int16] {
        lock.withLock { state in
            let ordered = Self.orderedSamples(from: state, capacity: capacitySamples)
            if !ordered.isEmpty {
                let start = (state.writeIndex - state.count + capacitySamples) % capacitySamples
                let tail = min(state.count, capacitySamples - start)
                state.storage.withUnsafeMutableBufferPointer { storage in
                    storage[start..<(start + tail)].update(repeating: 0)
                    storage[0..<(state.count - tail)].update(repeating: 0)
                }
            }
            state.writeIndex = 0
            state.count = 0
            state.droppedFrames = 0
            return ordered
        }
    }

    /// Immediately zeroes and releases the backing RAM storage (called when Warm Session stops/expires).
    func clear() {
        lock.withLock { state in
            Self.zeroAndRelease(&state)
        }
    }

    private static func orderedSamples(from state: State, capacity cap: Int) -> [Int16] {
        let count = state.count
        guard count > 0, state.storage.count == cap else { return [] }

        var out = [Int16](repeating: 0, count: count)
        let startIndex = (state.writeIndex - count + cap) % cap
        let firstPart = min(count, cap - startIndex)
        let secondPart = count - firstPart

        state.storage.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: startIndex), count: firstPart)
                if secondPart > 0 {
                    dstBase.advanced(by: firstPart).update(from: srcBase, count: secondPart)
                }
            }
        }
        return out
    }

    private static func zeroAndRelease(_ state: inout State) {
        if !state.storage.isEmpty {
            state.storage.withUnsafeMutableBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                base.initialize(repeating: 0, count: ptr.count)
            }
            state.storage.removeAll(keepingCapacity: false)
        }
        state.writeIndex = 0
        state.count = 0
        state.droppedFrames = 0
        state.resampler = StreamResampler()
    }

    /// Downmixes any `AVAudioPCMBuffer` (Float32 or Int16, any channel layout) to mono Float32.
    static func monoFloat(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }
        let format = buffer.format
        let channels = max(1, Int(format.channelCount))
        if let floatChannelData = buffer.floatChannelData {
            if format.isInterleaved {
                let ptr = UnsafeBufferPointer(start: floatChannelData[0], count: frameCount * channels)
                return AudioConvert.downmix(interleaved: ptr, channels: channels)
            }
            if channels == 1 {
                return Array(UnsafeBufferPointer(start: floatChannelData[0], count: frameCount))
            }
            var mono = [Float](repeating: 0, count: frameCount)
            let scale = 1.0 / Float(channels)
            for c in 0..<channels {
                let ch = floatChannelData[c]
                for i in 0..<frameCount { mono[i] += ch[i] * scale }
            }
            return mono
        }
        guard let int16ChannelData = buffer.int16ChannelData else { return nil }
        let inv = 1.0 / 32_768.0 as Float
        var mono = [Float](repeating: 0, count: frameCount)
        if format.isInterleaved {
            let raw = int16ChannelData[0]
            let scale = inv / Float(channels)
            for f in 0..<frameCount {
                var acc: Float = 0
                for c in 0..<channels { acc += Float(raw[f * channels + c]) }
                mono[f] = acc * scale
            }
        } else {
            let scale = inv / Float(channels)
            for c in 0..<channels {
                let ch = int16ChannelData[c]
                for i in 0..<frameCount { mono[i] += Float(ch[i]) * scale }
            }
        }
        return mono
    }

    /// Converts any `AVAudioPCMBuffer` (Float32 or Int16, mono or multi-channel, any hardware rate)
    /// into 16 kHz mono `Int16` samples using `TellMeetings.AudioConvert`.
    static func convertTo16kMonoInt16(
        _ buffer: AVAudioPCMBuffer,
        targetSampleRate: Double = Double(defaultSampleRate)
    ) -> [Int16] {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }
        let format = buffer.format
        let channels = max(1, Int(format.channelCount))
        let sourceRate = format.sampleRate
        guard sourceRate > 0 else { return [] }

        var monoFloat: [Float]
        if let floatChannelData = buffer.floatChannelData {
            if format.isInterleaved {
                let ptr = UnsafeBufferPointer(start: floatChannelData[0], count: frameCount * channels)
                monoFloat = AudioConvert.downmix(interleaved: ptr, channels: channels)
            } else if channels == 1 {
                monoFloat = Array(UnsafeBufferPointer(start: floatChannelData[0], count: frameCount))
            } else {
                monoFloat = [Float](repeating: 0, count: frameCount)
                let scale = 1.0 / Float(channels)
                for c in 0..<channels {
                    let ch = floatChannelData[c]
                    for i in 0..<frameCount {
                        monoFloat[i] += ch[i] * scale
                    }
                }
            }
        } else if let int16ChannelData = buffer.int16ChannelData {
            let inv = 1.0 / 32_768.0 as Float
            if format.isInterleaved {
                let raw = int16ChannelData[0]
                monoFloat = [Float](repeating: 0, count: frameCount)
                let scale = inv / Float(channels)
                for f in 0..<frameCount {
                    var acc: Float = 0
                    for c in 0..<channels {
                        acc += Float(raw[f * channels + c])
                    }
                    monoFloat[f] = acc * scale
                }
            } else if channels == 1 {
                if abs(sourceRate - targetSampleRate) < 0.5 {
                    return Array(UnsafeBufferPointer(start: int16ChannelData[0], count: frameCount))
                }
                let raw = int16ChannelData[0]
                monoFloat = (0..<frameCount).map { Float(raw[$0]) * inv }
            } else {
                monoFloat = [Float](repeating: 0, count: frameCount)
                let scale = inv / Float(channels)
                for c in 0..<channels {
                    let ch = int16ChannelData[c]
                    for i in 0..<frameCount {
                        monoFloat[i] += Float(ch[i]) * scale
                    }
                }
            }
        } else {
            return []
        }

        let resampled = AudioConvert.resample(monoFloat, from: sourceRate, to: targetSampleRate)
        return AudioConvert.int16(resampled)
    }
}

/// Resampling state that survives between hardware callbacks (Build 21 P1 #10). The same
/// arithmetic as `AudioConvert.resample` (box average over the ratio when downsampling, linear
/// interpolation otherwise), but on one endless stream: frames that did not complete an output
/// sample and the fractional read position carry over. A new source rate starts a new stream.
nonisolated struct StreamResampler: Sendable {
    private(set) var sourceRate: Double = 0
    /// Whole-multiple path (`appendHardwareBuffer`): running sum and count of the current group.
    var carrySum: Float = 0
    var carryFrames = 0
    /// General path: input frames not consumed yet and the read position inside them.
    private var tail: [Float] = []
    private var phase: Double = 0

    /// Prepares the allocation-free path (a new stream when the source rate or the path changed).
    mutating func continueBoxStream(sourceRate rate: Double) {
        guard rate != sourceRate || !tail.isEmpty || phase != 0 else { return }
        self = StreamResampler()
        sourceRate = rate
    }

    /// Resamples the next piece of the stream.
    mutating func resample(_ input: [Float], from rate: Double, to target: Double) -> [Float] {
        if rate != sourceRate || carryFrames != 0 {
            self = StreamResampler()
            sourceRate = rate
        }
        guard !input.isEmpty, rate > 0, target > 0 else { return [] }
        guard abs(rate - target) >= 0.5 else { return input }
        let x = tail + input
        let ratio = rate / target
        let box = max(1, Int(ratio.rounded(.down)))
        // Frames one output sample reads: the box when averaging, two neighbours when interpolating.
        let span = box > 1 ? box : 2
        var out: [Float] = []
        out.reserveCapacity(Int(Double(x.count) / ratio) + 1)
        var position = phase
        while Int(position) + span <= x.count {
            let start = Int(position)
            if box > 1 {
                var acc: Float = 0
                for j in start..<(start + box) { acc += x[j] }
                out.append(acc / Float(box))
            } else {
                let frac = Float(position - Double(start))
                let a = x[start], b = x[start + 1]
                out.append(a + (b - a) * frac)
            }
            position += ratio
        }
        let keep = min(Int(position), x.count)
        tail = Array(x[keep...])
        phase = position - Double(keep)
        return out
    }
}
