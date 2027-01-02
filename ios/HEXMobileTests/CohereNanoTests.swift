import TellShared
import XCTest
@testable import Tell

/// Answers every request from the files it was given, by their path under `/model/`.
private final class CohereStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [String: Data] = [:]

    static func serve(_ files: [String: Data]) {
        lock.withLock { bodies = files }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path.replacingOccurrences(of: "/model/", with: "")
        let body = Self.lock.withLock { Self.bodies[path] }
        let response = HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Stands in for the engines Tell would use without Cohere.
private actor FallbackFake: LocalTranscribing {
    struct Silent: Error, NoSpeechError { var meansNoSpeech: Bool { true } }
    struct Broken: Error {}

    nonisolated let engine: DictationEngine = .parakeetV2
    let languageName = "English"
    private let result: Result<String, any Error>
    private(set) var transcribed = 0
    private(set) var unloaded = 0

    init(_ result: Result<String, any Error>) {
        self.result = result
    }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}

    func unload() async { unloaded += 1 }

    func transcribe(_ audioURL: URL) async throws -> String {
        transcribed += 1
        return try result.get()
    }
}

@MainActor
final class CohereNanoTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "tell.cohere.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// A whole dictation the model wrapped in quotation marks loses them; quotes the person
    /// meant stay.
    func testADictationTheModelWrappedInQuotesLosesThem() {
        let unwrapped = CohereTranscriptText.unwrapped
        XCTAssertEqual(unwrapped("\"Morgen fahre ich nach Köln.\""), "Morgen fahre ich nach Köln.")
        XCTAssertEqual(unwrapped("\u{201C}See you tomorrow.\u{201D}"), "See you tomorrow.")
        XCTAssertEqual(unwrapped("\u{201E}Morgen fahre ich nach Köln.\u{201C}"), "Morgen fahre ich nach Köln.")
        XCTAssertEqual(unwrapped("  \"Bis morgen\"\n"), "Bis morgen")

        for kept in [
            "Bis morgen.", "\"Bis morgen", "Bis morgen\"", "\"", "\"\"", "\" \"", "",
            "Sie sagte \"morgen\" und ging", "\"Ja\", sagte er, \"nein\"",
            "\u{201C}Yes,\u{201D} she said, \u{201C}no.\u{201D}",
            "\u{201E}Ja\u{201C}, sagte er, \u{201E}nein\u{201C}",
        ] {
            XCTAssertEqual(unwrapped(kept), kept)
        }
        XCTAssertEqual(unwrapped("\"\u{201E}Ja\u{201C}, sagte er\""), "\u{201E}Ja\u{201C}, sagte er", "only the outer pair")
    }

    func testIncompleteDownloadIsRejectedAndCompleteFolderAccepted() throws {
        let model = try makeModel()
        XCTAssertFalse(CohereNanoModel.hasCachedModel(in: folder, files: model.files), "nothing there")

        try write(model)
        CohereNanoModel.markDownloading(folder)
        XCTAssertFalse(
            CohereNanoModel.hasCachedModel(in: folder, files: model.files),
            "every file present, but the .downloading marker is still there"
        )
        CohereNanoModel.clearDownloading(folder)
        XCTAssertTrue(CohereNanoModel.hasCachedModel(in: folder, files: model.files))

        try Data([1]).write(to: folder.appendingPathComponent(model.files[0].path))
        XCTAssertFalse(CohereNanoModel.hasCachedModel(in: folder, files: model.files), "a short file")
        XCTAssertTrue(CohereNanoModel.removeUnlessComplete(from: folder, files: model.files))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDownloadVerifiesFilesThenDropsTheMarker() async throws {
        let model = try makeModel()
        CohereStubProtocol.serve(model.bodies)
        let download = makeDownload(model)
        let done = expectation(description: "downloaded")
        download.onDownloaded = { done.fulfill() }

        download.start()
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent(CohereNanoModel.downloadingMarker).path
        ))
        await fulfillment(of: [done], timeout: 10)
        XCTAssertTrue(download.isDownloaded)
        XCTAssertEqual(download.state, .loading)
    }

    func testDamagedDownloadNeverCountsAsComplete() async throws {
        let model = try makeModel()
        var bodies = model.bodies
        let path = model.files[0].path
        bodies[path] = Data(repeating: 0, count: Int(model.files[0].size))
        CohereStubProtocol.serve(bodies)
        let download = makeDownload(model)

        download.start()
        try await waitUntil(seconds: 10) { download.isFailed }

        XCTAssertTrue(download.isFailed)
        XCTAssertEqual(download.status, String(localized: "Part of the offline model arrived damaged. Try again."))
        XCTAssertFalse(download.isDownloaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path))
    }

    func testDownloadWaitsForWiFi() throws {
        let model = try makeModel()
        let network = SpeechModelDownloadNetwork(defaults: defaults, isUnmetered: false, watchesConnection: false)
        let download = makeDownload(model)
        download.mayDownload = { network.mayDownload(.cohereNano) }

        download.start()
        XCTAssertFalse(download.isRunning)
        XCTAssertEqual(download.state, .waitingForWiFi(0))

        network.allowMobileData(for: .cohereNano)
        XCTAssertTrue(network.mayDownload(.cohereNano))
        XCTAssertFalse(network.mayDownload(.multilingual), "mobile data is allowed for the one model only")
    }

    // MARK: - No dictation lost

    func testAbsentFilesFallBackToParakeet() async throws {
        let parakeet = FallbackFake(.success("hallo welt"))
        let cohere = makeTranscriber([parakeet])

        let text = try await cohere.transcribe(folder.appendingPathComponent("clip.wav"))
        let used = await parakeet.transcribed
        XCTAssertEqual(text, "hallo welt")
        XCTAssertEqual(used, 1)
        do {
            try await cohere.prepare { _ in }
            XCTFail("prepare must say the model is missing")
        } catch {
            XCTAssertEqual(error as? CohereNanoTranscriber.TranscriberError, .notDownloaded)
        }
    }

    func testABrokenFallbackPassesOnToTheNext() async throws {
        let broken = FallbackFake(.failure(FallbackFake.Broken()))
        let working = FallbackFake(.success("second"))
        let cohere = makeTranscriber([broken, working])

        let text = try await cohere.transcribe(folder.appendingPathComponent("clip.wav"))
        XCTAssertEqual(text, "second")
    }

    /// Whatever fails technically keeps the recording; only an engine that heard nothing lets it go.
    func testFailuresKeepTheRecording() async throws {
        let url = folder.appendingPathComponent("clip.wav")
        for fallbacks in [[], [FallbackFake(.failure(FallbackFake.Broken()))]] {
            do {
                _ = try await makeTranscriber(fallbacks).transcribe(url)
                XCTFail("must throw")
            } catch {
                XCTAssertFalse(EmptyCapture.deletesRecording(after: error, cancelledByUser: false), "\(error)")
            }
        }
        do {
            _ = try await makeTranscriber([FallbackFake(.failure(FallbackFake.Silent()))]).transcribe(url)
            XCTFail("must throw")
        } catch {
            XCTAssertTrue(EmptyCapture.meansNoSpeech(error))
        }
    }

    // MARK: - Languages

    /// One language goes to Cohere as it is, several as Automatic with their scripts; the single
    /// value older versions stored still counts.
    func testSeveralLanguagesKeepTheOldSetting() throws {
        let settings = CohereNanoSettings(defaults: defaults)
        XCTAssertNil(settings.language)
        XCTAssertTrue(settings.languages.codes.isEmpty)
        defaults.set("de", forKey: CohereNanoSettings.languageKey)
        XCTAssertEqual(settings.language, .german)
        XCTAssertEqual(settings.languages.codes, ["de"])

        settings.isEnabled = true
        settings.languages = settings.languages.toggling("en")
        XCTAssertEqual(defaults.string(forKey: CohereNanoSettings.languageKey), "de,en")
        XCTAssertNil(settings.language, "Cohere detects which of them it is")
        XCTAssertEqual(settings.dictationLanguage(wanted: "en-US"), "en-US")
        XCTAssertEqual(settings.dictationLanguage(wanted: "fr-FR"), "de", "never a language that wasn't chosen")
        XCTAssertEqual(settings.expectedLanguages.codes, ["de", "en"])

        settings.languages = LanguageSelection()
        XCTAssertNil(defaults.string(forKey: CohereNanoSettings.languageKey))
        for language in CohereLanguage.allCases { XCTAssertTrue(LanguageSelection.offered.contains(language.rawValue)) }
    }

    /// Without the offline model the dictation language counts, and a profile's list comes first.
    func testExpectedLanguagesFollowProfileAndDictationLanguage() throws {
        let settings = CohereNanoSettings(defaults: defaults)
        let languages = LanguageSettings(defaults: defaults)
        XCTAssertTrue(settings.expectedLanguages.codes.isEmpty)
        languages.dictationLanguage = "de-DE"
        XCTAssertEqual(settings.expectedLanguages.codes, ["de"])

        var profile = DictationProfile(name: "Zwei Sprachen")
        profile.language = "en,de"
        try MobileProfiles(defaults).publish([profile])
        MobileProfiles(defaults).select(profile.id)
        XCTAssertEqual(settings.expectedLanguages.codes, ["en", "de"])
        XCTAssertNil(settings.language)
        XCTAssertEqual(languages.dictationLanguage, "en", "Apple Speech takes one language at a time")
    }

    /// Not understood: no text, no other engine, and the recording stays.
    func testForeignScriptIsNotUnderstoodAndKeepsTheRecording() async throws {
        let chosen = LanguageSelection("de,en")
        XCTAssertEqual(try SpeechCheck.understood("Hallo Welt", languages: chosen), "Hallo Welt")
        XCTAssertEqual(try SpeechCheck.understood("先生。", languages: LanguageSelection()), "先生。", "Automatic allows every script")
        XCTAssertThrowsError(try SpeechCheck.understood("先生。", languages: chosen)) { error in
            XCTAssertFalse(EmptyCapture.deletesRecording(after: error, cancelledByUser: false))
            XCTAssertFalse(EmptyCapture.endsQuietly(error))
            XCTAssertFalse("\(error) \(error.localizedDescription)".contains("先生"), "logs never hold what was written")
        }

        let foreign = FallbackFake(.failure(SpeechCheck.ForeignScript(text: "先生。", description: "fremde Schrift (han)")))
        let next = FallbackFake(.success("invented"))
        do {
            _ = try await makeTranscriber([foreign, next]).transcribe(folder.appendingPathComponent("clip.wav"))
            XCTFail("must throw")
        } catch {
            XCTAssertTrue(error is SpeechCheck.ForeignScript, "\(error)")
        }
        let asked = await next.transcribed
        XCTAssertEqual(asked, 0)
    }

    /// Apple Speech returns its text unchecked: as Cohere's fallback the same rule holds for it.
    func testAFallbacksForeignScriptIsNotUnderstoodEither() async throws {
        let url = folder.appendingPathComponent("clip.wav")
        let settings = CohereNanoSettings(defaults: defaults)
        settings.languages = LanguageSelection("de,en")
        let apple = FallbackFake(.success("Hallo 先生"))
        let next = FallbackFake(.success("invented"))
        do {
            _ = try await makeTranscriber([apple, next]).transcribe(url)
            XCTFail("must throw")
        } catch {
            XCTAssertTrue(error is SpeechCheck.ForeignScript, "\(error)")
        }
        let asked = await next.transcribed
        XCTAssertEqual(asked, 0)

        settings.languages = LanguageSelection("de,ja")
        let text = try await makeTranscriber([apple]).transcribe(url)
        XCTAssertEqual(text, "Hallo 先生", "a chosen language's script stays")
    }

    /// The dictation language decides, not the keyboard's others; Automatic allows every script.
    func testExpectedLanguagesFollowTheDictationLanguage() {
        let settings = CohereNanoSettings(defaults: defaults)
        let languages = LanguageSettings(defaults: defaults)
        languages.dictationLanguage = "ru-RU"
        languages.keyboardLanguages = [.german]
        XCTAssertEqual(settings.expectedLanguages.codes, ["ru"])
        languages.dictationLanguage = nil
        XCTAssertTrue(settings.expectedLanguages.codes.isEmpty, "Automatic still allows every script")
    }

    // MARK: - Keyboard isolation

    func testTellKeyboardContainsOnlyTheCachedCoherePath() throws {
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let keyboard = plugins.appendingPathComponent("TellKeyboard.appex")
        // The download implementation (including its URL) is never linked into the extension.
        for symbol in ["CohereNanoTranscriber", "CohereNanoModel", "CohereNanoDownload",
                       "ParakeetUltraDownload", "ParakeetUltraModel", "HEX_COHERE_MODEL_BASE"] {
            XCTAssertFalse(try binaries(in: keyboard, contain: symbol), "\(symbol) is in TellKeyboard")
        }
        XCTAssertTrue(try binaries(in: keyboard, contain: "KeyboardCohereNano"))
        XCTAssertTrue(try binaries(in: Bundle.main.bundleURL, contain: "CohereNanoTranscriber"))
    }

    func testKeyboardModelLoadBudgetExcludesSmallExtensionsEvenWithLargePhysicalRAM() {
        let session = KeyboardCohereSession<Int>()
        XCTAssertTrue(session.mayAttempt(physicalMemory: 8_000_000_000, enabled: true, reset: ""))
        for limit in [48, 60] {
            XCTAssertFalse(KeyboardParakeetBudget.allowsLoad(
                footprint: 18 << 20, available: (limit - 18) << 20, allowUnboundedZero: false
            ))
        }
        XCTAssertFalse(KeyboardParakeetBudget.allowsLoad(footprint: 40 << 20, available: 0, allowUnboundedZero: false))
        XCTAssertTrue(KeyboardParakeetBudget.allowsLoad(footprint: 40 << 20, available: 137 << 20))
        session.memoryWarning()
        XCTAssertFalse(session.mayAttempt(physicalMemory: 8_000_000_000, enabled: true, reset: ""))
    }

    func testKeyboardEligibilityUsesPhysicalMemoryAndCompleteCache() throws {
        let session = KeyboardCohereSession<Int>()
        let stub = try makeModel()
        try write(stub)
        let cached = CohereNanoCache.hasCachedModel(in: folder, files: stub.files)
        XCTAssertTrue(cached)
        XCTAssertFalse(session.wantsTakeover(physicalMemory: 6_999_999_999, enabled: true,
                                              cached: cached, interrupted: false, reset: ""))
        XCTAssertTrue(session.wantsTakeover(physicalMemory: 7_000_000_000, enabled: true,
                                             cached: cached, interrupted: false, reset: ""))
        XCTAssertFalse(session.wantsTakeover(physicalMemory: 8_000_000_000, enabled: false,
                                              cached: cached, interrupted: false, reset: ""))
        CohereNanoModel.markDownloading(folder)
        XCTAssertFalse(session.wantsTakeover(physicalMemory: 8_000_000_000, enabled: true,
                                              cached: CohereNanoCache.hasCachedModel(in: folder, files: stub.files),
                                              interrupted: false, reset: ""))
    }

    func testKeyboardLoadGuardSurvivesInterruptedLoadAndResetsOnToggleOrBuild() throws {
        let settings = CohereNanoSettings(defaults: defaults)
        settings.isEnabled = true
        let guardBeforeCrash = KeyboardCohereLoadGuard(directory: folder, build: "29", reset: settings.keyboardReset)
        try guardBeforeCrash.begin()

        let launched = KeyboardCohereLoadGuard(directory: folder, build: "29", reset: settings.keyboardReset)
        launched.noteLaunch()
        XCTAssertTrue(launched.lastLoadWasInterrupted)
        XCTAssertFalse(KeyboardCohereSession<Int>().wantsTakeover(
            physicalMemory: 8_000_000_000, enabled: true, cached: true,
            interrupted: launched.lastLoadWasInterrupted, reset: settings.keyboardReset
        ))
        XCTAssertFalse(KeyboardCohereLoadGuard(directory: folder, build: "30",
                                               reset: settings.keyboardReset).lastLoadWasInterrupted)
        settings.isEnabled = false
        settings.isEnabled = true
        let retried = KeyboardCohereLoadGuard(directory: folder, build: "29", reset: settings.keyboardReset)
        XCTAssertFalse(retried.lastLoadWasInterrupted)
        try retried.begin()
        retried.end()
        XCTAssertFalse(retried.lastLoadWasInterrupted)
    }

    func testKeyboardParakeetLoadGuardLocksAfterTwoInterruptedLoadsAndResets() throws {
        let first = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r1")
        try first.begin()
        let afterOneCrash = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r1")
        afterOneCrash.noteLaunch()
        XCTAssertEqual(afterOneCrash.interruptions, 1)
        XCTAssertFalse(afterOneCrash.isLocked, "one interruption still allows a second try")

        try afterOneCrash.begin()
        let afterTwoCrashes = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r1")
        afterTwoCrashes.noteLaunch()
        XCTAssertEqual(afterTwoCrashes.interruptions, 2)
        XCTAssertTrue(afterTwoCrashes.isLocked, "the second interrupted load locks the keyboard's Parakeet")

        // The lock persists across launches for the same build and reset.
        let relaunched = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r1")
        relaunched.noteLaunch()
        XCTAssertTrue(relaunched.isLocked)
        // A new app build or an explicit reset grants fresh attempts.
        XCTAssertFalse(KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "33", reset: "r1").isLocked)
        XCTAssertFalse(KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r2").isLocked)
        // A completed load clears the marker and its interrupted count.
        let fresh = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "34", reset: "r3")
        try fresh.begin()
        fresh.end(succeeded: true)
        XCTAssertEqual(fresh.interruptions, 0)
        XCTAssertFalse(fresh.isLocked)
    }

    /// A load or transcription that failed or was cancelled in a living keyboard is no strike,
    /// but only one that worked clears the strikes before it.
    func testAFailedParakeetRunNeitherCountsNorClearsInterruptions() throws {
        let runs = KeyboardParakeetLoadGuard(multilingual: true, work: .transcription, directory: folder, build: "45", reset: "r1")
        for _ in 0..<3 {
            try runs.begin()
            runs.end(succeeded: false)
            runs.noteLaunch()
        }
        XCTAssertEqual(runs.interruptions, 0)

        try runs.begin()
        runs.noteLaunch()
        XCTAssertEqual(runs.interruptions, 1)
        try runs.begin()
        runs.end(succeeded: false)
        XCTAssertEqual(runs.interruptions, 1, "the failure keeps the strike before it")
        try runs.begin()
        runs.noteLaunch()
        XCTAssertTrue(runs.isLocked)

        let next = KeyboardParakeetLoadGuard(multilingual: true, work: .transcription, directory: folder, build: "46", reset: "r1")
        try next.begin()
        next.noteLaunch()
        try next.begin()
        next.end(succeeded: true)
        XCTAssertEqual(next.interruptions, 0, "one that worked clears it")
    }

    /// A model that loads every time but ends the keyboard as it transcribes is locked too, and
    /// the other model isn't. Try again forgets every record.
    func testParakeetModelsAndTheirTranscriptionsAreCountedApart() throws {
        func guards() -> [KeyboardParakeetLoadGuard] { KeyboardParakeetLoadGuard.all(directory: folder, reset: "r1") }
        func record(_ multilingual: Bool, _ work: KeyboardParakeetLoadGuard.Work) throws -> KeyboardParakeetLoadGuard {
            try XCTUnwrap(guards().first { $0.multilingual == multilingual && $0.work == work })
        }
        XCTAssertEqual(guards().count, 4)
        for _ in 0..<2 {
            try record(true, .load).begin()
            try record(true, .load).end(succeeded: true)
            try record(true, .transcription).begin()
            guards().forEach { $0.noteLaunch() }
        }
        XCTAssertTrue(try record(true, .transcription).isLocked)
        XCTAssertFalse(try record(true, .load).isLocked)
        XCTAssertFalse(guards().contains { !$0.multilingual && $0.isLocked }, "V2 has its own record")

        guards().forEach { $0.forget() }
        XCTAssertFalse(guards().contains { $0.interruptions > 0 })
    }

    func testLateParakeetSuccessCannotClearALoadStartedAfterReset() throws {
        let old = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r1")
        let current = KeyboardParakeetLoadGuard(multilingual: false, work: .load, directory: folder, build: "32", reset: "r2")
        try old.begin()
        try current.begin()
        old.end(succeeded: true)

        current.noteLaunch()
        XCTAssertEqual(current.interruptions, 1)
        try current.begin()
        current.noteLaunch()
        XCTAssertTrue(current.isLocked)
        XCTAssertFalse(old.isLocked)
    }

    func testLockdownModeReportsAHelpfulMessageInsteadOfARawError() {
        XCTAssertNil(KeyboardLockdownMode.userMessage(for: "NotAllowedError: denied"))
        XCTAssertNil(KeyboardLockdownMode.userMessage(for: "NotFoundError: route changed"))
        XCTAssertEqual(
            KeyboardLockdownMode.userMessage(for: "LockdownModeError: navigator.mediaDevices is unavailable"),
            KeyboardLockdownMode.message
        )
        XCTAssertEqual(
            KeyboardLockdownMode.userMessage(for: "SecurityError: AudioWorklet is disabled in Lockdown Mode"),
            KeyboardLockdownMode.message
        )
        XCTAssertFalse(KeyboardLockdownMode.message.isEmpty)
        XCTAssertFalse(KeyboardLockdownMode.message.contains("LockdownModeError"))
        XCTAssertNotEqual(KeyboardLockdownMode.message, UserFacingError.Context.microphone.fallback)
    }

    func testLegacy48kKeyboardRecordingStillResamplesForCohereAndParakeet() throws {
        let url = folder.appendingPathComponent("legacy-48k.wav")
        let file = try KeyboardPCMFile(url: url, sampleRate: 48_000)
        XCTAssertTrue(file.append(Data(count: 4_800 * MemoryLayout<Int16>.size)))
        _ = file.close()
        XCTAssertNil(try KeyboardAudioFile.read16kMono(url), "a legacy 48 kHz file needs the fallback")
        let samples = try AudioConverter().resampleAudioFile(url)
        XCTAssertLessThanOrEqual(abs(samples.count - 1_600), 64, "0.1 s becomes about 1,600 samples at 16 kHz")
        XCTAssertTrue(samples.allSatisfy { $0.isFinite })
    }

    func testKeyboardExclusiveLoadAndMemoryWarning() async throws {
        let session = KeyboardCohereSession<Int>()
        let guardFile = KeyboardCohereLoadGuard(directory: folder, build: "29", reset: "")
        var loads = 0
        await session.loadIfExclusive(relinquishParakeet: { false }, guard: guardFile, reset: "") {
            loads += 1
            return 1
        }
        XCTAssertEqual(loads, 0, "Parakeet still owns its model slot")
        await session.loadIfExclusive(relinquishParakeet: { true }, guard: guardFile, reset: "") {
            loads += 1
            XCTAssertTrue(session.occupiesSlot, "the async load owns the slot too")
            XCTAssertTrue(guardFile.lastLoadWasInterrupted, "marker persisted before loading")
            return 1
        }
        XCTAssertEqual(loads, 1)
        XCTAssertFalse(guardFile.lastLoadWasInterrupted)
        XCTAssertEqual(session.model, 1)
        let now = Date()
        let result = await session.withModel { model in
            session.memoryWarning(now: now)
            XCTAssertFalse(session.relinquish(), "cannot load Parakeet during Cohere decoding")
            XCTAssertTrue(session.occupiesSlot)
            return model
        }
        XCTAssertEqual(result, 1)
        XCTAssertNil(session.model)
        XCTAssertFalse(session.occupiesSlot)
        XCTAssertFalse(session.wantsTakeover(physicalMemory: 8_000_000_000, enabled: true, cached: true,
                                              interrupted: false, reset: "", now: now))
        XCTAssertTrue(session.wantsTakeover(physicalMemory: 8_000_000_000, enabled: true, cached: true,
                                             interrupted: false, reset: "", now: now.addingTimeInterval(301)))
        // A warning arriving before Core ML finishes loading must not retain the model.
        await session.loadIfExclusive(relinquishParakeet: { true }, guard: guardFile, reset: "") {
            session.memoryWarning()
            return 2
        }
        XCTAssertNil(session.model)
        XCTAssertFalse(session.occupiesSlot)
    }

    func testKeyboardCohereTranscriptionSetsCrashGuardDuringRun() async throws {
        let session = KeyboardCohereSession<Int>()
        let guardFile = KeyboardCohereLoadGuard(directory: folder, build: "50", reset: "r1")
        await session.loadIfExclusive(relinquishParakeet: { true }, guard: guardFile, reset: "r1") { 42 }
        XCTAssertEqual(session.model, 42)
        XCTAssertFalse(guardFile.lastLoadWasInterrupted)

        let value = await session.withModel(guard: guardFile) { model in
            XCTAssertTrue(guardFile.lastLoadWasInterrupted, "marker persisted before transcription so Jetsam kills break crash loops")
            return model
        }
        XCTAssertEqual(value, 42)
        XCTAssertFalse(guardFile.lastLoadWasInterrupted, "marker cleared cleanly once transcription finishes")

        // If a previous transcription was killed (marker left behind), fail closed without running again.
        try guardFile.begin()
        let relaunched = KeyboardCohereLoadGuard(directory: folder, build: "50", reset: "r1")
        relaunched.noteLaunch()
        XCTAssertTrue(relaunched.lastLoadWasInterrupted)
        var ran = false
        let blocked = await session.withModel(guard: relaunched) { _ in
            ran = true
            return 99
        }
        XCTAssertNil(blocked)
        XCTAssertFalse(ran)
    }

    private struct StubModel {
        let files: [CohereNanoModel.File]
        let bodies: [String: Data]
    }

    private func makeModel() throws -> StubModel {
        var files: [CohereNanoModel.File] = []
        var bodies: [String: Data] = [:]
        let scratch = folder.appendingPathExtension("scratch")
        defer { try? FileManager.default.removeItem(at: scratch) }
        for (index, path) in ["q8/encoder.bin", "f16/decoder.bin", "f16/vocab.json"].enumerated() {
            let data = Data(repeating: UInt8(index + 1), count: 400 + index)
            try data.write(to: scratch)
            files.append(.init(path: path, size: Int64(data.count), sha256: try ParakeetUltraModel.sha256(of: scratch)))
            bodies[path] = data
        }
        return StubModel(files: files, bodies: bodies)
    }

    private func write(_ model: StubModel) throws {
        for (path, data) in model.bodies {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    private func makeDownload(_ model: StubModel) -> CohereNanoDownload {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CohereStubProtocol.self]
        return CohereNanoDownload(
            directory: folder,
            files: model.files,
            base: "https://stub.invalid/model",
            session: URLSession(configuration: configuration),
            backoff: { _ in 0 }
        )
    }

    private func makeTranscriber(_ fallbacks: [FallbackFake]) -> CohereNanoTranscriber {
        CohereNanoTranscriber(
            language: "de-DE",
            directory: folder.appendingPathComponent("absent"),
            settings: CohereNanoSettings(defaults: defaults),
            fallbacks: { fallbacks }
        )
    }

    private func binaries(in bundle: URL, contain symbol: String) throws -> Bool {
        let needle = Data(symbol.utf8)
        let name = bundle.deletingPathExtension().lastPathComponent
        // Debug builds keep the code in `<name>.debug.dylib` beside a stub executable.
        let candidates = [name, "\(name).debug.dylib"]
            .map { bundle.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertFalse(candidates.isEmpty, "no binary in \(bundle.lastPathComponent)")
        return try candidates.contains { try Data(contentsOf: $0, options: .mappedIfSafe).range(of: needle) != nil }
    }
}
