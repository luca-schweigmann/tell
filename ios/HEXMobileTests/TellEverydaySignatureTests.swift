import Foundation
import XCTest
@testable import Tell

/// Paket D: the signature in everyday screens and the small fixes around it.
@MainActor
final class TellEverydaySignatureTests: XCTestCase {
    func testLongUntouchedTakeDrawsFewerFrames() {
        let live = TellVoiceSilk.frameInterval(live: true, calm: false)
        let calm = TellVoiceSilk.frameInterval(live: true, calm: true)
        let resting = TellVoiceSilk.frameInterval(live: false, calm: false)
        XCTAssertEqual(1 / live, 60, accuracy: 0.001)
        XCTAssertEqual(1 / calm, 20, accuracy: 0.001)
        XCTAssertEqual(1 / resting, 15, accuracy: 0.001)
        XCTAssertEqual(TellVoiceSilk.frameInterval(live: false, calm: true), resting)
        XCTAssertLessThanOrEqual(TellVoiceSilk.calmAfter, .seconds(10))
    }

    func testRibbonReleaseStaysUnderHalfASecond() {
        XCTAssertLessThan(TellVoiceRibbon.draw + TellVoiceRibbon.flight, .milliseconds(500))
    }

    func testSettingsHomeOpensTheFirstSettingsPage() {
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-home"), [])
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-start"), [])
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-start-changed"), [])
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-help-end"), [.help])
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-languages"), [.languages])
        XCTAssertEqual(SettingsSnapshotFixture.path(for: "settings-advanced-confirm"), [.advanced(atTranslation: false)])
        XCTAssertNil(SettingsSnapshotFixture.path(for: "recording"))
        XCTAssertNil(SettingsSnapshotFixture.path(for: nil))
    }

    func testCalendarPollsOnlyWithAccess() {
        for (access, polls) in [(TellCalendarMonitor.Access.granted, true), (.denied, false), (.undecided, false)] {
            let monitor = TellCalendarMonitor(readAccess: { access })
            XCTAssertEqual(monitor.polls, polls, "\(access)")
        }
    }

    /// Why the Meetings day headers need no minute timer: the title only depends on the day.
    func testMeetingDayTitleOnlyChangesWithTheDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Zurich"))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 0, minute: 0, second: 1)))
        let night = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 23, minute: 59, second: 59)))
        for offset in -9...2 {
            let day = try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: morning)))
            XCTAssertEqual(TellDayGroup<TellMeeting>.dayTitle(day, now: morning, calendar: calendar),
                           TellDayGroup<TellMeeting>.dayTitle(day, now: night, calendar: calendar))
        }
        let next = night.addingTimeInterval(2)
        XCTAssertNotEqual(TellDayGroup<TellMeeting>.dayTitle(calendar.startOfDay(for: morning), now: night, calendar: calendar),
                          TellDayGroup<TellMeeting>.dayTitle(calendar.startOfDay(for: morning), now: next, calendar: calendar))
    }

    func testInstantStartLineNeverSaysPausedBesideASwitch() {
        let dictation = DictationController.shared
        guard !dictation.keyboardSessionEnabled else { return }
        XCTAssertEqual(InstantStartStatus.line(dictation), String(localized: "Off"))
    }
}
