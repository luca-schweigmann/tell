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
        guard data.count >= 44, String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        return Header(channels: u16(22), sampleRate: u32(24), bitsPerSample: u16(34), dataBytes: u32(40), format: u16(20))
    }
}

/// Liest 16-bit-PCM-WAV (RIFF, beliebige Chunk-Reihenfolge).
public enum WavReader {
    public struct Audio {
        public var samples: [Int16]; public var sampleRate: Int; public var channels: Int
        public init(samples: [Int16], sampleRate: Int, channels: Int) { self.samples = samples; self.sampleRate = sampleRate; self.channels = channels }
    }
    public enum WavError: Error, LocalizedError {
        case invalid(String)
        public var errorDescription: String? { if case .invalid(let s) = self { return s }; return nil }
    }

    public static func read(_ path: String) throws -> Audio {
        let d = try Data(contentsOf: URL(fileURLWithPath: path))
        guard d.count >= 12, String(decoding: d[0..<4], as: UTF8.self) == "RIFF" else { throw WavError.invalid("kein RIFF/WAV: \(path)") }
        func u16(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var i = 12, rate = 16_000, channels = 1, bits = 16
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = u32(i + 4)
            if id == "fmt " { channels = u16(i + 10); rate = u32(i + 12); bits = u16(i + 22) }
            if id == "data" {
                guard bits == 16 else { throw WavError.invalid("\(bits) bit statt 16: \(path)") }
                let samples = d[(i + 8)..<min(d.count, i + 8 + size)].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                return Audio(samples: samples, sampleRate: rate, channels: channels)
            }
            i += 8 + size + (size & 1)
        }
        throw WavError.invalid("kein data-Chunk: \(path)")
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
