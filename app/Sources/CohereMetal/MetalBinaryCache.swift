import CryptoKit
import Foundation
import Metal

/// Best-effort on-disk `MTLBinaryArchive` cache for compiled Metal compute pipelines.
///
/// Cache keys include GPU name, OS version string (including build number), compile tag, and the SHA-256 digest of the
/// `.metal` shader source. Every archive operation is strictly best-effort: missing directories, corrupt/incompatible
/// archives, or serialization failures silently fall back to standard pipeline compilation without failing inference.
final class MetalBinaryCache: @unchecked Sendable {
    static let cacheVersion = "v1"
    static let defaultCompileTag = "metal4-fast"

    private let device: MTLDevice
    private let shaderPrefix: String
    let archiveURL: URL?

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "app.usetell.cohere.metal-archive", qos: .utility)
    private var archive: MTLBinaryArchive?
    private var hasCachedEntries = false
    private var dirty = false
    private var flushScheduled = false

    /// SHA-256 hex digest of UTF-8 shader source.
    static func shaderHash(_ source: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Sanitizes a shader name for safe use as a filename prefix.
    static func sanitizeComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let out = String(scalars)
        return out.isEmpty ? "shader" : out
    }

    /// Deterministic archive filename keyed by shader name, GPU name, OS version, compile tag, and shader hash.
    static func cacheFileName(shaderName: String, gpuName: String, osVersion: String,
                              shaderSource: String, compileTag: String = defaultCompileTag) -> String {
        let prefix = sanitizeComponent(shaderName)
        let sourceDigest = shaderHash(shaderSource)
        let combined = "\(cacheVersion)|\(prefix)|\(gpuName)|\(osVersion)|\(compileTag)|\(sourceDigest)"
        let keyDigest = SHA256.hash(data: Data(combined.utf8))
        let shortHex = keyDigest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(shortHex).metallib"
    }

    static func cacheFileURL(directory: URL, shaderName: String, gpuName: String, osVersion: String,
                             shaderSource: String, compileTag: String = defaultCompileTag) -> URL {
        directory.appendingPathComponent(
            cacheFileName(shaderName: shaderName, gpuName: gpuName, osVersion: osVersion,
                          shaderSource: shaderSource, compileTag: compileTag),
            isDirectory: false
        )
    }

    /// Default internal cache directory (`~/Library/Caches/SuperWispr/metal-cache/`), overridable via
    /// `SUPERWISPR_METAL_CACHE` (set to `"0"` or `"off"` to disable disk caching).
    static func defaultCacheDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let raw = environment["SUPERWISPR_METAL_CACHE"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "0" || trimmed.lowercased() == "off" { return nil }
            return URL(fileURLWithPath: trimmed, isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SuperWispr", isDirectory: true)
            .appendingPathComponent("metal-cache", isDirectory: true)
    }

    /// Removes older `.metallib` archives for `shaderName` in `directory` while keeping `keeping`.
    static func pruneStaleArchives(in directory: URL, keeping fileName: String, shaderName: String) {
        let prefix = sanitizeComponent(shaderName) + "-"
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in entries {
            let name = url.lastPathComponent
            if name != fileName, name.hasPrefix(prefix), name.hasSuffix(".metallib") {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Opens an existing archive or creates an empty one; removes corrupt files silently and never throws.
    static func openOrCreateArchive<Archive>(at url: URL?, makeArchive: (URL?) throws -> Archive?) -> (archive: Archive?, loadedFromDisk: Bool) {
        if let url, FileManager.default.fileExists(atPath: url.path) {
            if let loaded = try? makeArchive(url) {
                return (loaded, true)
            }
            // Corrupt or OS-incompatible binary archive: drop it and rebuild transparently.
            try? FileManager.default.removeItem(at: url)
        }
        let fresh = try? makeArchive(nil)
        return (fresh, false)
    }

    init(device: MTLDevice, shaderName: String, shaderSource: String,
         directory: URL? = MetalBinaryCache.defaultCacheDirectory(),
         compileTag: String = MetalBinaryCache.defaultCompileTag) {
        self.device = device
        self.shaderPrefix = Self.sanitizeComponent(shaderName)
        let url = directory.map {
            Self.cacheFileURL(
                directory: $0,
                shaderName: shaderName,
                gpuName: device.name,
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                shaderSource: shaderSource,
                compileTag: compileTag
            )
        }
        self.archiveURL = url
        guard url != nil else { return }
        let opened = Self.openOrCreateArchive(at: url) { archiveURL in
            let desc = MTLBinaryArchiveDescriptor()
            desc.url = archiveURL
            return try device.makeBinaryArchive(descriptor: desc)
        }
        self.archive = opened.archive
        self.hasCachedEntries = opened.loadedFromDisk
    }

    /// Loads `function` from the binary archive on a hit; on miss compiles normally and records it asynchronously.
    func makeComputePipelineState(function: MTLFunction) throws -> MTLComputePipelineState {
        // Non-blocking lock check: if the background serializer is writing, skip the archive lookup so foreground
        // compilation is never delayed by disk I/O.
        var archiveHit: MTLComputePipelineState?
        if lock.try() {
            if let archive, hasCachedEntries {
                let desc = MTLComputePipelineDescriptor()
                desc.computeFunction = function
                desc.binaryArchives = [archive]
                archiveHit = try? device.makeComputePipelineState(
                    descriptor: desc, options: .failOnBinaryArchiveMiss, reflection: nil
                )
            }
            lock.unlock()
        }
        if let archiveHit { return archiveHit }

        let state = try device.makeComputePipelineState(function: function)
        recordAsync(function: function)
        return state
    }

    /// Triggers an asynchronous flush of any newly added pipelines to disk.
    func scheduleFlush() {
        guard archiveURL != nil else { return }
        ioQueue.async { [weak self] in
            self?.flushOnIOQueue()
        }
    }

    private func recordAsync(function: MTLFunction) {
        guard archiveURL != nil else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard let archive = self.archive else {
                self.lock.unlock()
                return
            }
            let addDesc = MTLComputePipelineDescriptor()
            addDesc.computeFunction = function
            if (try? archive.addComputePipelineFunctions(descriptor: addDesc)) != nil {
                self.dirty = true
                self.hasCachedEntries = true
            }
            let shouldSchedule = self.dirty && !self.flushScheduled
            if shouldSchedule { self.flushScheduled = true }
            self.lock.unlock()

            if shouldSchedule {
                self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
                    self?.flushOnIOQueue()
                }
            }
        }
    }

    private func flushOnIOQueue() {
        lock.lock()
        flushScheduled = false
        guard dirty, let archive, let url = archiveURL else {
            lock.unlock()
            return
        }
        dirty = false
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let serialized: Bool
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try archive.serialize(to: tmp)
            serialized = true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            serialized = false
        }
        lock.unlock()

        guard serialized else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
            Self.pruneStaleArchives(in: dir, keeping: url.lastPathComponent, shaderName: shaderPrefix)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}
