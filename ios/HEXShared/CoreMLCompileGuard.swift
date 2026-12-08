import CoreML
import Foundation

/// Core ML compiles models only in the Tell app, never in the keyboard extension (Hex #2924):
/// compiling an `.mlpackage` (or an `.mlmodel`) takes hundreds of MB more than loading a
/// compiled `.mlmodelc`, past a keyboard's memory limit, and iOS ends the keyboard (Jetsam).
/// The keyboard loads only compiled bundles; anything else throws `notCompiled`, so it falls
/// back to Apple's speech recognition and the app prepares the model.
///
/// What this doesn't cover: the first load of a compiled `.mlmodelc` on the Neural Engine
/// still specializes it in whichever process loads it, as Core ML keeps that cache per
/// container (`com.apple.e5rt.e5bundlecache` in the process's Caches). In the keyboard
/// `KeyboardParakeetBudget` and memory warnings gate that load.
nonisolated enum CoreMLCompileGuard {
    enum Failure: Error, Equatable {
        /// A compile asked for inside an app extension.
        case compileInExtension
        /// The keyboard was handed a model that isn't a compiled `.mlmodelc` bundle.
        case notCompiled(String)
    }

    static let isAppExtension = Bundle.main.bundlePath.hasSuffix(".appex")

    static func mayCompile(inExtension: Bool = isAppExtension) -> Bool {
        !inExtension
    }

    /// A compiled model: an `.mlmodelc` directory with Core ML's `coremldata.bin`.
    static func isCompiled(_ url: URL) -> Bool {
        guard url.pathExtension == "mlmodelc" else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && FileManager.default.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
    }

    /// The only way Tell compiles a model.
    static func compile(_ source: URL, inExtension: Bool = isAppExtension) async throws -> URL {
        guard mayCompile(inExtension: inExtension) else { throw Failure.compileInExtension }
        return try await MLModel.compileModel(at: source)
    }

    /// Loads `url` only when it's compiled: Core ML would otherwise compile it on the spot.
    static func loadCompiled(_ url: URL, configuration: MLModelConfiguration) throws -> MLModel {
        guard isCompiled(url) else { throw Failure.notCompiled(url.lastPathComponent) }
        return try MLModel(contentsOf: url, configuration: configuration)
    }
}
