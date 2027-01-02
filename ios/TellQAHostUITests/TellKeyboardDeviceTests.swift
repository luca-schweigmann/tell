import XCTest

/// The real Tell keyboard on an iPhone, in the host's plain note, with sound only from a file
/// (`QADigitalAudio`): nothing records the room. What unit tests can't reach, because it needs the
/// keyboard extension, a speech model or the app in the background (`docs/klickwege-ios.md`).
///
/// The settings a test needs are set with `--qa-set` and removed again, so start from an iPhone
/// whose own values are known: `scripts/keyboard-on-iphone.sh` runs them all and puts them back.
@MainActor
final class TellKeyboardDeviceTests: XCTestCase {
    private static let sentence = "Morgen um neun treffen wir uns im Studio und planen die nächste Folge."
    private static let full = "experiments.fullKeyboard", autoStart = "settings.dictationBarAutoStart"
    /// Live words in the keyboard, and the switch of builds before 35 that still turns them on.
    private static let preview = "settings.liveDictationPreview", typesLive = "settings.liveDictationTyping"
    private static let keyboardMissing = "Missing: the Tell keyboard is off. Switch it on under Settings › Apps › Tell › Keyboards."
    private static let warm = "settings.warmDuration"

    private let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
    private var note: XCUIElement { host.textViews["qa-note"].firstMatch }
    /// The dictation bar's key is just "Diktieren", as is iOS's own microphone below Apple's keyboards.
    private var start: XCUIElement {
        button("label BEGINSWITH 'Mit Tell diktieren' OR label BEGINSWITH 'Dictate with Tell' OR (label IN {'Diktieren', 'Dictate'} AND identifier != 'dictation')")
    }
    private var audioEvents: String { host.descendants(matching: .any)["qa-hold-events"].firstMatch.label }
    private var done: XCUIElement { button("label IN {'Fertig', 'Done'}") }
    private var livePreview: XCUIElement { host.descendants(matching: .any)["tell.recording.livePreview"].firstMatch }
    private var micNotice: XCUIElement {
        host.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Mikro offen' OR label CONTAINS 'Microphone open'"
        )).firstMatch
    }
    private var tooQuiet: XCUIElement {
        host.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Zu leise' OR label CONTAINS 'Too quiet'")).firstMatch
    }

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(QALab.isSimulator, "Needs the Tell keyboard switched on and a speech model")
        XCUIApplication(bundleIdentifier: QALab.tellBundleID).terminate()
    }

    override func tearDown() async throws {
        host.terminate()
    }

    // MARK: Vorher

    /// `keyboard-on-iphone.sh` runs this first and prints what is missing.
    func test39_KeyboardIsOnWithFullAccess() {
        host.terminate()
        host.launchArguments = ["--qa-note"]
        host.launch()
        note.qaWait(10, "The note")
        let state = host.descendants(matching: .any)["qa-keyboard"].firstMatch
        func says(_ part: String, within seconds: TimeInterval) -> Bool {
            let said = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", part), object: state)
            return XCTWaiter.wait(for: [said], timeout: seconds) == .completed
        }
        XCTAssertFalse(says("list: off", within: 3), Self.keyboardMissing)
        switchToTell()
        start.qaWait(2, Self.keyboardMissing)
        XCTAssertTrue(says("full access: on", within: 10), "Missing: Full Access is off. Switch it on under Settings › Apps › Tell › Keyboards.")
    }

    // MARK: Zu leise

    /// Normal, quiet and very quiet speech that can still be understood: every word, never the hint.
    func test40_QuietSpeechKeepsEveryWord() throws {
        for level in [-26, -38, -46] { try says(Self.sentence, at: level) }
    }

    /// Ever quieter: text as long as the engine understands it (an iPhone 13 still does at -75 dB),
    /// then the hint. Never neither, and no word beside the hint.
    func test41_TooQuietSaysSo() throws {
        for level in [-75, -78, -80, -81, -82, -83, -84] {
            try dictate(at: level)
            let answer = NSPredicate { [self] _, _ in !text.isEmpty || tooQuiet.exists }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: answer, object: nil)], timeout: 30)
            let said = tooQuiet.exists
            XCTContext.runActivity(named: "PEGEL \(level) dB: «\(text)»\(said ? " + Hinweis" : "")") { _ in }
            if said {
                XCTAssertEqual(text, "")
                XCTAssertFalse(micNotice.exists, "The microphone must close before showing the error")
                return
            }
            XCTAssertFalse(text.isEmpty, "\(level) dB: neither text nor the hint. \(audioEvents)")
        }
        XCTFail("Understood at every level, so the hint never had a reason to come")
    }

    /// Independent of where speech recognition happens to stop returning partial words.
    func test50_QuietBurstsShowErrorInsteadOfMicCountdown() throws {
        open(["--qa-hold", "--qa-quiet-bursts", "--qa-audio-level", "-62"],
             set: [Self.full: "true", Self.warm: "fifteenMinutes"])
        try begin()
        pause(4)
        done.qaWait(3, "Fertig").tap()
        XCTAssertTrue(tooQuiet.waitForExistence(timeout: 20), audioEvents)
        XCTAssertEqual(text, "")
        XCTAssertFalse(micNotice.exists)
    }

    /// A quiet room without speech ends without a message and without a word.
    func test42_SilenceSaysNothing() throws {
        try dictate(at: -200)
        XCTAssertFalse(tooQuiet.waitForExistence(timeout: 15), "Nothing was said, so nothing was too quiet")
        XCTAssertEqual(text, "")
        XCTAssertTrue(start.exists, "Ready again")
    }

    // MARK: Schalter

    /// The letters are drawn, not elements: a tap where Q is writes it.
    func test43_FullKeyboardOrDictationBar() {
        let suggestion = button("label == 'Ich' OR label == 'I'")
        open(set: [Self.full: "true"])
        suggestion.qaWait(5, "The full keyboard's suggestions")
        host.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 20, dy: start.frame.maxY + 28)).tap()
        pause(1)
        XCTAssertEqual(text.lowercased(), "q")
        open(set: [Self.full: "false", Self.autoStart: "never"])
        pause(1)
        XCTAssertFalse(suggestion.exists, "Only the dictation bar")
    }

    /// By the capture itself (`--qa-hold`): the bar's hidden Fertig is in the tree, and hittable,
    /// without a dictation too, so finding it says nothing.
    func test44_AutoStartStartsTheDictationBar() throws {
        // The file is there first, so the keyboard takes it and never the microphone.
        open(["--qa-hold"], set: [Self.full: "false", Self.autoStart: "never"])
        try QALab.requireDigitalAudio("keyboard", in: host)
        XCTAssertFalse(captureStarts(within: 12), "Never waits for a tap: \(audioEvents)")
        XCTAssertEqual(text, "", "Never writes nothing")

        open(["--qa-hold"], set: [Self.full: "false", Self.autoStart: "always"])
        XCTAssertTrue(captureStarts(within: 12), "Always starts by itself: \(audioEvents)")
        pause(8)
        XCTAssertEqual(text, "", "Nothing goes in before Fertig. \(audioEvents)")
        done.qaWait(3, "Fertig").tap()
        insertedOnce()
    }

    /// Off, on, and an earlier build's "into field" switch, which now means the preview: the words
    /// show in the keyboard, never in the note, and the sentence goes in once, after Fertig.
    func test45_LiveWordsReplaceTheKeysAndGoInOnceAfterDone() throws {
        let cases: [(name: String, preview: String, typesLive: String, shows: Bool)] = [
            ("on", "true", "false", true),
            ("old switch", "", "true", true),
            ("off", "false", "false", false),
        ]
        let sentence = Set(words(Self.sentence))
        for live in cases {
            open(["--qa-hold"], set: [Self.full: "true", Self.preview: live.preview, Self.typesLive: live.typesLive])
            try begin()
            XCTAssertTrue(captureStarts(within: 12), "\(live.name): \(audioEvents)")
            if live.shows {
                // Words of the sentence, not just the placeholder.
                let spoken = NSPredicate { [self] _, _ in
                    livePreview.exists && sentence.intersection(words(livePreview.label)).count >= 3
                }
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: spoken, object: nil)], timeout: 12),
                               .completed, "\(live.name): no spoken words in the preview. \(audioEvents)")
                pause(6)   // the rest of the sentence
            } else {
                pause(8)
                XCTAssertFalse(livePreview.exists, "\(live.name): the keys stay")
            }
            XCTAssertEqual(text, "", "\(live.name): nothing goes in before Fertig. \(audioEvents)")
            done.qaWait(3, "Fertig").tap()
            insertedOnce(live.name)
            XCTAssertTrue(livePreview.waitForNonExistence(timeout: 3), "\(live.name): the keys are back")
        }
    }

    /// Three cold starts over music in a row: each one interrupts the player, and the music
    /// always comes back by itself after the dictation. Never stays paused. Logs the direct
    /// millisecond measurement from dictation stop (Done tap) until the player runs again, plus
    /// the host's own session-handback-to-play latency included in `qa-music`.
    func test46_ColdStartOverMusicAlwaysComesBack() throws {
        for round in 1...3 {
            open(["--qa-music", "--qa-hold"], set: [Self.full: "true"])
            let music = host.descendants(matching: .any)["qa-music"].firstMatch
            XCTAssertTrue(music.label.hasPrefix("playing"), music.label)
            try begin()
            pause(6)
            XCTAssertTrue(done.waitForExistence(timeout: 3), "Fertig, round \(round): \(audioEvents)")
            let stoppedAt = ProcessInfo.processInfo.systemUptime
            done.tap()
            let resumed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label BEGINSWITH 'resumed' AND label CONTAINS 'resume '"),
                object: music
            )
            XCTAssertEqual(
                XCTWaiter.wait(for: [resumed], timeout: 10),
                .completed,
                "round \(round): music never resumed: \(music.label) | \(audioEvents)"
            )
            let stopToResumeMs = Int(((ProcessInfo.processInfo.systemUptime - stoppedAt) * 1000).rounded())
            finished()
            XCTContext.runActivity(
                named: "MUSIK round=\(round) \(music.label) stop→resume \(stopToResumeMs) ms | \(audioEvents)"
            ) { _ in }
            XCTAssertTrue(music.label.hasPrefix("resumed"), "round \(round): \(music.label)")
        }
    }

    /// On the full keyboard the open microphone must be visible and close on its own.
    func test49_InstantStartShowsAndExpiresWithoutAnotherTap() throws {
        open(["--qa-hold"], set: [Self.full: "true", Self.warm: "fifteenMinutes"])
        try begin()
        pause(7)
        done.qaWait(3, "Fertig").tap()
        let released = ProcessInfo.processInfo.systemUptime
        finished()
        let notice = micNotice
        let events = host.descendants(matching: .any)["qa-hold-events"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "The microphone notice is missing. \(events.label)")
        XCTAssertTrue(notice.waitForNonExistence(timeout: 49))
        let elapsed = ProcessInfo.processInfo.systemUptime - released
        XCTAssertGreaterThanOrEqual(elapsed, 43)
        XCTAssertLessThan(elapsed, 50)
        XCTAssertTrue(start.exists)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'ended in the page: time' OR label CONTAINS 'ended: time'"), object: events)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 4), .completed, events.label)
    }

    /// Keep the same note, extension and audio track across both taps.
    func test51_SecondDictationReusesMicrophoneAndHoldsAgain() throws {
        open(["--qa-hold"], set: [Self.full: "true", Self.warm: "fifteenMinutes"])
        for turn in 1...2 {
            try begin()
            pause(7)
            done.qaWait(3, "Fertig").tap()
            let inserted = NSPredicate { [self] _, _ in
                !done.exists && start.exists && words(text).count >= turn * words(Self.sentence).count
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: inserted, object: nil)],
                                          timeout: 30), .completed, audioEvents)
            XCTAssertEqual(words(text), Array(repeating: words(Self.sentence), count: turn).flatMap { $0 })
            XCTAssertTrue(micNotice.waitForExistence(timeout: 5), audioEvents)
            let held = NSPredicate { [self] _, _ in
                audioEvents.components(separatedBy: "microphone held 60 s").count - 1 == turn
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: held, object: nil)],
                                          timeout: 5), .completed, audioEvents)
        }
        let events = audioEvents
        XCTContext.runActivity(named: "FOLGEDIKTAT " + events) { _ in }
        XCTAssertTrue(events.contains("reused microphone"), events)
        XCTAssertFalse(events.contains("not held: other audio was playing"), events)
    }

    // MARK: Last

    private func prepareWarmApp() throws -> XCUIApplication {
        // The file must be there before Tell opens its warm session, or it would open the microphone.
        open(set: [Self.full: "true", Self.warm: "fifteenMinutes"])
        try QALab.requireDigitalAudio("keyboard", in: host)
        let tell = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
        tell.launchArguments = []
        tell.launch()
        // The switch is on while the warm session runs.
        let toggle = tell.switches["warm-toggle"].firstMatch
        toggle.qaWait(60, "Tell is ready")
        let on = NSPredicate(format: "value == '1'")
        // Opened cold, Tell sometimes leaves the warm session off (`docs/klickwege-ios.md`, G 47).
        if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: on, object: toggle)], timeout: 5) != .completed {
            toggle.switches.firstMatch.tap()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: on, object: toggle)], timeout: 10),
                       .completed, "The warm session")
        return tell
    }

    /// Require continuous progress, never a pause followed by automatic resumption.
    func test52_WarmDictationKeepsMusicPlaying() throws {
        let tell = try prepareWarmApp()
        defer { tell.terminate() }
        open(["--qa-music", "--qa-progress", "--qa-hold"], set: [Self.full: "true"])
        let music = host.descendants(matching: .any)["qa-music"].firstMatch
        let length = host.descendants(matching: .any)["qa-warm-length"].firstMatch
        let before = length.label
        func checkPlayback() throws -> Int {
            let label = music.label
            let match = try XCTUnwrap(label.wholeMatch(of: #/playing 0 0 played (\d+) lag (\d+)/#), label)
            XCTAssertLessThan(try XCTUnwrap(Int(match.2)), 100, label)
            return try XCTUnwrap(Int(match.1))
        }
        let startPosition = try checkPlayback()
        try begin()
        // The app loops a 20 s file with one sentence. Cover the whole next sentence.
        pause(26)
        XCTAssertGreaterThan(try checkPlayback() - startPosition, 25_900)
        done.qaWait(5, "Fertig").tap()
        finished(within: 60)
        pause(2)
        XCTAssertGreaterThan(try checkPlayback() - startPosition, 27_900)
        XCTAssertNotEqual(length.label, before, "The warm app must have recorded the dictation")
        XCTAssertTrue(words(text).joined(separator: " ").contains("treffen wir uns im studio"))
        XCTContext.runActivity(named: "MUSIK " + music.label + " " + audioEvents) { _ in }
    }

    /// The warm app records while every core is busy: all the seconds it heard are in the file.
    func test47_WarmDictationUnderLoadKeepsItsLength() throws {
        let tell = try prepareWarmApp()
        open(["--qa-load"], set: [Self.full: "true"])
        let length = host.descendants(matching: .any)["qa-warm-length"].firstMatch
        let before = length.label
        start.qaWait(10, "Tell key").tap()
        pause(26)
        done.qaWait(5, "Fertig").tap()
        finished(within: 60)
        pause(2)
        let after = length.label
        XCTAssertNotEqual(after, before, "The warm app recorded it")
        let seconds = after.matches(of: #/(?:heard|wrote) ([\d.]+)/#).compactMap { Double($0.output.1) }
        XCTAssertEqual(seconds.count, 2, after)
        XCTContext.runActivity(named: "LÄNGE \(after)") { _ in }
        XCTAssertGreaterThan(seconds[0], 20)
        XCTAssertEqual(seconds[0], seconds[1], accuracy: 0.005, after)
        XCTAssertTrue(words(text).joined(separator: " ").contains("treffen wir uns im studio"), text)
        tell.terminate()
    }

    /// Dictations the closing keyboard cut short are tried again once it is back and quiet. The
    /// heaviest moment for its memory: the keyboard comes up, a try runs, and someone dictates.
    func test48_ANewDictationGetsThroughWhileLeftRecordingsAreTried() throws {
        let heavy = [Self.full: "true"]
        for wait in [2.0, 4, 12] {
            open(["--qa-hold", "--qa-audio-level", "-26"], set: heavy)
            try begin()
            pause(9)
            host.terminate()
            open(["--qa-hold", "--qa-audio-level", "-26"], set: heavy)
            pause(wait)
            try begin()
            pause(7)
            done.qaWait(3, "Fertig: the new dictation records").tap()
            finished()
            XCTAssertTrue(words(text).joined(separator: " ").contains("treffen wir uns im studio"), "\(wait) s: \(text)")
        }
    }

    // MARK: Helpers

    private var text: String {
        let value = note.value as? String ?? ""
        return value == note.placeholderValue ? "" : value
    }

    private func button(_ format: String) -> XCUIElement {
        host.buttons.matching(NSPredicate(format: format)).firstMatch
    }

    private func open(_ arguments: [String] = [], set settings: [String: String] = [:]) {
        host.terminate()
        // Test 45 left the old switch on for the music test.
        let options = [Self.preview: "false", Self.typesLive: "false"].merging(settings) { _, choice in choice }
        host.launchArguments = ["--qa-note"] + arguments + options.flatMap { ["--qa-set", "\($0.key)=\($0.value)"] }
        host.launch()
        note.qaWait(10, "The note")
        switchToTell()
        start.qaWait(2, Self.keyboardMissing)
    }

    /// Another keyboard comes first until Tell was picked once.
    private func switchToTell() {
        let next = button("label IN {'Nächste Tastatur', 'Next keyboard', 'Emoji-Symbole'}")
        for _ in 0..<4 where !start.waitForExistence(timeout: 5) && next.exists { next.tap() }
    }

    private func begin() throws {
        try QALab.requireDigitalAudio("keyboard", in: host)
        start.tap()
    }

    private func dictate(at level: Int) throws {
        open(["--qa-hold", "--qa-audio-level", "\(level)"], set: [Self.full: "true"])
        try begin()
        pause(7)
        done.qaWait(3, "Fertig").tap()
    }

    private func says(_ sentence: String, at level: Int) throws {
        try dictate(at: level)
        let heard = NSPredicate { [self] _, _ in !text.isEmpty || tooQuiet.exists }
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: heard, object: nil)], timeout: 30)
        XCTAssertFalse(tooQuiet.exists, "\(level) dB is not too quiet")
        pause(1)
        XCTContext.runActivity(named: "PEGEL \(level) dB: «\(text)»") { _ in }
        XCTAssertEqual(words(text), words(sentence), "\(level) dB")
    }

    private func finished(within seconds: TimeInterval = 30) {
        let idle = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in !done.exists && start.exists && !text.isEmpty }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [idle], timeout: seconds), .completed, "The text goes in: «\(text)»")
    }

    /// Whether the keyboard really records, from its own log since the note opened.
    private func captureStarts(within seconds: TimeInterval) -> Bool {
        let started = NSPredicate { [self] _, _ in
            let events = audioEvents
            return events.contains("web capture started in") || events.contains("warm start: recorder running")
        }
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: started, object: nil)], timeout: seconds) == .completed
    }

    /// The exact sentence, and still only once a moment later. Not by Fertig: the bar keeps it in the tree.
    private func insertedOnce(_ name: String = "") {
        let some = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in !text.isEmpty }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [some], timeout: 30), .completed, "\(name) The text goes in. \(audioEvents)")
        pause(3)
        XCTAssertEqual(words(text), words(Self.sentence), name)
    }

    /// "neun", "9" and "9 Uhr" are the same words said.
    private func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0 != "uhr" && $0 != "00" }.map { $0 == "9" ? "neun" : $0 }
    }

    private func pause(_ seconds: TimeInterval) {
        let never = expectation(description: "pause")
        never.isInverted = true
        wait(for: [never], timeout: seconds)
    }
}
