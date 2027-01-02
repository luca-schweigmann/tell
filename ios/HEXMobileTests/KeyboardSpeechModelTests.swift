import AVFAudio
import CoreMedia
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class KeyboardSpeechModelTests: DictationControllerTestCase {
    /// Build 35: Apple Speech single-pass is the default on every iPhone (4, 6 and 8 GB).
    /// Both offline models are opt-in, so a fresh settings store leaves the single-pass live
    /// analyzer in charge (`liveSinglePassFailure == nil`) and never cancels it for a model.
    func testAppleSinglePassIsTheDefaultOnEveryIPhone() throws {
        for memory: UInt64 in [4_000_000_000, 6_000_000_000, 8_000_000_000] {
            let suite = "hex.tests.appleDefault.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            XCTAssertFalse(CohereNanoSettings(defaults: defaults).isEnabled)
            XCTAssertFalse(KeyboardParakeetSettings(defaults: defaults).isEnabled)
            let plan = KeyboardParakeetPlan.current(
                defaults: defaults,
                preferred: ["de-DE"],
                physicalMemory: memory,
                v2Downloaded: true,
                ultraDownloaded: true
            )
            XCTAssertEqual(plan, .off, "cached model files never override the Apple default (\(memory))")
            XCTAssertNil(plan.modelChoice)
            XCTAssertNil(
                LiveSinglePass.standAsideReason(
                    defaults: defaults,
                    cohereWillTranscribe: { true },
                    parakeetWillTranscribe: { true }
                ),
                "default settings let Apple's live single-pass finish at \(memory) bytes RAM, even with ready models"
            )
        }
    }

    /// An explicit model opt-in takes the dictation only once that model is ready.
    func testOptInModelsTakeOverSinglePassOnlyWhenReady() throws {
        let suite = "hex.tests.singlePassOptIn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reason = { (cohere: Bool, parakeet: Bool) in
            LiveSinglePass.standAsideReason(
                defaults: defaults,
                cohereWillTranscribe: { cohere },
                parakeetWillTranscribe: { parakeet }
            )
        }
        CohereNanoSettings(defaults: defaults).isEnabled = true
        XCTAssertNil(reason(false, true), "an opted-in Cohere that is not ready leaves Apple in charge")
        XCTAssertEqual(reason(true, false), .keyboardModel)
        CohereNanoSettings(defaults: defaults).isEnabled = false
        KeyboardParakeetSettings(defaults: defaults).isEnabled = true
        XCTAssertNil(reason(true, false), "Cohere readiness never counts while its opt-in is off")
        XCTAssertEqual(reason(false, true), .keyboardModel)
    }

    func testAMultilingualParakeetLoadThatEndedHexIsKeptApartFromV2s() {
        let ultra = ParakeetLoadGuard(model: ParakeetUltraTranscriber.loadGuardModel, defaults: defaults)
        for _ in 0..<2 {
            ultra.begin()
            ultra.noteLaunch()
        }
        let v2 = ParakeetLoadGuard(defaults: defaults)
        v2.noteLaunch()
        XCTAssertFalse(v2.lastLoadWasInterrupted)
        XCTAssertTrue(ultra.lastLoadWasInterrupted)
        ultra.forget()
        XCTAssertFalse(ultra.lastLoadWasInterrupted, "turning the experiment on again tries again")
        XCTAssertFalse(ParakeetCompileRecord(key: ParakeetUltraTranscriber.compileRecordKey, defaults: defaults).isCurrent)
    }

    func testMultilingualParakeetNeverTakesDictationUntilItIsReady() {
        let step = DictationController.multilingualStep
        XCTAssertEqual(step(nil, true, true), .none, "off, another language, or set aside")
        XCTAssertEqual(step("nl-NL", false, false), .download, "the usual engine dictates while it downloads")
        XCTAssertEqual(step("nl-NL", false, true), .download)
        XCTAssertEqual(step("nl-NL", true, false), .loadBeside, "a first load compiles beside the usual engine")
        XCTAssertEqual(step("nl-NL", true, true), .dictate)
        XCTAssertEqual(
            ParakeetPreparationProgress(downloads: true, compiledBefore: false).downloadDetail,
            "Downloading the speech model",
            "V2's words are unchanged"
        )
    }

    func testTheKeyboardLoadsParakeetOnlyWithTheRoomMeasuredOnAnIPhone() {
        let mb = KeyboardParakeetBudget.megabyte
        XCTAssertEqual(KeyboardParakeetBudget.requiredLimit, 131 * mb, "V2 and Ultra alike")
        // An iPhone 17 Pro's keyboard: a 177 MB limit, 33 MB used before Hex's keyboard records.
        XCTAssertTrue(KeyboardParakeetBudget.allowsLoad(footprint: 33 * mb, available: 144 * mb))
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsLoad(footprint: 20 * mb, available: 80 * mb),
            "a 100 MB limit: with the model loaded the keyboard records at up to 91 MB"
        )
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsLoad(footprint: 33 * mb, available: 44 * mb),
            "a 77 MB limit keeps Apple's speech recognition"
        )
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsLoad(footprint: 120 * mb, available: 50 * mb),
            "too little left, whatever the limit"
        )
        XCTAssertTrue(KeyboardParakeetBudget.allowsTranscription(footprint: 60 * mb, available: 117 * mb, audioSeconds: 10))
        XCTAssertTrue(
            KeyboardParakeetBudget.allowsTranscription(footprint: 56 * mb, available: 121 * mb, audioSeconds: 9.4),
            "Hex's keyboard recording on the iPhone 17 Pro"
        )
        XCTAssertFalse(KeyboardParakeetBudget.allowsTranscription(footprint: 160 * mb, available: 17 * mb, audioSeconds: 5))
        XCTAssertTrue(
            KeyboardParakeetBudget.allowsLoad(footprint: 20 * mb, available: 0, allowUnboundedZero: true),
            "no limit where iOS sets none (the simulator)"
        )
        XCTAssertFalse(KeyboardParakeetBudget.allowsLoad(footprint: 20 * mb, available: 0, allowUnboundedZero: false))
    }

    func testALongDictationGoesToApplesEngineWhichStreamsIt() {
        let mb = KeyboardParakeetBudget.megabyte
        XCTAssertEqual(KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: 60), 54 * mb, "24 MB and 0.5 MB a second")
        // The iPhone 17 Pro's keyboard after many dictations: 91 MB of its 177 MB.
        XCTAssertTrue(KeyboardParakeetBudget.allowsTranscription(footprint: 91 * mb, available: 86 * mb, audioSeconds: 60))
        XCTAssertTrue(KeyboardParakeetBudget.allowsTranscription(footprint: 91 * mb, available: 86 * mb, audioSeconds: 90))
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsTranscription(footprint: 91 * mb, available: 86 * mb, audioSeconds: 91),
            "longer than 90 s goes to Apple's engine, whatever the room"
        )
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsTranscription(footprint: 91 * mb, available: 50 * mb, audioSeconds: 60),
            "a keyboard with less room: 60 s needs 54 MB"
        )
        XCTAssertTrue(KeyboardParakeetBudget.allowsTranscription(footprint: 91 * mb, available: 50 * mb, audioSeconds: 40))
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsTranscription(footprint: 20 * mb, available: 0, audioSeconds: 120, allowUnboundedZero: true),
            "the cap holds where iOS sets no limit (the simulator)"
        )
    }

    /// Settings › Dictation › Model: both models' downloads start by themselves only on Wi-Fi
    /// (TestFlight build 151: Multilingual started a 632 MB download over mobile data the moment
    /// it was picked, while English waited for Wi-Fi). Use mobile data is one decision for that
    /// model's download, kept until it is on the iPhone; picking the other model asks again.
    func testSpeechModelDownloadsWaitForWiFiUnlessMobileDataIsAllowedForThatModel() {
        let network = SpeechModelDownloadNetwork(defaults: defaults, isUnmetered: nil, watchesConnection: false)
        var reports: [Bool] = []
        network.observe { reports.append($0) }
        XCTAssertFalse(network.mayDownload(.english), "before the connection is known")
        XCTAssertFalse(network.mayDownload(.multilingual))

        network.report(unmetered: false)
        XCTAssertFalse(network.mayDownload(.english), "cellular, a hotspot or Low Data Mode")
        XCTAssertFalse(network.mayDownload(.multilingual))

        network.allowMobileData(for: .multilingual)
        XCTAssertTrue(network.mayDownload(.multilingual), "Use mobile data")
        XCTAssertFalse(network.mayDownload(.english), "only for that model")
        XCTAssertTrue(
            SpeechModelDownloadNetwork(defaults: defaults, watchesConnection: false).usesMobileData(for: .multilingual),
            "kept for a download Hex picks up at the next launch"
        )
        network.forgetMobileData(for: .english)
        XCTAssertTrue(network.usesMobileData(for: .multilingual), "English finishing leaves Multilingual's alone")
        network.forgetMobileData(for: .multilingual)
        XCTAssertFalse(network.mayDownload(.multilingual), "on the iPhone: the next download asks again")

        network.allowMobileData(for: .english)
        network.forgetMobileData()
        XCTAssertFalse(network.mayDownload(.english), "the other model picked: asks again")

        network.report(unmetered: true)
        network.report(unmetered: true)
        XCTAssertTrue(network.mayDownload(.english), "on Wi-Fi both start at once")
        XCTAssertTrue(network.mayDownload(.multilingual))
        XCTAssertEqual(reports, [false, true], "each change told once")
    }

    func testTheKeyboardsSpeechModelNeverDownloadsByItselfOverCellular() {
        func unmetered(satisfied: Bool = true, expensive: Bool = false, constrained: Bool = false, cellular: Bool = false) -> Bool {
            KeyboardParakeetDownload.isUnmetered(satisfied: satisfied, expensive: expensive, constrained: constrained, cellular: cellular)
        }
        XCTAssertTrue(unmetered(), "Wi-Fi, or a VPN over Wi-Fi")
        XCTAssertFalse(unmetered(satisfied: false), "no connection")
        XCTAssertFalse(unmetered(expensive: true), "a personal hotspot, or cellular as iOS usually prices it")
        XCTAssertFalse(unmetered(constrained: true), "Low Data Mode")
        XCTAssertFalse(unmetered(cellular: true), "5G that iOS calls not expensive under Allow More Data on 5G")
        XCTAssertFalse(unmetered(expensive: true, cellular: true), "ordinary cellular")
    }

    func testZeroAvailableMemoryIsRejectedOnRealDeviceAndOnlyAllowedOnSimulator() {
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsLoad(footprint: 50 << 20, available: 0, allowUnboundedZero: false),
            "available == 0 on a real iPhone means AT/OVER Jetsam limit!"
        )
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsTranscription(footprint: 50 << 20, available: 0, audioSeconds: 5, allowUnboundedZero: false)
        )
        XCTAssertFalse(ParakeetTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: false))
        XCTAssertFalse(ParakeetUltraTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: false))
        XCTAssertNil(
            ParakeetUltraTranscriber.chosenLanguage(language: "de-DE", availableMemory: 0, setAside: false, checkingMemory: true, allowUnboundedZero: false)
        )
        // Download checks explicitly pass checkingMemory: false so downloads still work!
        XCTAssertEqual(
            ParakeetUltraTranscriber.chosenLanguage(language: "de-DE", availableMemory: 0, setAside: false, checkingMemory: false, allowUnboundedZero: false),
            "de-DE"
        )
        // Simulator keeps unbounded zero working cleanly
        XCTAssertTrue(KeyboardParakeetBudget.allowsLoad(footprint: 50 << 20, available: 0, allowUnboundedZero: true))
        XCTAssertTrue(ParakeetTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: true))
    }

    func testRouteBNormalizesAllFourLegacyCombinationsAcrossLanguagesAndCachedFiles() {
        let combos: [(ultra: Bool, kbd: Bool, ram: UInt64, expectedOn: Bool)] = [
            (false, false, 8 << 30, false),
            (false, true,  8 << 30, false),
            (true,  false, 8 << 30, false),
            (true,  true,  8 << 30, true),
            (true,  true,  6_000_000_000, false),
        ]
        for (idx, combo) in combos.enumerated() {
            let suite = "tell.p11.combo.\(idx).\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(combo.ultra, forKey: MultilingualParakeetSettings.enabledKey)
            defaults.set(combo.kbd, forKey: KeyboardParakeetSettings.enabledKey)

            let effective = KeyboardParakeetSettings.normalizeRouteBIfNeeded(defaults: defaults, physicalMemory: combo.ram)
            XCTAssertEqual(effective, combo.expectedOn, "Combo \(combo) effective mismatch")
            XCTAssertEqual(MultilingualParakeetSettings(defaults: defaults).isEnabled, combo.expectedOn)
            XCTAssertEqual(KeyboardParakeetSettings(defaults: defaults).isEnabled, combo.expectedOn)

            for lang in ["de-DE", "en-US"] {
                let plan = KeyboardParakeetPlan.current(
                    defaults: defaults,
                    preferred: [lang],
                    physicalMemory: combo.ram,
                    v2Downloaded: true,
                    ultraDownloaded: true
                )
                if combo.expectedOn {
                    XCTAssertEqual(plan.modelChoice?.model, .parakeetUltra)
                } else {
                    XCTAssertEqual(plan, .off, "Cached V2/Ultra files must NEVER override Route B OFF (\(lang))")
                    XCTAssertNil(plan.modelChoice)
                }
            }
        }

        // Verify ON -> OFF -> ON cycle cleanly toggles both keys together
        let suite = "tell.p11.cycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        KeyboardParakeetSettings.setPreciseDenglisch(true, defaults: defaults)
        XCTAssertTrue(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
        KeyboardParakeetSettings.setPreciseDenglisch(false, defaults: defaults)
        XCTAssertFalse(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
        KeyboardParakeetSettings.setPreciseDenglisch(true, defaults: defaults)
        XCTAssertTrue(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
    }
}

/// Apple Speech's timed words, which the check for invented words reads.
final class AppleSpeechWordTests: XCTestCase {
    @available(iOS 26.0, *)
    func testWordsKeepRunsSpacingAndAttachPunctuation() {
        var text = AttributedString("“")
        text += timed(" Hello", 0, 0.5, 0.9)
        text += timed(" world", 0.5, 1.0, 0.8)
        text += timed(".", 0.95, 1.05, 0.3)
        text += AttributedString("!")
        text += timed(" again", 1.0, 1.5, 0.7)

        let words = AppleSpeechWord.words(in: text)
        XCTAssertEqual(words.count, 3)
        XCTAssertEqual(words.map(\.text), ["“ Hello", " world.!", " again"])
        XCTAssertEqual(words[0].start, 0, accuracy: 0.0001)
        XCTAssertEqual(words[1].end, 1.05, accuracy: 0.0001)
        XCTAssertEqual(words[1].confidence, 0.8, accuracy: 0.0001)
        XCTAssertEqual(words[2].start, 1.0, accuracy: 0.0001)
    }

    @available(iOS 26.0, *)
    private func timed(
        _ text: String,
        _ start: Double,
        _ end: Double,
        _ confidence: Double
    ) -> AttributedString {
        var attributes = AttributeContainer()
        attributes[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: end - start, preferredTimescale: 600)
        )
        attributes[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self] = confidence
        var piece = AttributedString(text)
        piece.mergeAttributes(attributes)
        return piece
    }
}
