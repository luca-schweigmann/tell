import Foundation

/// Schreibt 16-bit-PCM-WAV (RIFF, 44-Byte-Header).
public enum WavWriter {
    public static func data(samples: [Int16], sampleRate: Int = 16_000, channels: Int = 1) -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1); u16(channels); u32(sampleRate); u32(sampleRate * channels * 2); u16(channels * 2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        samples.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }

    @discardableResult
    public static func write(samples: [Int16], to url: URL, sampleRate: Int = 16_000) throws -> URL {
        try data(samples: samples, sampleRate: sampleRate).write(to: url, options: .atomic)
        return url
    }

    public struct Header: Equatable {
        public var channels: Int, sampleRate: Int, bitsPerSample: Int, dataBytes: Int, format: Int
        public init(channels: Int, sampleRate: Int, bitsPerSample: Int, dataBytes: Int, format: Int) {
            self.channels = channels; self.sampleRate = sampleRate; self.bitsPerSample = bitsPerSample; self.dataBytes = dataBytes; self.format = format
        }
    }

    public static func readHeader(_ data: Data) -> Header? {
        let d = data.startIndex == 0 ? data : Data(data)
        guard d.count >= 44, String(decoding: d[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: d[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        func u16(_ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        func u32(_ o: Int) -> Int { u16(o) | (u16(o + 2) << 16) }
        return Header(channels: u16(22), sampleRate: u32(24), bitsPerSample: u16(34), dataBytes: u32(40), format: u16(20))
    }
}

/// Liest 16-bit-PCM-WAV (RIFF, beliebige Chunk-Reihenfolge).
public enum WavReader {
    public struct Audio: Sendable, Equatable {
        public var samples: [Int16]; public var sampleRate: Int; public var channels: Int
        public init(samples: [Int16], sampleRate: Int, channels: Int) { self.samples = samples; self.sampleRate = sampleRate; self.channels = channels }
    }
    public enum WavError: Error, LocalizedError, Sendable, Equatable {
        case invalid(String)
        public var errorDescription: String? { if case .invalid(let s) = self { return s }; return nil }
    }

    public static func read(_ path: String) throws -> Audio {
        try read(data: try Data(contentsOf: URL(fileURLWithPath: path)), source: path)
    }

    static func read(data: Data, source: String = "<data>") throws -> Audio {
        let d = data.startIndex == 0 ? data : Data(data)
        guard d.count >= 12,
              String(decoding: d[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: d[8..<12], as: UTF8.self) == "WAVE" else {
            throw WavError.invalid("kein RIFF/WAV: \(source)")
        }
        func u16(_ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        func u32(_ o: Int) -> UInt32 {
            UInt32(d[o])
                | (UInt32(d[o + 1]) << 8)
                | (UInt32(d[o + 2]) << 16)
                | (UInt32(d[o + 3]) << 24)
        }
        var i = 12, rate = 16_000, channels = 1, bits = 16
        while d.count - i >= 8 {
            let id = String(decoding: d[i..<(i + 4)], as: UTF8.self)
            let sizeU32 = u32(i + 4)
            let payloadStart = i + 8
            let available = d.count - payloadStart
            guard UInt64(sizeU32) <= UInt64(available) else {
                throw WavError.invalid("Chunk \(id) abgeschnitten (\(sizeU32) > \(available)): \(source)")
            }
            let size = Int(sizeU32)
            if id == "fmt " {
                guard size >= 16 else {
                    throw WavError.invalid("fmt-Chunk zu kurz (\(size)): \(source)")
                }
                channels = u16(payloadStart + 2)
                rate = Int(u32(payloadStart + 4))
                bits = u16(payloadStart + 14)
            }
            if id == "data" {
                guard bits == 16 else { throw WavError.invalid("\(bits) bit statt 16: \(source)") }
                guard size % 2 == 0 else {
                    throw WavError.invalid("ungerade data-Länge (\(size)): \(source)")
                }
                let sampleCount = size / 2
                var samples = [Int16](repeating: 0, count: sampleCount)
                if sampleCount > 0 {
                    samples.withUnsafeMutableBytes { dst in
                        d[payloadStart..<(payloadStart + size)].withUnsafeBytes { src in
                            dst.copyMemory(from: src)
                        }
                    }
                    #if _endian(big)
                    for k in 0..<sampleCount { samples[k] = Int16(littleEndian: samples[k]) }
                    #endif
                }
                return Audio(samples: samples, sampleRate: rate, channels: channels)
            }
            let pad = size & 1
            guard available - size >= pad else { break }
            i = payloadStart + size + pad
        }
        throw WavError.invalid("kein data-Chunk: \(source)")
    }

    /// 16 kHz mono Int16 oder Fehler.
    public static func read16kMono(_ path: String) throws -> [Int16] {
        let a = try read(path)
        guard a.sampleRate == 16_000, a.channels == 1 else {
            throw WavError.invalid("\(a.sampleRate) Hz / \(a.channels) Kanäle statt 16 kHz mono: \(path)")
        }
        return a.samples
    }
}
