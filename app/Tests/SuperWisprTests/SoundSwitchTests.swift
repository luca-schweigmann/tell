import TellCore
import XCTest
@testable import SuperWispr

/// „Bestätigungstöne“: an klingt, aus schweigt, auch nach dem Neustart. Der Mithörer sitzt vor der Engine, es klingt nie etwas.
@MainActor
final class SoundSwitchTests: XCTestCase {
    func testSwitchReallyMutesAndPicksTheme() throws {
        let name = "test.sounds.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: suite)
        let sounds = TellSounds()
        sounds.live = true
        var heard: [String] = []
        sounds.listener = { heard.append("\($0) \($1)") }

        sounds.play(.recordStart, settings: settings)
        settings.soundTheme = .timber
        sounds.preview(.timber, settings: settings)
        sounds.play(.recordStop, settings: settings)
        XCTAssertEqual(heard, ["recordStart \(SoundTheme.studio.engineTheme)", "recordStart \(SoundTheme.timber.engineTheme)",
                               "recordStop \(SoundTheme.timber.engineTheme)"])

        settings.soundEffects = false
        let restarted = Settings(defaults: suite)
        for s in [settings, restarted] {
            sounds.play(.recordStart, settings: s)
            sounds.play(.pasteTick, settings: s)
            sounds.preview(.ceramic, settings: s)
        }
        XCTAssertEqual(heard.count, 3, "Aus heißt still, auch nach dem Neustart")

        restarted.soundEffects = true
        sounds.play(.pasteTick, settings: restarted)
        XCTAssertEqual(heard.last, "pasteTick \(SoundTheme.timber.engineTheme)")
    }
}
