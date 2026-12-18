import Foundation
@testable import CohereMetal
@testable import SuperWispr
import XCTest

@MainActor
final class WaveE3SpeedTests: XCTestCase {
    // MARK: 1. SpeechActivity: gecachtes & inkrementelles floorDb bitgleich zum Vollsort

    private static func referenceFloorDb(for db: [Float]) -> Float {
        let w = db.suffix(SpeechActivity.floorFrames)
        guard !w.isEmpty else { return -120 }
        let s = w.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * 0.10)))]
    }

    func testSpeechActivityFloorDbMatchesReferenceAcrossWindowBoundaryAndChunking() {
        let empty = SpeechActivity()
        XCTAssertEqual(empty.floorDb, -120)

        // 36 Sekunden mit wechselndem Pegel (überschreitet das 30-s-Fenster / 3000 Rahmen deutlich)
        let pcm = SpeedFixtures.audio([
            (8_000, false),
            (6_000, true),
            (5_000, false),
            (10_000, true),
            (2_000, false),
            (4_000, true),
            (1_000, false),
        ], speechDb: -22, seed: 42) + SpeedFixtures.audio([(1_500, true)], speechDb: -38, seed: 99)

        let single = SpeechActivity(pcm)
        XCTAssertEqual(single.floorDb, Self.referenceFloorDb(for: single.db))

        var streamed = SpeechActivity()
        let chunkSizes = [640, 1_600, 77, 159, 640, 1_234, 320, 1_601, 480]
        var offset = 0
        var step = 0
        while offset < pcm.count {
            let end = min(pcm.count, offset + chunkSizes[step % chunkSizes.count])
            if step % 3 == 0 {
                streamed.append(Array(pcm[offset..<end]))
            } else if step % 3 == 1 {
                streamed.append(pcm[offset..<end])
            } else {
                streamed.append(AnyCollection(pcm[offset..<end]))
            }
            XCTAssertEqual(
                streamed.floorDb,
                Self.referenceFloorDb(for: streamed.db),
                "Abweichung nach Schritt \(step) (\(streamed.db.count) Rahmen)"
            )
            offset = end
            step += 1
        }

        XCTAssertGreaterThan(streamed.db.count, SpeechActivity.floorFrames)
        XCTAssertEqual(streamed.db, single.db)
        XCTAssertEqual(streamed.floorDb, single.floorDb)
        XCTAssertEqual(streamed.threshold(strict: false), single.threshold(strict: false))
        XCTAssertEqual(streamed.threshold(strict: true), single.threshold(strict: true))
        XCTAssertEqual(streamed.trailingSilenceFrames(), single.trailingSilenceFrames())
        XCTAssertEqual(streamed.cut(), single.cut())

        // Mehrfaches Lesen ohne neues Append bleibt stabil und konsistent
        let firstRead = streamed.floorDb
        for _ in 0..<10 {
            XCTAssertEqual(streamed.floorDb, firstRead)
        }
    }

    func testSpeechActivityFloorDbHandlesConstantAndAlternatingValuesAcrossEviction() {
        var activity = SpeechActivity()
        let quiet = [Int16](repeating: 0, count: 1_600)          // 10 Rahmen -120 dB
        let mid = [Int16](repeating: 1_000, count: 1_600)        // 10 Rahmen ~ -30 dB
        let loud = [Int16](repeating: 12_000, count: 1_600)      // 10 Rahmen ~ -8.7 dB

        // Erst 3000 stille Rahmen füllen, dann 3100 wechselnde anhängen → alte Werte werden komplett verdrängt
        for _ in 0..<300 {
            activity.append(quiet)
        }
        XCTAssertEqual(activity.db.count, SpeechActivity.floorFrames)
        XCTAssertEqual(activity.floorDb, -120)

        for i in 0..<310 {
            activity.append(i % 2 == 0 ? mid : loud)
            XCTAssertEqual(activity.floorDb, Self.referenceFloorDb(for: activity.db))
        }
        XCTAssertGreaterThan(activity.floorDb, -40, "alte -120-dB-Rahmen müssen aus dem 30-s-Fenster gefallen sein")
    }

    // MARK: 2. ContextCapture: Whitespace-Normalisierung ohne Regex & gitRepoRoot-Cache

    func testContextCaptureNormalizeWhitespaceMatchesLegacyRegex() {
        let samples = [
            "",
            "   ",
            "\t\n\r\n  ",
            "Hallo",
            "  Hallo Welt  ",
            "Zeile 1\nZeile 2\r\n\tZeile   3",
            "Über\u{00A0}\u{00A0}Ärger   und\t\tÖl",
            "a  b   c    d",
            "\n  Erster Absatz\n\n\nZweiter   Absatz \t ",
        ]
        for s in samples {
            let legacy = s.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            XCTAssertEqual(ContextCapture.normalizeWhitespace(s), legacy, "Input: \(s.debugDescription)")
            XCTAssertEqual(ContextCapture.normalizeWhitespace(s[...]), legacy, "Substring-Input: \(s.debugDescription)")
        }
    }

    func testGitRepoRootCacheCachesPositiveNegativeTTLAndBoundsSize() throws {
        let cache = ContextCapture.GitRepoRootCache(ttl: 60, maxEntries: 3)
        var resolveCalls = 0

        // Positiver Treffer wird innerhalb der TTL gecacht
        let first = cache.lookup("/tmp/repo/a.swift", now: 100) {
            resolveCalls += 1
            return "/tmp/repo"
        }
        let second = cache.lookup("/tmp/repo/a.swift", now: 130) {
            resolveCalls += 1
            return "/tmp/repo-other"
        }
        XCTAssertEqual(first, "/tmp/repo")
        XCTAssertEqual(second, "/tmp/repo")
        XCTAssertEqual(resolveCalls, 1)

        // Negativer Treffer (nil) wird ebenfalls gecacht
        let miss1 = cache.lookup("/tmp/no-repo/file.txt", now: 105) {
            resolveCalls += 1
            return nil
        }
        let miss2 = cache.lookup("/tmp/no-repo/file.txt", now: 140) {
            resolveCalls += 1
            return "/should-not-run"
        }
        XCTAssertNil(miss1)
        XCTAssertNil(miss2)
        XCTAssertEqual(resolveCalls, 2)

        // Nach TTL-Ablauf wird neu aufgelöst
        let refreshed = cache.lookup("/tmp/repo/a.swift", now: 161) {
            resolveCalls += 1
            return "/tmp/repo-v2"
        }
        XCTAssertEqual(refreshed, "/tmp/repo-v2")
        XCTAssertEqual(resolveCalls, 3)

        // Begrenzung auf maxEntries = 3 verdrängt ältesten Eintrag
        _ = cache.lookup("/tmp/p1", now: 200) { "/r1" }
        _ = cache.lookup("/tmp/p2", now: 201) { "/r2" }
        _ = cache.lookup("/tmp/p3", now: 202) { "/r3" }
        _ = cache.lookup("/tmp/p4", now: 203) { "/r4" }
        XCTAssertLessThanOrEqual(cache.count, 3)

        // Dateisystem-Integration mit temporärem .git-Ordner
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-wave-e3-git-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            ContextCapture.gitRepoRootCache.clear()
        }
        let repo = root.appendingPathComponent("project", isDirectory: true)
        let nestedDir = repo.appendingPathComponent("src/nested", isDirectory: true)
        let nestedFile = nestedDir.appendingPathComponent("main.swift")
        let outsideFile = root.appendingPathComponent("outside.txt")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data("let x = 1\n".utf8).write(to: nestedFile)
        try Data("plain\n".utf8).write(to: outsideFile)

        ContextCapture.gitRepoRootCache.clear()
        XCTAssertEqual(ContextCapture.gitRepoRoot(for: nestedFile.path), repo.path)
        XCTAssertEqual(ContextCapture.gitRepoRoot(for: repo.path), repo.path)
        XCTAssertNil(ContextCapture.gitRepoRoot(for: outsideFile.path))
        // Nach Entfernen von .git liefert der Cache innerhalb der TTL noch den gecachten Wert, nach clear() nil
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".git", isDirectory: true))
        XCTAssertEqual(ContextCapture.gitRepoRoot(for: nestedFile.path), repo.path)
        ContextCapture.gitRepoRootCache.clear()
        XCTAssertNil(ContextCapture.gitRepoRoot(for: nestedFile.path))
    }

    // MARK: 3. CohereMetal: Binary-Archive-Key, Corrupt-Fallback, Pruning & Warmup-Plan

    func testMetalBinaryCacheKeySensitivityAndDirectoryOverride() {
        let base = MetalBinaryCache.cacheFileName(
            shaderName: "Kernels",
            gpuName: "Apple M4 Max",
            osVersion: "Version 26.0 (Build 25A123)",
            shaderSource: "kernel void f() {}"
        )
        let same = MetalBinaryCache.cacheFileName(
            shaderName: "Kernels",
            gpuName: "Apple M4 Max",
            osVersion: "Version 26.0 (Build 25A123)",
            shaderSource: "kernel void f() {}"
        )
        XCTAssertEqual(base, same)
        XCTAssertTrue(base.hasPrefix("Kernels-"))
        XCTAssertTrue(base.hasSuffix(".metallib"))

        // Jede Komponente verändert den Cache-Schlüssel
        XCTAssertNotEqual(base, MetalBinaryCache.cacheFileName(
            shaderName: "Alignment", gpuName: "Apple M4 Max",
            osVersion: "Version 26.0 (Build 25A123)", shaderSource: "kernel void f() {}"
        ))
        XCTAssertNotEqual(base, MetalBinaryCache.cacheFileName(
            shaderName: "Kernels", gpuName: "Apple M5 Pro",
            osVersion: "Version 26.0 (Build 25A123)", shaderSource: "kernel void f() {}"
        ))
        XCTAssertNotEqual(base, MetalBinaryCache.cacheFileName(
            shaderName: "Kernels", gpuName: "Apple M4 Max",
            osVersion: "Version 26.1 (Build 25B456)", shaderSource: "kernel void f() {}"
        ))
        XCTAssertNotEqual(base, MetalBinaryCache.cacheFileName(
            shaderName: "Kernels", gpuName: "Apple M4 Max",
            osVersion: "Version 26.0 (Build 25A123)", shaderSource: "kernel void f() { /* v2 */ }"
        ))
        XCTAssertNotEqual(base, MetalBinaryCache.cacheFileName(
            shaderName: "Kernels", gpuName: "Apple M4 Max",
            osVersion: "Version 26.0 (Build 25A123)", shaderSource: "kernel void f() {}",
            compileTag: "metal4-precise"
        ))

        XCTAssertEqual(
            MetalBinaryCache.defaultCacheDirectory(environment: ["SUPERWISPR_METAL_CACHE": "/tmp/tell-metal"])?.path,
            "/tmp/tell-metal"
        )
        XCTAssertNil(MetalBinaryCache.defaultCacheDirectory(environment: ["SUPERWISPR_METAL_CACHE": "0"]))
        XCTAssertNil(MetalBinaryCache.defaultCacheDirectory(environment: ["SUPERWISPR_METAL_CACHE": "off"]))
        XCTAssertEqual(
            MetalBinaryCache.defaultCacheDirectory(environment: [:])?.lastPathComponent,
            "metal-cache"
        )
    }

    func testMetalBinaryCacheCorruptArchiveFallbackAndPruning() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-wave-e3-metal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        enum FakeArchiveError: Error { case corrupt, unsupported }

        // 1) Gültige Datei auf Platte → geladen
        let validURL = dir.appendingPathComponent("Kernels-valid.metallib")
        try Data("ok".utf8).write(to: validURL)
        let okRes = MetalBinaryCache.openOrCreateArchive(at: validURL) { url -> String? in
            url == nil ? "empty" : "loaded"
        }
        XCTAssertEqual(okRes.archive, "loaded")
        XCTAssertTrue(okRes.loadedFromDisk)
        XCTAssertTrue(FileManager.default.fileExists(atPath: validURL.path))

        // 2) Korrupte Datei → lautlos gelöscht + frisches leeres Archiv
        let corruptURL = dir.appendingPathComponent("Kernels-corrupt.metallib")
        try Data("garbage".utf8).write(to: corruptURL)
        let recovered = MetalBinaryCache.openOrCreateArchive(at: corruptURL) { url -> String? in
            if url != nil { throw FakeArchiveError.corrupt }
            return "fresh"
        }
        XCTAssertEqual(recovered.archive, "fresh")
        XCTAssertFalse(recovered.loadedFromDisk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path), "korruptes Archiv muss entfernt werden")

        // 3) Auch leeres Archiv schlägt fehl → nil ohne Fehler (stiller Rückfall auf normale Kompilierung)
        let disabled = MetalBinaryCache.openOrCreateArchive(at: validURL) { _ -> String? in
            throw FakeArchiveError.unsupported
        }
        XCTAssertNil(disabled.archive)
        XCTAssertFalse(disabled.loadedFromDisk)

        // 4) Stale-Pruning löscht nur alte Dateien desselben Shaders
        let keep = dir.appendingPathComponent("Kernels-current.metallib")
        let stale = dir.appendingPathComponent("Kernels-old.metallib")
        let otherShader = dir.appendingPathComponent("Alignment-other.metallib")
        try Data().write(to: keep)
        try Data().write(to: stale)
        try Data().write(to: otherShader)
        MetalBinaryCache.pruneStaleArchives(in: dir, keeping: keep.lastPathComponent, shaderName: "Kernels")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherShader.path))
    }

    func testCohereEngineGemmBucketsAndWarmupPlan() {
        XCTAssertEqual(Engine.GemmBucket.forM(1), .xs)
        XCTAssertEqual(Engine.GemmBucket.forM(50), .xs)
        XCTAssertEqual(Engine.GemmBucket.forM(51), .s)
        XCTAssertEqual(Engine.GemmBucket.forM(110), .s)
        XCTAssertEqual(Engine.GemmBucket.forM(111), .m)
        XCTAssertEqual(Engine.GemmBucket.forM(190), .m)
        XCTAssertEqual(Engine.GemmBucket.forM(191), .ml)
        XCTAssertEqual(Engine.GemmBucket.forM(250), .ml)
        XCTAssertEqual(Engine.GemmBucket.forM(251), .l)
        XCTAssertEqual(Engine.GemmBucket.forM(2000), .l)
        XCTAssertEqual(Engine.GemmBucket.forM(2001), .xl)

        // Encoder-Layer-Formen (M = T3 <= 439) wärmen nur [.xs, .s] synchron und nie .xl
        let gpuEnc = Engine.warmupBuckets(N: 2304, K: 768, encoder: .gpu, isCrossKV: false)
        XCTAssertEqual(gpuEnc.initial, [.xs, .s])
        XCTAssertEqual(gpuEnc.background, [.m, .ml, .l])
        XCTAssertFalse(gpuEnc.initial.contains(.xl))
        XCTAssertFalse(gpuEnc.background.contains(.xl))

        // ANE-Encoder wärmt nur .xs synchron für Fallback, aber crossKV immer [.xs, .s]
        let aneEnc = Engine.warmupBuckets(N: 2304, K: 768, encoder: .neuralEngine, isCrossKV: false)
        XCTAssertEqual(aneEnc.initial, [.xs])
        XCTAssertEqual(aneEnc.background, [.s, .m, .ml, .l])
        let aneCross = Engine.warmupBuckets(N: 8192, K: 768, encoder: .neuralEngine, isCrossKV: true)
        XCTAssertEqual(aneCross.initial, [.xs, .s])
        XCTAssertEqual(aneCross.background, [.m, .ml, .l])

        // Subsampler 256×256 kann M > 2000 erreichen → GPU wärmt [.xs, .xl] synchron
        let subGPU = Engine.warmupBuckets(N: 256, K: 256, encoder: .gpu, isCrossKV: false)
        XCTAssertEqual(subGPU.initial, [.xs, .xl])
        XCTAssertEqual(Set(subGPU.initial).intersection(subGPU.background), [])
        XCTAssertEqual(Set(subGPU.initial).union(subGPU.background), Set(Engine.GemmBucket.allCases))
    }

    // MARK: 4. MeetingsController: adaptiver CoreAudio-Scan im Leerlauf

    func testMeetingsCallDetectionCadenceThrottlesIdleWithoutMissingBackgroundCalls() {
        typealias Cadence = MeetingsController.CallDetectionCadence
        XCTAssertEqual(Cadence.activeInterval, 3)
        XCTAssertEqual(Cadence.backgroundCandidateInterval, 9)
        XCTAssertEqual(Cadence.idleInterval, 15)

        // Aufnahme, aktiver Call oder Kandidat im Vordergrund → 3 s
        XCTAssertEqual(Cadence.interval(isRecording: true, hasActiveOrDismissedCall: false, frontmostIsCandidate: false, hasBackgroundCandidate: false), 3)
        XCTAssertEqual(Cadence.interval(isRecording: false, hasActiveOrDismissedCall: true, frontmostIsCandidate: false, hasBackgroundCandidate: false), 3)
        XCTAssertEqual(Cadence.interval(isRecording: false, hasActiveOrDismissedCall: false, frontmostIsCandidate: true, hasBackgroundCandidate: false), 3)

        // Hintergrund-Call-App läuft, anderer Prozess vorne → gedrosselt auf 9 s (Background-Calls bleiben erkannt)
        XCTAssertEqual(Cadence.interval(isRecording: false, hasActiveOrDismissedCall: false, frontmostIsCandidate: false, hasBackgroundCandidate: true), 9)

        // Echter Leerlauf → 15 s
        XCTAssertEqual(Cadence.interval(isRecording: false, hasActiveOrDismissedCall: false, frontmostIsCandidate: false, hasBackgroundCandidate: false), 15)

        // Hintergrund-Kandidaten-Erkennung: native Call-Apps ja, Browser/Slack/Editor nein
        XCTAssertTrue(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["com.apple.finder", "us.zoom.xos"]))
        XCTAssertTrue(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["com.microsoft.teams2"]))
        XCTAssertTrue(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["com.apple.FaceTime"]))
        XCTAssertTrue(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["com.hnc.Discord"]))
        XCTAssertTrue(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["net.whatsapp.WhatsApp"]))
        XCTAssertFalse(Cadence.hasBackgroundCallCandidate(runningBundleIDs: ["com.apple.finder", "com.google.Chrome", "com.tinyspeck.slackmacgap"]))
    }
}
