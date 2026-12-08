import AVFAudio
import Foundation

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
