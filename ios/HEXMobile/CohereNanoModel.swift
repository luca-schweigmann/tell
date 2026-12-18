import TellShared
import Foundation

/// Cohere Transcribe 2.0 Nano (Cohere Labs, Apache 2.0): 450M parameters, 14 languages with
/// language detection, clean or verbatim transcripts. FluidInference's Core ML export, pinned to
/// one revision: the INT8 encoder (`q8`) beside the FP16 cache-external decoder and vocabulary
/// (`f16`). Only the main app downloads; the eligible keyboard reads the compiled cache.
nonisolated enum CohereNanoModel {
    /// The same shape as Parakeet Ultra's, so its resumable, digest-checked download serves both.
    typealias File = ParakeetUltraModel.File

    static let repository = "FluidInference/cohere-transcribe-2.0-nano-coreml"
    static let revision = "98f452ae43451bd13c66d9a9ef697f439c5e8a61"
    static let folderName = CohereNanoCache.folderName
    static let encoderFolder = CohereNanoCache.encoderFolder
    static let decoderFolder = CohereNanoCache.decoderFolder
    static let downloadingMarker = CohereNanoCache.downloadingMarker
    static let files = CohereNanoCache.files

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// The stand-in server simulator runs download from (`HEX_COHERE_MODEL_BASE`), in debug
    /// builds only: it serves the same files at the same paths.
    static var baseURL: String {
        #if DEBUG
        if let base = ProcessInfo.processInfo.environment["HEX_COHERE_MODEL_BASE"], !base.isEmpty {
            return base
        }
        #endif
        return "https://huggingface.co/\(repository)/resolve/\(revision)"
    }

    static var directory: URL { CohereNanoCache.directory }

    static func hasCachedModel(in directory: URL = directory, files: [File] = files) -> Bool {
        CohereNanoCache.hasCachedModel(in: directory, files: files)
    }

    static func markDownloading(_ directory: URL = directory) {
        SpeechModelStore.prepareRoot()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        SpeechModelStore.excludeFromBackup(directory)
        try? Data().write(to: directory.appendingPathComponent(downloadingMarker), options: [.atomic])
    }

    static func clearDownloading(_ directory: URL = directory) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(downloadingMarker))
    }

    /// Turned off with the download part-way: it goes; a complete one stays for a switch back.
    @discardableResult
    static func removeUnlessComplete(from directory: URL = directory, files: [File] = files) -> Bool {
        guard !hasCachedModel(in: directory, files: files) else { return false }
        remove(from: directory)
        return true
    }

    static func remove(from directory: URL = directory) {
        try? FileManager.default.removeItem(at: directory)
        if directory == Self.directory {
            // What Core ML compiled was for these files: a new download compiles again.
            ParakeetCompileRecord(key: CohereNanoTranscriber.compileRecordKey).forget()
        }
    }
}
