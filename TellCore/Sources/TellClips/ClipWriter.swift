import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// H.264/AAC-MP4 über `AVAssetWriter` mit Hardware-Encoder (VideoToolbox), Index vorn (Faststart) fürs Browser-Streaming.
/// Bild: feste Rate, BGRA-Pixelbuffer aus dem Pool des Adaptors (IOSurface, Metal-kompatibel).
/// Ton: Float32-Stereo 48 kHz von `ClipAudioMixer`, wird nie verworfen (wartet in einer Schlange, bis der Encoder bereit ist).
/// Nicht threadsicher: gehört der seriellen Queue einer Aufnahme bzw. eines Exports.
public final class ClipWriter {
    public enum WriterError: Error, CustomStringConvertible {
        case cannotStart(String)
        case failed(String)
        public var description: String {
            switch self {
            case .cannotStart(let s): "Writer startet nicht: \(s)"
            case .failed(let s): "Writer-Fehler: \(s)"
            }
        }
    }

    public let url: URL
    public let width: Int
    public let height: Int
    public let fps: Int
    /// Hardware-Encoder verlangt (nicht nur erlaubt) und vom System angenommen
    public private(set) var hardwareRequired: Bool
    public private(set) var videoFrames = 0
    public private(set) var droppedVideoFrames = 0
    public private(set) var audioFrames: Int64 = 0
    public private(set) var lastVideoTime: Double = 0

    private var writer: AVAssetWriter
    private var videoInput: AVAssetWriterInput
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audioInput: AVAssetWriterInput?
    private let realtime: Bool
    private var pendingAudio: [CMSampleBuffer] = []
    private var audioFormat: CMAudioFormatDescription?
    /// erstes Ton-Frame, das noch nicht geschrieben ist (monotone Tonzeit, nie Überlappung)
    private var nextAudioFrame: Int64 = 0
    /// Bilder mit nicht steigender oder ungültiger Zeit (verworfen statt den Writer zu kippen)
    public private(set) var rejectedTimestamps = 0

    public static func defaultBitrate(width: Int, height: Int, fps: Int) -> Int {
        // Bildschirminhalt komprimiert gut: ~4,4 Mbit/s bei 1080p30, mindestens 1,2 Mbit/s
        max(1_200_000, Int(Double(width * height * fps) * 0.07))
    }

    public init(url: URL, width: Int, height: Int, fps: Int = 30, audio: Bool, realtime: Bool, bitrate: Int? = nil) throws {
        self.url = url
        self.width = width
        self.height = height
        self.fps = fps
        self.realtime = realtime
        try? FileManager.default.removeItem(at: url)
        let rate = bitrate ?? Self.defaultBitrate(width: width, height: height, fps: fps)
        do {
            (writer, videoInput, adaptor, audioInput) = try Self.make(url: url, width: width, height: height, fps: fps, audio: audio,
                                                                       realtime: realtime, bitrate: rate, requireHardware: true)
            hardwareRequired = true
        } catch {
            // ältere/virtuelle Macs ohne H.264-Hardware: Software-Encoder statt keine Aufnahme
            try? FileManager.default.removeItem(at: url)
            (writer, videoInput, adaptor, audioInput) = try Self.make(url: url, width: width, height: height, fps: fps, audio: audio,
                                                                       realtime: realtime, bitrate: rate, requireHardware: false)
            hardwareRequired = false
        }
    }

    private static func make(url: URL, width: Int, height: Int, fps: Int, audio: Bool, realtime: Bool, bitrate: Int, requireHardware: Bool) throws
        -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput?) {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var spec: [String: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
        if requireHardware { spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true }
        var video: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        #if os(macOS)
        video[AVVideoEncoderSpecificationKey] = spec
        #endif
        guard writer.canApply(outputSettings: video, forMediaType: .video) else { throw WriterError.cannotStart("Videoformat") }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        // immer Echtzeit-Eingänge: kein Interleaving-Stau zwischen Bild und Ton; offline warten wir nur auf den Encoder
        videoInput.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard writer.canAdd(videoInput) else { throw WriterError.cannotStart("Videospur") }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audio {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: ClipAudioMixer.sampleRate,
                AVNumberOfChannelsKey: ClipAudioMixer.channels,
                AVEncoderBitRateKey: 128_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ]
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            a.expectsMediaDataInRealTime = true
            guard writer.canAdd(a) else { throw WriterError.cannotStart("Tonspur") }
            writer.add(a)
            audioInput = a
        }
        guard writer.startWriting() else { throw WriterError.cannotStart(writer.error?.localizedDescription ?? "unbekannt") }
        writer.startSession(atSourceTime: .zero)
        return (writer, videoInput, adaptor, audioInput)
    }

    public var hasAudio: Bool { audioInput != nil }

    /// Leerer Ausgabepuffer aus dem Pool (IOSurface)
    public func makePixelBuffer() -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        }
        if pb == nil {
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                        kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        }
        return pb
    }

    /// Offline (Test, Export): kurz warten, bis der Encoder wieder Daten nimmt. Live: nie warten.
    private func waitReady(_ input: AVAssetWriterInput) -> Bool {
        if input.isReadyForMoreMediaData || realtime { return input.isReadyForMoreMediaData }
        let deadline = Date().addingTimeInterval(3)
        while !input.isReadyForMoreMediaData, writer.status == .writing, Date() < deadline {
            drainPendingAudio()
            usleep(500)
        }
        return input.isReadyForMoreMediaData
    }

    /// Bild zur Clip-Zeit t (Sekunden). Live: ist der Encoder voll, fällt das Bild weg (Ton bleibt).
    /// Zeitstempel müssen streng steigen: ein gleiches oder früheres Bild (Doppel-Tick, Uhrsprung) würde `AVAssetWriter`
    /// endgültig auf `.failed` setzen und die ganze Aufnahme kosten. Es fällt weg, die Aufnahme läuft weiter.
    @discardableResult
    public func appendVideo(_ buffer: CVPixelBuffer, at t: Double) -> Bool {
        guard writer.status == .writing else { return false }
        guard t.isFinite, t >= 0, videoFrames == 0 || t > lastVideoTime else {
            rejectedTimestamps += 1
            droppedVideoFrames += 1
            return false
        }
        drainPendingAudio()
        guard waitReady(videoInput) else { droppedVideoFrames += 1; return false }
        let ok = adaptor.append(buffer, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600 * 1_000))
        if ok { videoFrames += 1; lastVideoTime = max(lastVideoTime, t) } else { droppedVideoFrames += 1 }
        return ok
    }

    /// Gemischter Ton ab Frame `startFrame` (48 kHz), interleaved Stereo Float32
    /// Überlappt ein Block bereits geschriebenen Ton, fällt nur der überlappende Anfang weg (keine doppelte oder rückwärts
    /// laufende Tonzeit für den AAC-Encoder).
    public func appendAudio(_ samples: [Float], startFrame: Int64) {
        guard audioInput != nil, samples.count >= ClipAudioMixer.channels else { return }
        var samples = samples
        var start = startFrame
        if start < nextAudioFrame {
            let skip = Int(nextAudioFrame - start)
            guard skip < samples.count / ClipAudioMixer.channels else { return }
            samples.removeFirst(skip * ClipAudioMixer.channels)
            start = nextAudioFrame
        }
        guard let sb = makeAudioBuffer(samples, startFrame: start) else { return }
        let frames = Int64(samples.count / ClipAudioMixer.channels)
        nextAudioFrame = start + frames
        pendingAudio.append(sb)
        audioFrames += frames
        drainPendingAudio()
    }

    private func drainPendingAudio() {
        guard let input = audioInput, writer.status == .writing else { return }
        while let first = pendingAudio.first, input.isReadyForMoreMediaData {
            guard input.append(first) else { break }
            pendingAudio.removeFirst()
        }
    }

    private func makeAudioBuffer(_ samples: [Float], startFrame: Int64) -> CMSampleBuffer? {
        if audioFormat == nil {
            var asbd = AudioStreamBasicDescription(mSampleRate: Float64(ClipAudioMixer.sampleRate), mFormatID: kAudioFormatLinearPCM,
                                                   mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                   mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                                   mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat)
        }
        guard let format = audioFormat else { return nil }
        let frames = samples.count / ClipAudioMixer.channels
        let bytes = frames * 8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let status = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard status == noErr else { return nil }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                             sampleCount: frames,
                                                             presentationTimeStamp: CMTime(value: startFrame, timescale: CMTimeScale(ClipAudioMixer.sampleRate)),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }

    /// Fremden Ton-Samplebuffer (Export) mit neuer Startzeit anhängen
    public func appendAudioSampleBuffer(_ sb: CMSampleBuffer, shiftedBy offset: CMTime) {
        guard audioInput != nil else { return }
        var timing = CMSampleTimingInfo()
        CMSampleBufferGetSampleTimingInfo(sb, at: 0, timingInfoOut: &timing)
        timing.presentationTimeStamp = CMTimeSubtract(timing.presentationTimeStamp, offset)
        timing.decodeTimeStamp = .invalid
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                              sampleBufferOut: &copy)
        guard let copy else { return }
        pendingAudio.append(copy)
        audioFrames += Int64(CMSampleBufferGetNumSamples(sb))
        drainPendingAudio()
    }

    /// Alles schreiben, Index vorn, Datei schließen. `endTime` = Ende des letzten Bildes.
    public func finish(endTime: Double) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !pendingAudio.isEmpty, writer.status == .writing, Date() < deadline {
            drainPendingAudio()
            if !pendingAudio.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        }
        guard writer.status == .writing else {
            removeSafeSaveLeftovers()
            throw WriterError.failed(writer.error?.localizedDescription ?? "Status \(writer.status.rawValue)")
        }
        guard videoFrames > 0 else {
            // ohne ein einziges Bild entsteht keine abspielbare MP4: sauber abbrechen statt eine kaputte Datei zu schließen
            cancel()
            throw WriterError.failed("keine Bilder")
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let end = max(endTime, lastVideoTime + 1 / Double(max(1, fps)))
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 600 * 1_000))
        await writer.finishWriting()
        removeSafeSaveLeftovers()
        if writer.status != .completed {
            throw WriterError.failed(writer.error?.localizedDescription ?? "Status \(writer.status.rawValue)")
        }
    }

    /// Faststart schreibt die Datei über eine Sicherheitskopie (`<name>.sb-…`) neu; die Kopie bleibt sonst im Paket liegen
    private func removeSafeSaveLeftovers() {
        let dir = url.deletingLastPathComponent(), prefix = url.lastPathComponent + ".sb-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    public func cancel() {
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: url)
        removeSafeSaveLeftovers()
    }
}
