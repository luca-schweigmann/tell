import XCTest
@testable import Tell

final class KeyboardDictationRoutingTests: XCTestCase {
    // MARK: - DictationRoute

    func testDictationRoutePrecedenceTable() {
        // Full Access off always routes to setUp.
        for modelInstalled in [false, true] {
            for warm in [false, true] {
                for local in [false, true] {
                    XCTAssertEqual(
                        DictationRoute.resolve(
                            hasFullAccess: false,
                            isModelInstalled: modelInstalled,
                            isWarmAvailable: warm,
                            localAvailable: local,
                            opensHexReason: .memory
                        ),
                        .setUp
                    )
                }
            }
        }

        // Full Access on, Hex's model not installed: the keyboard still dictates by itself where
        // it can (it uses its own speech model), else needsModel.
        for warm in [false, true] {
            for local in [false, true] {
                XCTAssertEqual(
                    DictationRoute.resolve(
                        hasFullAccess: true,
                        isModelInstalled: false,
                        isWarmAvailable: warm,
                        localAvailable: local,
                        opensHexReason: .speechModel
                    ),
                    local ? .inKeyboard : .needsModel
                )
            }
        }

        // Build 36: an active, healthy warm session takes the dictation over its running native
        // stereo session even when local dictation is available.
        for local in [false, true] {
            let route = DictationRoute.resolve(
                hasFullAccess: true,
                isModelInstalled: true,
                isWarmAvailable: true,
                localAvailable: local,
                opensHexReason: .memory
            )
            XCTAssertEqual(route, .warm)
            XCTAssertTrue(route.dictatesInPlace)
        }

        // With the warm session off, the local WebKit cold start stays the route.
        let localRoute = DictationRoute.resolve(
            hasFullAccess: true,
            isModelInstalled: true,
            isWarmAvailable: false,
            localAvailable: true,
            opensHexReason: nil
        )
        XCTAssertEqual(localRoute, .inKeyboard)
        XCTAssertTrue(localRoute.dictatesInPlace)

        // A local WebKit capture already running is binding: even an active warm session must
        // never replace or discard it mid-dictation.
        for warm in [false, true] {
            for local in [false, true] {
                let route = DictationRoute.resolve(
                    hasFullAccess: true,
                    isModelInstalled: true,
                    isWarmAvailable: warm,
                    localAvailable: local,
                    opensHexReason: .memory,
                    isLocalCaptureActive: true
                )
                XCTAssertEqual(route, .inKeyboard)
                XCTAssertTrue(route.dictatesInPlace)
            }
        }

        // Otherwise opensHex carries the reason (or nil when unsupported).
        for reason: KeyboardSelfDictation.Reason? in [nil, .memory, .speechModel, .languageUnavailable, .webCapture, .openedHex] {
            let route = DictationRoute.resolve(
                hasFullAccess: true,
                isModelInstalled: true,
                isWarmAvailable: false,
                localAvailable: false,
                opensHexReason: reason
            )
            XCTAssertEqual(route, .opensHex(reason))
            XCTAssertFalse(route.dictatesInPlace)
        }
    }

    /// Lockdown Mode takes WebKit's microphone away: the verdict is kept for this iOS version, the
    /// tap says to dictate in Tell instead of failing in the capture, and a warm Tell still dictates.
    func testLockdownModeSendsTheNextTapToTellUntilItIsOffOrIOSChanges() throws {
        let suite = "tell.tests.capture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func reason() -> KeyboardSelfDictation.Reason? {
            KeyboardSelfDictation(defaults: defaults).handoffReason(osMajorVersion: 27, includeRecentHandoff: false)
        }
        let known = KeyboardCaptureAvailability(defaults: defaults)
        XCTAssertNil(reason(), "nothing known yet: the keyboard tries")

        known.record(available: false)
        XCTAssertEqual(reason(), .webCapture)
        XCTAssertEqual(
            KeyboardSelfDictation(defaults: defaults)
                .handoffReason(osMajorVersion: 27, hasMemoryToStart: false, includeRecentHandoff: false),
            .webCapture, "memory coming back wouldn't help"
        )
        let route = DictationRoute.resolve(
            hasFullAccess: true, isModelInstalled: true, isWarmAvailable: false, localAvailable: false,
            opensHexReason: reason()
        )
        let block = try XCTUnwrap(KeyboardDictationBlock.resolve(route: route, language: "de-DE"))
        XCTAssertEqual(block, .webCapture)
        XCTAssertFalse(block.line.isEmpty)
        XCTAssertNotEqual(block.line, KeyboardDictationBlock.memory.line)
        XCTAssertEqual(
            DictationRoute.resolve(
                hasFullAccess: true, isModelInstalled: true, isWarmAvailable: true, localAvailable: false,
                opensHexReason: reason()
            ),
            .warm, "Tell records without WebKit"
        )

        XCTAssertFalse(
            KeyboardCaptureAvailability(defaults: defaults, osVersion: "99.0.0").isUnavailable,
            "another iOS version asks again"
        )
        known.record(available: true)
        XCTAssertNil(reason(), "Lockdown Mode is off: the keyboard dictates again")
        XCTAssertFalse(KeyboardCaptureAvailability(defaults: nil).isUnavailable)
    }

    func testAHealthyWarmSnapshotIsDistinctFromALocalOrStaleCapture() {
        let t0 = 10_000.0
        let warm = KeyboardSnapshot(state: .ready, heartbeat: t0, expiresAt: t0 + 900)
        XCTAssertTrue(warm.isWarmSessionActive(at: t0))
        XCTAssertTrue(warm.isWarmSessionActive(at: t0 + 2.9))
        XCTAssertFalse(warm.isWarmSessionActive(at: t0 + 3.0), "stale heartbeat is not healthy")
        XCTAssertFalse(KeyboardSnapshot(state: .ready, heartbeat: t0, expiresAt: t0).isWarmSessionActive(at: t0))
        XCTAssertFalse(KeyboardSnapshot(state: .recording, heartbeat: t0, expiresAt: t0 + 900).isWarmSessionActive(at: t0))
        XCTAssertFalse(KeyboardSnapshot(state: .ready, heartbeat: 0, expiresAt: t0 + 900).isWarmSessionActive(at: t0))
    }

    /// Build 37 P0 (`test52`): Tell starts the touch-down's provisional warm job in under 50 ms
    /// and publishes `.recording` for the armed job before the finger lifts. Touch-up must
    /// confirm that job instead of rejecting the non-`.ready` snapshot and cancelling it 1.5 s later.
    @MainActor
    func testWarmTouchDownConfirmsTheJobTellAlreadyRecordsInsteadOfAbandoningIt() throws {
        let suite = "tell.tests.warm.confirm.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = KeyboardBridge(defaults: defaults, containerURL: directory)
        let t0 = 10_000.0
        let armedJobID = "warm-tap-\(UUID().uuidString)"

        // Warm session ready; the Hex key's touch-down arms a provisional start.
        bridge.publish(KeyboardSnapshot(state: .ready, heartbeat: t0, expiresAt: t0 + 900))
        bridge.send(.start, jobID: armedJobID, style: .polished, sentAt: t0, provisional: true)
        XCTAssertEqual(bridge.latestCommand()?.kind, .start)
        XCTAssertEqual(bridge.latestCommand()?.isProvisional, true)

        // The warm app picks it up immediately and reports the armed job recording.
        let recording = KeyboardSnapshot(
            state: .recording,
            heartbeat: t0 + 0.05,
            expiresAt: t0 + 900,
            recordingStartedAt: t0,
            jobID: armedJobID
        )
        bridge.publish(recording)
        let now = t0 + 0.10
        let snapshot = bridge.snapshot()
        XCTAssertEqual(snapshot.state, .recording)
        XCTAssertEqual(snapshot.jobID, armedJobID)
        XCTAssertFalse(snapshot.isWarmSessionActive(at: now), "the old ready-only guard must not decide this")
        XCTAssertTrue(
            snapshot.canConfirmOrStartWarm(armedJobID: armedJobID, at: now),
            "touch-up must accept the running provisional job"
        )
        XCTAssertEqual(snapshot.warmDictationCommand(armedJobID: armedJobID, at: now), .confirm)

        // `startWarmDictation()` sends exactly that command for the armed job.
        let command = try XCTUnwrap(snapshot.warmDictationCommand(armedJobID: armedJobID, at: now))
        bridge.send(command, jobID: armedJobID, style: .polished, sentAt: now)
        XCTAssertEqual(bridge.latestCommand()?.kind, .confirm)
        XCTAssertEqual(bridge.latestCommand()?.jobID, armedJobID)

        // Keep the warm route and recording stage while this job starts, records and transcribes.
        for state in [KeyboardDictationState.starting, .recording, .transcribing] {
            let active = KeyboardSnapshot(
                state: state,
                heartbeat: now,
                expiresAt: t0 + 900,
                jobID: armedJobID
            )
            XCTAssertTrue(active.isWarmDictationActive(jobID: armedJobID, at: now), "\(state)")
            XCTAssertTrue(active.isWarmActiveForKeyboard(armedJobID: armedJobID, activeJobID: nil, at: now), "\(state)")
            XCTAssertTrue(active.isWarmActiveForKeyboard(armedJobID: nil, activeJobID: armedJobID, at: now), "\(state)")
        }
        let model = KeyboardViewModel()
        model.onLocalDictateTap = {}
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: recording,
            isModelInstalled: true,
            style: .polished,
            now: now,
            animated: false,
            isWarmSessionActive: recording.isWarmActiveForKeyboard(
                armedJobID: nil,
                activeJobID: armedJobID,
                at: now
            ),
            isLocalCaptureActive: false
        )
        XCTAssertEqual(model.stagePhase, .recording)
        XCTAssertEqual(model.route, .warm, "the running warm job must not flip the route to .inKeyboard")

        // Negative guards: another job, a stale heartbeat or no warm session at all never confirms.
        XCTAssertFalse(snapshot.canConfirmOrStartWarm(armedJobID: "other-job", at: now))
        XCTAssertNil(snapshot.warmDictationCommand(armedJobID: "other-job", at: now))
        XCTAssertFalse(
            KeyboardSnapshot(state: .recording, heartbeat: t0, expiresAt: t0 + 900, jobID: "stale")
                .canConfirmOrStartWarm(armedJobID: "stale", at: t0 + 4),
            "a stale heartbeat is not an active capture"
        )
        XCTAssertFalse(
            KeyboardSnapshot(state: .offline, heartbeat: 0, expiresAt: 0, jobID: "gone")
                .canConfirmOrStartWarm(armedJobID: "gone", at: t0)
        )

        // Without an armed job, a healthy warm session sends a fresh `.start`.
        let ready = KeyboardSnapshot(state: .ready, heartbeat: now, expiresAt: now + 900)
        XCTAssertTrue(ready.canConfirmOrStartWarm(armedJobID: nil, at: now))
        XCTAssertEqual(ready.warmDictationCommand(armedJobID: nil, at: now), .start)
    }

    /// Build 37 D1: a fresh keyboard instance reopened after closing the keyboard or switching
    /// apps while Tell still records a warm dictation adopts that job and keeps the `.warm`
    /// route, so no local WebKit capture starts and Stop/Done stay attached to the recording.
    @MainActor
    func testFreshKeyboardReattachesToRunningWarmJobAndKeepsWarmRoute() throws {
        let t0 = 10_000.0
        let suite = "tell.tests.warm.reattach.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = KeyboardBridge(defaults: defaults, containerURL: directory)
        let jobID = "warm-recording-\(UUID().uuidString)"
        let field = UUID()
        let recording = KeyboardSnapshot(
            state: .recording,
            heartbeat: t0,
            expiresAt: t0 + 900,
            recordingStartedAt: t0,
            jobID: jobID,
            targetDocument: field
        )
        let now = t0 + 0.2
        XCTAssertTrue(recording.isAvailable(at: now))
        XCTAssertEqual(recording.reattachableWarmJobID(at: now), jobID)
        XCTAssertTrue(recording.isWarmActiveForKeyboard(armedJobID: nil, activeJobID: nil, at: now))
        for state in [KeyboardDictationState.starting, .recording, .transcribing] {
            let active = KeyboardSnapshot(state: state, heartbeat: now, expiresAt: t0 + 900, jobID: jobID)
            XCTAssertEqual(active.reattachableWarmJobID(at: now), jobID, "\(state)")
            XCTAssertTrue(active.isWarmActiveForKeyboard(armedJobID: nil, activeJobID: nil, at: now), "\(state)")
        }
        XCTAssertNil(
            KeyboardSnapshot(state: .recording, heartbeat: t0 - 4, expiresAt: t0 + 900, jobID: jobID)
                .reattachableWarmJobID(at: now),
            "a stale heartbeat is not re-attached"
        )
        XCTAssertNil(
            KeyboardSnapshot(state: .ready, heartbeat: now, expiresAt: now + 900, jobID: jobID)
                .reattachableWarmJobID(at: now),
            "an idle ready session needs no active job id"
        )

        bridge.publish(recording)
        let appSnapshot = bridge.snapshot()
        let adopted = try XCTUnwrap(
            appSnapshot.reattachableWarmJobID(at: now),
            "syncFromBridge adopts appSnapshot.jobID for a fresh keyboard instance"
        )
        XCTAssertEqual(adopted, jobID)
        let model = KeyboardViewModel()
        model.onLocalDictateTap = {}
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: appSnapshot,
            isModelInstalled: true,
            style: .polished,
            now: now,
            animated: false,
            isWarmSessionActive: appSnapshot.isWarmActiveForKeyboard(
                armedJobID: nil,
                activeJobID: adopted,
                at: now
            ),
            isLocalCaptureActive: false
        )
        XCTAssertEqual(model.stagePhase, .recording)
        XCTAssertEqual(model.route, .warm)
        XCTAssertTrue(model.dictatesThroughHex)
    }

    @MainActor
    func testTheKeyboardRouteUsesTheHealthyWarmSessionAndLocksOneRoutePerPress() {
        let t0 = 10_000.0
        let model = KeyboardViewModel()
        model.onLocalDictateTap = {}
        let warm = KeyboardSnapshot(state: .ready, heartbeat: t0, expiresAt: t0 + 900)
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: warm,
            isModelInstalled: true,
            style: .polished,
            now: t0,
            animated: false
        )
        XCTAssertTrue(model.isWarmSessionActive)
        XCTAssertEqual(model.route, .warm)

        // Touch-down fixes the route; a warm transition mid-press cannot switch the gesture.
        model.lockRouteForPress()
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: warm,
            isModelInstalled: true,
            style: .polished,
            now: t0 + 0.1,
            animated: false,
            isWarmSessionActive: false,
            isLocalCaptureActive: false
        )
        XCTAssertEqual(model.route, .warm, "route stays fixed for this press")
        model.unlockRouteAfterPress()
        XCTAssertEqual(model.route, .inKeyboard, "warm off falls back to the local WebKit cold start")

        // An already running local capture stays local even when the warm session comes up.
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: warm,
            isModelInstalled: true,
            style: .polished,
            now: t0 + 0.2,
            animated: false,
            isWarmSessionActive: true,
            isLocalCaptureActive: true
        )
        XCTAssertEqual(model.route, .inKeyboard)
    }

    // MARK: - KeyboardParakeetPlan & Language Normalization

    @MainActor
    func testKeyboardParakeetPlanTable() {
        let mb = KeyboardParakeetBudget.megabyte
        let largeLimit = 177 * mb
        let smallLimit = 100 * mb

        func plan(
            enabled: Bool = true,
            fits: Bool = true,
            multilingual: String? = nil,
            wanted: String? = "en-US",
            limit: Int? = largeLimit,
            v2Downloaded: Bool = false,
            ultraDownloaded: Bool = false
        ) -> KeyboardParakeetPlan {
            KeyboardParakeetPlan.resolve(
                isEnabled: enabled,
                fitsDevice: fits,
                multilingualLanguage: multilingual,
                wantedLanguage: wanted,
                keyboardLimit: limit,
                v2Downloaded: v2Downloaded,
                ultraDownloaded: ultraDownloaded
            )
        }

        XCTAssertEqual(plan(enabled: false), .off)
        XCTAssertEqual(plan(fits: false), .off)
        XCTAssertNil(plan(enabled: false).modelChoice)

        // Multilingual downloaded + fits -> parakeetUltra choice; too small -> nil choice (no drift!).
        let ultraReady = plan(multilingual: "nl-NL", limit: largeLimit, ultraDownloaded: true)
        XCTAssertEqual(ultraReady, .multilingual(language: "nl-NL", downloaded: true, fitsKeyboardLimit: true))
        XCTAssertEqual(ultraReady.modelChoice?.model, .parakeetUltra)
        XCTAssertEqual(ultraReady.modelChoice?.language, "nl-NL")
        XCTAssertFalse(ultraReady.awaitsV2Download)
        XCTAssertEqual(KeyboardParakeetDownload.hold(plan: ultraReady, unmetered: true, freeBytes: 8_000_000_000), .otherEngine)

        let ultraTooSmall = plan(multilingual: "nl-NL", limit: smallLimit, ultraDownloaded: true)
        XCTAssertEqual(ultraTooSmall, .multilingual(language: "nl-NL", downloaded: true, fitsKeyboardLimit: false))
        XCTAssertNil(ultraTooSmall.modelChoice, "measured keyboard limit below requiredLimit prevents loading")

        let ultraMissing = plan(multilingual: "nl-NL", limit: largeLimit, ultraDownloaded: false)
        XCTAssertNil(ultraMissing.modelChoice)

        // Settings › Dictation › Model switched: the model picked before keeps dictating English
        // until the new one is here (it goes only once the new one has loaded once).
        let multilingualPickedEnglishStill = plan(multilingual: "en-US", v2Downloaded: true, ultraDownloaded: false)
        XCTAssertEqual(multilingualPickedEnglishStill, .readyV2(language: "en-US"))
        XCTAssertEqual(multilingualPickedEnglishStill.modelChoice?.model, .parakeetV2)
        XCTAssertEqual(plan(multilingual: "en-US", v2Downloaded: true, ultraDownloaded: true).modelChoice?.model, .parakeetUltra)
        XCTAssertNil(plan(multilingual: "nl-NL", v2Downloaded: true, ultraDownloaded: false).modelChoice, "English's model only takes English")
        let englishPickedUltraStill = plan(v2Downloaded: false, ultraDownloaded: true)
        XCTAssertEqual(englishPickedUltraStill, .awaitingV2DownloadUsingUltra(language: "en-US"))
        XCTAssertEqual(englishPickedUltraStill.modelChoice?.model, .parakeetUltra)
        XCTAssertNil(
            KeyboardParakeetDownload.hold(plan: englishPickedUltraStill, unmetered: true, freeBytes: 8_000_000_000),
            "English's model still downloads by itself"
        )
        XCTAssertEqual(plan(v2Downloaded: true, ultraDownloaded: true).modelChoice?.model, .parakeetV2)

        // Non-English and nil wanted language.
        XCTAssertEqual(plan(wanted: "es-ES"), .notEnglish)
        XCTAssertEqual(plan(wanted: nil), .notEnglish)
        XCTAssertEqual(KeyboardParakeetDownload.hold(plan: .notEnglish, unmetered: true, freeBytes: 8_000_000_000), .notEnglish)

        // Unmeasured limit holds V2 auto-download and hides notice, but permits V2 choice if downloaded (e.g. simulator).
        let unmeasuredEmpty = plan(limit: nil, v2Downloaded: false)
        XCTAssertEqual(unmeasuredEmpty, .unmeasured(language: "en-US", v2Downloaded: false))
        XCTAssertNil(unmeasuredEmpty.modelChoice)
        XCTAssertFalse(unmeasuredEmpty.awaitsV2Download)
        XCTAssertEqual(KeyboardParakeetDownload.hold(plan: unmeasuredEmpty, unmetered: true, freeBytes: 8_000_000_000), .keyboardNotMeasured)

        let unmeasuredDownloaded = plan(limit: nil, v2Downloaded: true)
        XCTAssertEqual(unmeasuredDownloaded.modelChoice?.model, .parakeetV2)
        XCTAssertFalse(unmeasuredDownloaded.awaitsV2Download)

        // Too small keyboard blocks V2 load, notice, and auto-download consistently.
        let tooSmall = plan(limit: smallLimit, v2Downloaded: true)
        XCTAssertEqual(tooSmall, .tooSmall)
        XCTAssertNil(tooSmall.modelChoice, "measured small keyboard never attempts V2 load")
        XCTAssertFalse(tooSmall.awaitsV2Download)
        XCTAssertEqual(KeyboardParakeetDownload.hold(plan: tooSmall, unmetered: true, freeBytes: 8_000_000_000), .keyboardTooSmall)

        // Awaiting V2 download shows notice and allows auto-download on Wi-Fi with space.
        let awaiting = plan(limit: largeLimit, v2Downloaded: false)
        XCTAssertEqual(awaiting, .awaitingV2Download(language: "en-US"))
        XCTAssertNil(awaiting.modelChoice)
        XCTAssertTrue(awaiting.awaitsV2Download)
        XCTAssertNil(KeyboardParakeetDownload.hold(plan: awaiting, unmetered: true, freeBytes: 8_000_000_000))
        XCTAssertEqual(KeyboardParakeetDownload.hold(plan: awaiting, unmetered: false, freeBytes: 8_000_000_000), .notOnWiFi)

        // Ready V2 selects Parakeet V2 and hides notice.
        let ready = plan(limit: largeLimit, v2Downloaded: true)
        XCTAssertEqual(ready, .readyV2(language: "en-US"))
        XCTAssertEqual(ready.modelChoice?.model, .parakeetV2)
        XCTAssertEqual(ready.modelChoice?.language, "en-US")
        XCTAssertFalse(ready.awaitsV2Download)

        // Settings' row: the keyboard's "ready" is about English. Dictating Hindi after the
        // download, Apple Speech takes it, and the row says so rather than "Ready".
        let now = Date()
        func line(_ hold: KeyboardParakeetDownload.Hold?) -> String? {
            KeyboardParakeetStatus.line(state: .idle, isDownloaded: true, hold: hold, keyboardState: (.ready, now), now: now)
        }
        XCTAssertEqual(line(nil), "Ready in the keyboard")
        XCTAssertEqual(line(.notEnglish), "Only for English dictation.")
        XCTAssertEqual(
            KeyboardParakeetStatus.line(state: .idle, isDownloaded: false, hold: .notEnglish, keyboardState: nil, now: now),
            "Only for English dictation."
        )

        // Model: Multilingual. Its download speaks for itself; once on the iPhone, what the
        // keyboard does with it, or why it doesn't.
        func multilingual(
            downloaded: Bool = true,
            takes: Bool = true,
            fits: Bool = true,
            _ state: KeyboardParakeetSettings.KeyboardState?
        ) -> String? {
            KeyboardParakeetStatus.multilingualLine(
                isDownloaded: downloaded,
                takesLanguage: takes,
                fitsKeyboard: fits,
                keyboardState: state.map { ($0, now) },
                now: now
            )
        }
        XCTAssertNil(multilingual(downloaded: false, .ready))
        XCTAssertEqual(multilingual(.ready), "Ready in the keyboard")
        XCTAssertEqual(
            multilingual(.preparing),
            "Getting ready in the keyboard. After a download or an update, this takes a little longer."
        )
        XCTAssertEqual(multilingual(nil), "Downloaded. The keyboard gets it ready the next time it opens.")
        XCTAssertEqual(
            multilingual(fits: false, nil),
            "This iPhone's keyboard doesn't have the memory for it, so it uses Apple's speech recognition."
        )
        XCTAssertEqual(
            multilingual(takes: false, .ready),
            "Not for this dictation language, so the keyboard uses Apple's speech recognition."
        )
        // Only the picked model stays, and the other goes only once the picked one is downloaded
        // and has loaded once, and never while Hex dictates with it.
        func unpicked(
            _ picked: SpeechModelChoice,
            english: (Bool, Bool) = (true, true),
            multilingual: (Bool, Bool) = (true, true),
            hex: KeyboardParakeetPlan.Model? = nil
        ) -> KeyboardParakeetPlan.Model? {
            SpeechModelChoice.unpicked(
                picked: picked,
                englishDownloaded: english.0,
                englishLoaded: english.1,
                multilingualDownloaded: multilingual.0,
                multilingualLoaded: multilingual.1,
                hexDictatesWith: hex
            )
        }
        XCTAssertEqual(unpicked(.multilingual), .parakeetV2)
        XCTAssertNil(unpicked(.multilingual, multilingual: (false, false)), "still downloading: English's stays and dictates")
        XCTAssertNil(unpicked(.multilingual, multilingual: (true, false)), "downloaded, not loaded yet")
        XCTAssertNil(unpicked(.multilingual, english: (false, false)), "nothing to remove")
        XCTAssertNil(unpicked(.multilingual, hex: .parakeetV2), "Hex dictates with English's")
        XCTAssertEqual(unpicked(.english), .parakeetUltra)
        XCTAssertNil(unpicked(.english, english: (true, false)))
        XCTAssertNil(unpicked(.english, english: (false, false)), "a download that failed leaves the multilingual one")
        XCTAssertNil(unpicked(.english, hex: .parakeetUltra))

        // Settings says "25 European languages": the multilingual model's 25, all European.
        let european: Set<String> = [
            "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
            "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
        ]
        XCTAssertEqual(MultilingualParakeetSettings.languages, european)
    }

    // MARK: - DictationPipeline.Preferences

    @MainActor
    func testDictationPipelinePreferencesSnapshotIsIsolatedFromLaterSettingChanges() async throws {
        let suite = "hex.tests.pipeline-prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let lowercase = DictationLowercaseSettings(defaults: defaults)
        let period = DictationPeriodSettings(defaults: defaults)
        lowercase.isEnabled = true
        period.isEnabled = false

        let snapshot = DictationPipeline.Preferences.current(
            style: .polished,
            vocabulary: CustomVocabularySettings(defaults: defaults),
            corrections: [],
            lowercase: lowercase,
            lists: DictationListSettings(defaults: defaults),
            punctuation: DictationPunctuationSettings(defaults: defaults),
            numbers: DictationNumberSettings(defaults: defaults),
            period: period
        )

        // Flip settings after capture started; the snapshot keeps what was active at start.
        lowercase.isEnabled = false
        period.isEnabled = true

        let pipeline = DictationPipeline(preferences: snapshot, language: "en-US")
        let stages = await pipeline.run("Hello world")
        XCTAssertEqual(stages.formatted, "hello world")
    }
}
