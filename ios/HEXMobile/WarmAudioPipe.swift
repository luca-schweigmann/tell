import Accelerate
import AVFAudio
import os

/// The latest mono samples a hardware tap delivered, at the hardware's own rate. Memory is
/// allocated once; appending never allocates. Not thread-safe: its owner's lock guards it.
nonisolated final class HardwareSampleRing {
    let sampleRate: Double
    private let storage: UnsafeMutableBufferPointer<Float>
    private var readIndex = 0
    private(set) var count = 0
    /// Whether samples were overwritten before anyone took them.
    private(set) var hasOverflowed = false

    init(sampleRate: Double, seconds: TimeInterval) {
        self.sampleRate = sampleRate
        storage = .allocate(capacity: max(1, Int(sampleRate * seconds)))
        storage.initialize(repeating: 0)
    }

    deinit {
        storage.deallocate()
    }

    /// Takes the first channel: the iPhone's microphones are mono here. Overwrites the oldest
    /// samples once full. A buffer at another rate (late, from an engine since replaced) is dropped.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == sampleRate else { return }
        let frames = Int(buffer.frameLength)
        let stride = buffer.stride
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<frames { push(channel[i * stride]) }
        } else if let channel = buffer.int16ChannelData?[0] {
            for i in 0..<frames { push(Float(channel[i * stride]) / 32_768) }
        }
    }

    func append(_ other: HardwareSampleRing) {
        guard other.sampleRate == sampleRate else { return }
        for i in 0..<other.count { push(other.storage[(other.readIndex + i) % other.storage.count]) }
    }

    /// Moves up to `capacity` of the oldest samples out.
    func take(into target: UnsafeMutablePointer<Float>, capacity: Int) -> Int {
        let taken = min(count, capacity)
        for i in 0..<taken { target[i] = storage[(readIndex + i) % storage.count] }
        readIndex = (readIndex + taken) % storage.count
        count -= taken
        return taken
    }

    private func push(_ sample: Float) {
        if count == storage.count {
            hasOverflowed = true
            storage[readIndex] = sample
            readIndex += 1
            if readIndex == storage.count { readIndex = 0 }
        } else {
            var index = readIndex + count
            if index >= storage.count { index -= storage.count }
            storage[index] = sample
            count += 1
        }
    }
}

/// The one hardware tap's listeners: what was heard just before a dictation starts, the
/// dictation being recorded, and the meeting recorder. Starting or stopping a dictation only
/// changes this list, so neither the engine nor the audio session notices.
nonisolated final class AudioTapHub: @unchecked Sendable {
    typealias Listener = @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void

    /// Heard before the tap on Dictate, so the first syllable is never cut off.
    static let preRoll: TimeInterval = 0.2

    private struct State {
        var preRoll: HardwareSampleRing?
        var dictation: WarmDictationFile?
        var meeting: Listener?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var meeting: Listener? {
        get { state.withLockUnchecked { $0.meeting } }
        set { state.withLockUnchecked { $0.meeting = newValue } }
    }

    /// The open microphone's rate; nil while it's closed.
    var sampleRate: Double? {
        state.withLockUnchecked { $0.preRoll?.sampleRate }
    }

    /// CoreAudio's tap thread: copies samples, no allocation and no file access.
    func receive(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        let meeting = state.withLockUnchecked { state in
            state.preRoll?.append(buffer)
            state.dictation?.append(buffer)
            return state.meeting
        }
        meeting?(buffer, time)
    }

    /// Before an engine's tap is installed. A dictation in flight carries on at the new rate.
    func prepare(sampleRate: Double) {
        let ring = HardwareSampleRing(sampleRate: sampleRate, seconds: Self.preRoll)
        let dictation = state.withLockUnchecked { state in
            state.preRoll = ring
            return state.dictation
        }
        dictation?.prepare(sampleRate: sampleRate)
    }

    /// Nothing heard stays in memory once the microphone is closed.
    func forgetPreRoll() {
        state.withLockUnchecked { $0.preRoll = nil }
    }

    func start(_ dictation: WarmDictationFile) {
        let replaced = state.withLockUnchecked { state in
            if let heard = state.preRoll { dictation.append(heard) }
            defer { state.dictation = dictation }
            return state.dictation
        }
        replaced?.closeNow()
    }

    func remove(_ dictation: WarmDictationFile) {
        state.withLockUnchecked { state in
            if state.dictation === dictation { state.dictation = nil }
        }
    }
}

/// One warm dictation's recording: the tap's samples, written as they come as a 16 kHz mono
/// 16-bit WAV file on a queue of its own.
nonisolated final class WarmDictationFile: @unchecked Sendable {
    /// Samples wait here for the disk.
    private static let buffered: TimeInterval = 10
    /// A stop waits this long for the buffer the hardware is still filling, with the last words.
    private static let tailLimit: DispatchTimeInterval = .milliseconds(250)
    private static let chunk: AVAudioFrameCount = 8_192

    private struct State {
        /// Usually one; another for each hardware rate the microphone moved to since.
        var rings: [HardwareSampleRing]
        var powerDB: Float = -120
        var isStopping = false
        var hasTail = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let queue = DispatchQueue(label: "app.usetell.Tell.dictation.file", qos: .userInitiated)
    private let arrived: any DispatchSourceUserDataAdd
    private let onClose: @Sendable (WarmDictationFile) -> Void
    private let onWriteFailure: @Sendable () -> Void
    private let writeBuffer: @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    // Only on `queue`.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var result = CaptureResult()
    private var waiting: [CheckedContinuation<CaptureResult, Never>] = []

    init(
        url: URL,
        sampleRate: Double,
        onClose: @escaping @Sendable (WarmDictationFile) -> Void,
        onWriteFailure: @escaping @Sendable () -> Void,
        writeBuffer: @escaping @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) }
    ) throws {
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
            ],
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        state = OSAllocatedUnfairLock(
            uncheckedState: State(rings: [HardwareSampleRing(sampleRate: sampleRate, seconds: Self.buffered)])
        )
        arrived = DispatchSource.makeUserDataAddSource(queue: queue)
        self.onClose = onClose
        self.onWriteFailure = onWriteFailure
        self.writeBuffer = writeBuffer
        arrived.setEventHandler { [weak self] in self?.drain() }
        arrived.activate()
    }

    var powerDB: Float {
        state.withLockUnchecked { $0.powerDB }
    }

    func prepare(sampleRate: Double) {
        guard state.withLockUnchecked({ $0.rings.last?.sampleRate != sampleRate }) else { return }
        let ring = HardwareSampleRing(sampleRate: sampleRate, seconds: Self.buffered)
        state.withLockUnchecked { $0.rings.append(ring) }
    }

    func append(_ heard: HardwareSampleRing) {
        state.withLockUnchecked { $0.rings.last?.append(heard) }
    }

    /// On the tap's thread.
    func append(_ buffer: AVAudioPCMBuffer) {
        state.withLockUnchecked { state in
            guard !state.hasTail else { return }
            state.rings.last?.append(buffer)
            if let channel = buffer.floatChannelData?[0] {
                var rms: Float = 0
                vDSP_rmsqv(channel, vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
                state.powerDB = max(-120, 20 * log10(max(rms, 1e-6)))
            }
            state.hasTail = state.isStopping
        }
        arrived.add(data: 1)
    }

    /// Takes the buffer being filled now as the last one.
    func stop() {
        state.withLockUnchecked { $0.isStopping = true }
        queue.asyncAfter(deadline: .now() + Self.tailLimit) { self.close() }
    }

    func closeNow() {
        queue.async { self.close() }
    }

    /// Returns once the file is closed, with whether all the audio is in it.
    @discardableResult
    func finished() async -> CaptureResult {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.file == nil {
                    continuation.resume(returning: self.result)
                } else {
                    self.waiting.append(continuation)
                }
            }
        }
    }

    private func drain() {
        writeWaiting()
        if state.withLockUnchecked({ $0.hasTail }) { close() }
    }

    private func close() {
        guard file != nil else { return }
        state.withLockUnchecked { $0.hasTail = true }
        writeWaiting()
        endConversion()
        end()
    }

    private func end() {
        file = nil
        arrived.cancel()
        onClose(self)
        waiting.forEach { $0.resume(returning: result) }
        waiting = []
    }

    /// Audio is missing from the file. The first reason counts.
    private func noteLoss(_ reason: String) {
        guard !result.isPartial else { return }
        result.failureReason = reason
        KeyboardProbeLog.shared.write("warm dictation incomplete: \(reason)")
    }

    private func writeWaiting() {
        while file != nil {
            let (ring, isLast) = state.withLockUnchecked { ($0.rings[0], $0.rings.count == 1) }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: ring.sampleRate, channels: 1),
                  let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunk),
                  let samples = input.floatChannelData?[0] else { return noteLoss("no input buffer") }
            let (taken, hasOverflowed) = state.withLockUnchecked { _ in
                (ring.take(into: samples, capacity: Int(Self.chunk)), ring.hasOverflowed)
            }
            if hasOverflowed { noteLoss("the disk was too slow") }
            if taken > 0 {
                input.frameLength = AVAudioFrameCount(taken)
                write(input)
            } else if isLast {
                return
            } else {
                endConversion()
                state.withLockUnchecked { _ = $0.rings.removeFirst() }
            }
        }
    }

    private func write(_ input: AVAudioPCMBuffer) {
        if converter == nil, let file {
            converter = AVAudioConverter(from: input.format, to: file.processingFormat)
            if converter == nil { noteLoss("no converter from \(input.format)") }
        }
        convert(OneShotInput(input), frames: input.frameLength)
    }

    /// Writes what the resampler still holds.
    private func endConversion() {
        convert(OneShotInput(nil, atEnd: true), frames: Self.chunk)
        converter = nil
    }

    private func convert(_ source: OneShotInput, frames: AVAudioFrameCount) {
        guard let file, let converter else { return }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        guard let output = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: AVAudioFrameCount(Double(frames) * ratio) + 64
        ) else { return noteLoss("no output buffer") }
        var error: NSError?
        if converter.convert(to: output, error: &error, withInputFrom: { _, status in source.next(status) }) == .error {
            noteLoss("conversion failed: \(error.map(String.init(describing:)) ?? "unknown")")
            // The next samples get a fresh one.
            self.converter = nil
        }
        guard output.frameLength > 0 else { return }
        do {
            try writeBuffer(file, output)
        } catch {
            noteLoss("write failed: \(error)")
            end()
            onWriteFailure()
        }
    }
}
