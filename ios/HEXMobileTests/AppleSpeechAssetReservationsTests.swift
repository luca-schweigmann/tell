import XCTest
@testable import Tell

/// Apple's speech assets, with the calls swapped out: callers joined on one reservation count
/// it once, and a hung reservation or release must not hold every later one.
@available(iOS 26.0, *)
final class AppleSpeechAssetReservationsTests: XCTestCase {
    private func waitFor(
        _ expected: AppleSpeechAssetReservations.DebugState?,
        of reservations: AppleSpeechAssetReservations,
        locale: Locale
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if await reservations.debugState(locale) == expected { return }
            await Task.yield()
        }
        XCTFail("the reservations never became \(String(describing: expected))")
    }

    func testAnAcquireThatNeverAnswersIsForgottenSoTheNextOneAsksAgain() async throws {
        let locale = Locale(identifier: "en-US")
        let calls = CallCounter()
        let reservations = AppleSpeechAssetReservations(
            reserver: { _ in
                if calls.next() == 1 {
                    try? await waitForCancellation()
                }
            },
            releaser: { _ in }
        )
        do {
            try await reservations.acquire(locale, limit: .milliseconds(150))
            XCTFail("the first call never answers")
        } catch {
            XCTAssertTrue(error is SpeechModelUnresponsive, "\(error)")
        }

        // The hung call was forgotten, so this starts a fresh one instead of joining it.
        try await reservations.acquire(locale, limit: .milliseconds(150))
        XCTAssertEqual(calls.count, 2)
        await reservations.release(locale)
    }

    func testAnAcquireThatGivesUpOnAHungReleaseForgetsIt() async throws {
        let locale = Locale(identifier: "en-US")
        let (events, releaseGate) = AsyncStream<Void>.makeStream()
        let reservations = AppleSpeechAssetReservations(
            reserver: { _ in },
            releaser: { _ in for await _ in events {} }
        )
        try await reservations.acquire(locale, limit: .milliseconds(150))
        let releasing = Task { await reservations.release(locale) }
        try await waitFor(.releasing, of: reservations, locale: locale)

        // The acquire waits on the hung release, gives up, forgets it, and reserves afresh.
        let clock = ContinuousClock()
        let started = clock.now
        try await reservations.acquire(locale, limit: .milliseconds(150))
        XCTAssertLessThan(clock.now - started, .seconds(2))

        releaseGate.finish()
        await releasing.value
        await reservations.release(locale)
    }

    func testResolvedLanguageCacheIsHitAndANewSettingsKeyAsksAgain() async {
        let calls = CallCounter()
        let cache = AppleSpeechResolutionCache(lifetime: 60)
        let german = SpeechLanguage(locale: Locale(identifier: "de-DE"), module: .speech)
        let english = SpeechLanguage(locale: Locale(identifier: "en-US"), module: .speech)
        let first = await cache.resolved(for: "de-DE") {
            _ = calls.next()
            return german
        }
        let second = await cache.resolved(for: "de-DE") {
            _ = calls.next()
            return english
        }
        XCTAssertEqual(first, german)
        XCTAssertEqual(second, german, "the cached language answers without asking Speech again")
        XCTAssertEqual(calls.count, 1)

        let changed = await cache.resolved(for: "en-US") {
            _ = calls.next()
            return english
        }
        XCTAssertEqual(changed, english)
        XCTAssertEqual(calls.count, 2, "a changed settings fingerprint misses the old entry")
    }

    func testSpeechCacheFingerprintChangesWithLanguageKeyboardPreferredAndFailureMarks() {
        let suite = "tell.speechcache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        settings.dictationLanguage = "de-DE"
        let base = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        settings.dictationLanguage = "en-US"
        let languageChanged = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        XCTAssertNotEqual(base, languageChanged, "Settings › Dictation language")

        settings.dictationLanguage = nil
        settings.keyboardLanguages = [.english, .german]
        settings.dictationFollowsKeyboard = true
        settings.supportedDictationLanguages = ["en-US", "de-DE"]
        settings.currentKeyboardLanguage = .german
        let germanKeyboard = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        settings.currentKeyboardLanguage = .english
        let englishKeyboard = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        XCTAssertNotEqual(germanKeyboard, englishKeyboard, "keyboardDictationLanguage")

        settings.dictationLanguage = "en-US"
        let preferredA = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        let preferredB = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["fr-FR"], current: "de_DE", now: now
        )
        XCTAssertNotEqual(preferredA, preferredB, "Locale.preferredLanguages")

        settings.markSpeechModuleFailed("en-US", at: now)
        let failed = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: ["de-DE", "en-US"], current: "de_DE", now: now
        )
        XCTAssertNotEqual(preferredA, failed, "speechModuleFailed")
    }

    func testSpeechCacheNeverStoresFailuresOrUninstalledAssets() async {
        let cache = AppleSpeechResolutionCache(lifetime: 60)
        let english = SpeechLanguage(locale: Locale(identifier: "en-US"), module: .speech)
        let resolveCalls = CallCounter()
        let first = await cache.resolved(for: "language-key") {
            _ = resolveCalls.next()
            return nil
        }
        XCTAssertNil(first)
        let second = await cache.resolved(for: "language-key") {
            _ = resolveCalls.next()
            return english
        }
        XCTAssertEqual(second, english)
        XCTAssertEqual(resolveCalls.count, 2, "a nil resolution is not cached")
        let third = await cache.resolved(for: "language-key") {
            _ = resolveCalls.next()
            return nil
        }
        XCTAssertEqual(third, english)
        XCTAssertEqual(resolveCalls.count, 2, "a resolved language is cached")

        let statusCalls = CallCounter()
        let assetKey = "asset-key"
        let downloadable = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .downloadable
        }
        let stillDownloadable = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .downloadable
        }
        XCTAssertEqual(downloadable, .downloadable)
        XCTAssertEqual(stillDownloadable, .downloadable)
        XCTAssertEqual(statusCalls.count, 2, "not installed is asked again")
        let unsupported = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .unsupported
        }
        XCTAssertEqual(unsupported, .unsupported)
        XCTAssertEqual(statusCalls.count, 3, "unsupported is asked again")
        let installed = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .installed
        }
        XCTAssertEqual(installed, .installed)
        let hit = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .downloadable
        }
        XCTAssertEqual(hit, .installed, "installed is cached")
        XCTAssertEqual(statusCalls.count, 4)
        await cache.invalidateInstalled(for: assetKey)
        let afterInvalidation = await cache.availability(for: assetKey) {
            _ = statusCalls.next()
            return .downloadable
        }
        XCTAssertEqual(afterInvalidation, .downloadable)
        XCTAssertEqual(statusCalls.count, 5)
    }

    func testSpeechCacheEntriesExpire() async {
        let clock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let cache = AppleSpeechResolutionCache(lifetime: 10, now: { clock.now })
        let calls = CallCounter()
        let english = SpeechLanguage(locale: Locale(identifier: "en-US"), module: .speech)
        _ = await cache.resolved(for: "key") {
            _ = calls.next()
            return english
        }
        _ = await cache.resolved(for: "key") {
            _ = calls.next()
            return english
        }
        XCTAssertEqual(calls.count, 1)
        clock.now = clock.now.addingTimeInterval(11)
        _ = await cache.resolved(for: "key") {
            _ = calls.next()
            return english
        }
        XCTAssertEqual(calls.count, 2)
    }
}

/// How many times the fake reservation or release was asked for.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }

    /// The 1-based number of this call.
    func next() -> Int {
        lock.withLock {
            calls += 1
            return calls
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(now: Date) {
        value = now
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
