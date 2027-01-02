import Foundation

/// Thread-safe Swift Concurrency wrapper around `Engine` designed for live dictation apps.
///
/// Serializes GPU work automatically, supports GPU clock warming (`keepWarm`) so post-idle latency stays low, and lets
/// apps release/reload GPU weights under memory pressure.
public actor CohereTranscriber {
    public let folder: URL
    public let int4: Set<Engine.Role>
    public let encoder: Engine.EncoderBackend

    private var engine: Engine?

    public init(folder: URL = Model.defaultFolder,
                int4: Set<Engine.Role> = Set(Engine.Role.allCases),
                encoder: Engine.EncoderBackend = .gpu,
                preload: Bool = true) throws {
        self.folder = folder
        self.int4 = int4
        self.encoder = encoder
        if preload {
            self.engine = try Engine(folder: folder, int4: int4, encoder: encoder)
        }
    }

    /// True when weights and GPU pipelines are currently resident.
    public var isLoaded: Bool { engine != nil }

    /// Loads the underlying `Engine` if not already loaded.
    public func load() throws {
        if engine == nil {
            engine = try Engine(folder: folder, int4: int4, encoder: encoder)
        }
    }

    /// Releases GPU buffers and memory-mapped weights.
    public func unload() {
        engine = nil
    }

    /// Releases and re-initializes the underlying `Engine`.
    public func reload() throws {
        unload()
        try load()
    }

    /// Runs a single warm-up pass on silence to raise Apple Silicon GPU clocks before speech finishes.
    public func keepWarm() throws {
        let eng = try ensureEngine()
        try eng.keepWarm()
    }

    /// Transcribes 16 kHz mono Float samples in [-1, 1). Loads the engine on demand if unloaded. `allowedScripts` as in
    /// `Engine.transcribe`.
    public func transcribe(_ audio: [Float], mode: Engine.Mode = .clean, language: String = "en", allowedScripts: [String]? = nil,
                           timestamps: Bool = false) throws -> Engine.Transcript {
        let eng = try ensureEngine()
        return try eng.transcribe(audio, mode: mode, language: language, allowedScripts: allowedScripts, timestamps: timestamps)
    }

    /// Force-aligns an existing transcript to a single audio clip (<= 35 s) without running the decoder.
    public func align(_ audio: [Float], text: String, language: String = "en") throws
        -> (words: [Engine.Word], timing: Engine.Timing, alignSeconds: Double, alignmentError: String?) {
        let eng = try ensureEngine()
        return try eng.align(audio, text: text, language: language)
    }

    private func ensureEngine() throws -> Engine {
        if let engine { return engine }
        let created = try Engine(folder: folder, int4: int4, encoder: encoder)
        engine = created
        return created
    }
}
