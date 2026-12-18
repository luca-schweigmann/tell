import AVFAudio
import Foundation

/// Streaming downsampler from WebKit's 48 kHz (or 44.1 kHz) mono Int16 PCM to the 16 kHz mono
/// Int16 PCM that FluidAudio and Apple's live recogniser read. A windowed-sinc low-pass filter
/// runs as chunks arrive, carrying its input tail and output phase across chunks, so the WAV
/// file is already 16 kHz from the first chunk: no whole-file resampling pass or memory spike
/// after the dictation. The same samples feed the live preview, so both stay identical.
nonisolated struct KeyboardStreamingResampler: Sendable {
    static let targetSampleRate: Double = 16_000
    /// Filter half-width in input samples (65 taps at 48 kHz), giving a flat speech passband
    /// and strong rejection above the 8 kHz target Nyquist.
    static let defaultHalfWidth = 32
    static let defaultTableEntries = 256

    let sourceRate: Double
    let targetRate: Double
    private let ratio: Double
    private let halfWidth: Int
    private let tableEntries: Int
    private let table: [Float]
    private var pending: [Float] = []
    private var pendingStart: Int64 = 0
    private var inputFrames: Int64 = 0
    private var nextOutput: Int64 = 0
    private var finished = false

    private var isPassThrough: Bool { abs(sourceRate - targetRate) < 0.5 }

    init(
        sourceRate: Double,
        targetRate: Double = KeyboardStreamingResampler.targetSampleRate,
        halfWidth: Int = KeyboardStreamingResampler.defaultHalfWidth,
        tableEntries: Int = KeyboardStreamingResampler.defaultTableEntries
    ) {
        let source = sourceRate.isFinite && sourceRate > 0 ? sourceRate : 48_000
        let target = targetRate.isFinite && targetRate > 0 ? targetRate : Self.targetSampleRate
        let width = max(1, halfWidth)
        let entries = max(8, tableEntries)
        self.sourceRate = source
        self.targetRate = target
        self.ratio = source / target
        self.halfWidth = width
        self.tableEntries = entries
        self.table = abs(source - target) < 0.5
            ? []
            : Self.makeKernel(sourceRate: source, targetRate: target, halfWidth: width, entries: entries)
    }

    /// Resamples the next chunk of source-rate Int16 PCM. Output may be empty for a very small
    /// chunk while the filter waits for its look-ahead.
    mutating func append(_ data: Data) -> Data {
        guard !finished, !data.isEmpty else { return Data() }
        let frames = data.count / 2
        guard frames > 0 else { return Data() }
        inputFrames += Int64(frames)
        if isPassThrough { return data }

        var input: [Float] = []
        input.reserveCapacity(frames)
        data.withUnsafeBytes { raw in
            for index in 0..<frames {
                let sample = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                input.append(Float(Int16(littleEndian: sample)))
            }
        }
        pending.append(contentsOf: input)

        var output: [Int16] = []
        output.reserveCapacity(Int(Double(frames) / ratio) + 2)
        while true {
            let position = Double(nextOutput) * ratio
            let lastNeeded = Int((position + Double(halfWidth)).rounded(.down))
            guard Int64(lastNeeded) < inputFrames else { break }
            output.append(sample(at: nextOutput, available: inputFrames))
            nextOutput += 1
        }
        let keep = Int64((Double(nextOutput) * ratio - Double(halfWidth)).rounded(.up))
        if keep > pendingStart {
            let drop = Int(min(keep - pendingStart, Int64(pending.count)))
            if drop > 0 {
                pending.removeFirst(drop)
                pendingStart += Int64(drop)
            }
        }
        return Self.data(from: output)
    }

    /// Emits the remaining output samples at the end of the stream, normalising the filter's
    /// available edge taps. Call once when the capture stops; later calls return no data.
    mutating func finish() -> Data {
        guard !finished else { return Data() }
        finished = true
        if isPassThrough {
            pending.removeAll()
            return Data()
        }
        let total = Int64((Double(inputFrames) * targetRate / sourceRate + 1e-9).rounded(.down))
        var output: [Int16] = []
        if nextOutput < total { output.reserveCapacity(Int(total - nextOutput)) }
        while nextOutput < total {
            output.append(sample(at: nextOutput, available: inputFrames))
            nextOutput += 1
        }
        pending.removeAll(keepingCapacity: false)
        return Self.data(from: output)
    }

    private func sample(at outputIndex: Int64, available: Int64) -> Int16 {
        let position = Double(outputIndex) * ratio
        let start = Int((position - Double(halfWidth)).rounded(.up))
        let end = Int((position + Double(halfWidth)).rounded(.down))
        var sum: Float = 0
        var weights: Float = 0
        for n in start...end {
            guard n >= 0, Int64(n) < available else { continue }
            let index = Int64(n) - pendingStart
            guard index >= 0, index < Int64(pending.count) else { continue }
            let weight = kernel(at: position - Double(n))
            sum += pending[Int(index)] * weight
            weights += weight
        }
        guard abs(weights) > 1e-6 else { return 0 }
        return Self.int16(sum / weights)
    }

    private func kernel(at t: Double) -> Float {
        guard !table.isEmpty else { return 0 }
        let position = (t + Double(halfWidth)) * Double(tableEntries)
        let clamped = min(max(position, 0), Double(table.count - 1))
        let index = Int(clamped)
        guard index + 1 < table.count else { return table[table.count - 1] }
        let fraction = Float(clamped - Double(index))
        let a = table[index]
        return a + (table[index + 1] - a) * fraction
    }

    private static func makeKernel(sourceRate: Double, targetRate: Double, halfWidth: Int, entries: Int) -> [Float] {
        let ratio = sourceRate / targetRate
        // A little below the lower Nyquist; upsampling only needs the source Nyquist.
        let cutoff = ratio > 1 ? 0.47 / ratio : 0.47
        let count = 2 * halfWidth * entries + 1
        var table = [Float](repeating: 0, count: count)
        let step = 1.0 / Double(entries)
        for index in 0..<count {
            let t = -Double(halfWidth) + Double(index) * step
            guard abs(t) < Double(halfWidth) else { continue }
            let x = abs(t) / Double(halfWidth)
            let window = 0.42 + 0.5 * cos(Double.pi * x) + 0.08 * cos(2 * Double.pi * x)
            let sinc: Double
            if abs(t) < 1e-9 {
                sinc = 1
            } else {
                let angle = 2 * Double.pi * cutoff * t
                sinc = sin(angle) / angle
            }
            table[index] = Float(2 * cutoff * sinc * window)
        }
        return table
    }

    private static func int16(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let rounded = value.rounded(.toNearestOrAwayFromZero)
        if rounded >= 32767 { return Int16.max }
        if rounded <= -32768 { return Int16.min }
        return Int16(rounded)
    }

    private static func data(from samples: [Int16]) -> Data {
        guard !samples.isEmpty else { return Data() }
        return samples.withUnsafeBufferPointer { buffer in
            Data(bytes: buffer.baseAddress!, count: buffer.count * MemoryLayout<Int16>.size)
        }
    }
}

/// Reads a WAV that is already 16 kHz mono directly into Float32 samples without invoking
/// AVAudioConverter or allocating a resampled copy. Files at another rate or layout return nil
/// so the caller can fall back to `AudioConverter.resampleAudioFile`.
nonisolated enum KeyboardAudioFile {
    static let targetSampleRate: Double = 16_000

    static func read16kMono(_ url: URL) throws -> [Float]? {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let source = file.fileFormat
        guard abs(source.sampleRate - targetSampleRate) < 0.5, source.channelCount == 1 else { return nil }
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount == 1 else { return nil }
        let capacity = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(file.length))
        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(min(file.length - file.framePosition, Int64(capacity)))
            guard remaining > 0 else { break }
            try file.read(into: buffer, frameCount: remaining)
            let count = Int(buffer.frameLength)
            guard count > 0 else { break }
            guard let channel = buffer.floatChannelData?[0] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
        }
        return samples
    }
}

/// 16-bit mono PCM chunks from the keyboard's capture page, written straight to a WAV file on
/// disk as they arrive, so nothing waits in memory. A failed write (the disk is full) stops the
/// file there: only frames that reached the disk count, and the prefix stays readable.
@MainActor
final class KeyboardPCMFile {
    let url: URL
    private var file: AVAudioFile?
    private let format: AVAudioFormat
    private let writeBuffer: (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    /// Frames on disk.
    private(set) var frames: AVAudioFramePosition = 0
    /// Why writing stopped, once a write failed.
    private(set) var writeError: Error?

    init(
        url: URL,
        sampleRate: Double,
        writeBuffer: @escaping (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) }
    ) throws {
        self.url = url
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else {
            throw CocoaError(.featureUnsupported)
        }
        self.format = format
        self.writeBuffer = writeBuffer
        file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    }

    /// Writes one chunk. False once a write failed: nothing more is written after it.
    @discardableResult
    func append(_ data: Data) -> Bool {
        guard writeError == nil, let file else { return false }
        let count = data.count / 2
        guard count > 0 else { return true }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            writeError = CocoaError(.fileWriteOutOfSpace)
            return false
        }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let target = buffer.int16ChannelData?[0] else { return }
            memcpy(target, base, count * 2)
        }
        do {
            try writeBuffer(file, buffer)
            frames += AVAudioFramePosition(count)
            return true
        } catch {
            writeError = error
            return false
        }
    }

    var sampleRate: Double { format.sampleRate }

    func close() -> AVAudioFramePosition {
        file = nil
        return frames
    }
}

/// A WAV whose writer never closed it (iOS ended the process mid-recording) still says, in its
/// header, how long it was when it opened. These set the header from the file's length, so
/// every sample on disk reads back and the recording can be transcribed later.
nonisolated enum WAVRepair {
    /// Returns whether the header changed.
    @discardableResult
    static func repairIfNeeded(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(), length > 44 else { return false }
        try? handle.seek(toOffset: 0)
        guard let headerData = try? handle.read(upToCount: Int(min(length, 8_192))) else { return false }
        let header = [UInt8](headerData)
        guard header.count >= 12,
              header[0..<4] == [0x52, 0x49, 0x46, 0x46],  // RIFF
              header[8..<12] == [0x57, 0x41, 0x56, 0x45]  // WAVE
        else { return false }

        var offset = 12
        while offset + 8 <= header.count {
            let size = Int(readUInt32(header, at: offset + 4))
            let dataStart = offset + 8
            if header[offset..<offset + 4] == [0x64, 0x61, 0x74, 0x61] {  // data
                let available = Int(length) - dataStart
                let blockAlign = Self.blockAlign(header) ?? 2
                let dataSize = UInt32(clamping: available - available % max(1, blockAlign))
                let riffSize = UInt32(clamping: Int(length) - 8)
                guard UInt32(size) != dataSize || readUInt32(header, at: 4) != riffSize else { return false }
                do {
                    try handle.seek(toOffset: 4)
                    try handle.write(contentsOf: littleEndian(riffSize))
                    try handle.seek(toOffset: UInt64(offset + 4))
                    try handle.write(contentsOf: littleEndian(dataSize))
                    try handle.synchronize()
                    return true
                } catch {
                    return false
                }
            }
            offset = dataStart + size + (size & 1)
        }
        return false
    }

    /// The recording's length on disk, after `repairIfNeeded`; 0 when it can't be read.
    static func duration(of url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    private static func blockAlign(_ header: [UInt8]) -> Int? {
        var offset = 12
        while offset + 8 <= header.count {
            let size = Int(readUInt32(header, at: offset + 4))
            if header[offset..<offset + 4] == [0x66, 0x6D, 0x74, 0x20], offset + 22 <= header.count {  // "fmt "
                return Int(header[offset + 20]) | Int(header[offset + 21]) << 8
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }

    private static func readUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
