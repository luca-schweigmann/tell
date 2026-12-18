import Foundation
import XCTest
@testable import Tell

/// Build 44: „Tell kennenlernen“ in History, its four stations, and the empty states' copy.
@MainActor
final class TellIntroChecklistTests: XCTestCase {
    func testStartsAtZeroOfFourAndCountsEachStationOnce() throws {
        let checklist = TellIntroChecklist(defaults: try makeDefaults())
        XCTAssertEqual(checklist.total, 4)
        XCTAssertEqual(checklist.completedCount, 0)
        XCTAssertTrue(checklist.isVisible)
        XCTAssertTrue(checklist.complete(.words))
        XCTAssertFalse(checklist.complete(.words), "a second tap ticks nothing new")
        XCTAssertTrue(checklist.isDone(.words))
        XCTAssertFalse(checklist.isDone(.meetings))
        XCTAssertEqual(checklist.completedCount, 1)
    }

    func testAllFourStationsCompleteAndHideTheCard() throws {
        let checklist = TellIntroChecklist(defaults: try makeDefaults())
        for station in TellIntroStation.allCases { checklist.complete(station) }
        XCTAssertTrue(checklist.isComplete)
        XCTAssertFalse(checklist.isVisible)
    }

    func testCloseHidesAndSettingsBringsItBackFresh() throws {
        let defaults = try makeDefaults()
        let checklist = TellIntroChecklist(defaults: defaults)
        checklist.complete(.meetings)
        checklist.dismiss()
        XCTAssertFalse(checklist.isVisible)
        XCTAssertFalse(TellIntroChecklist(defaults: defaults).isVisible, "closing survives a relaunch")
        checklist.reopen()
        XCTAssertTrue(checklist.isVisible)
        XCTAssertEqual(checklist.completedCount, 0)
    }

    func testProgressPersistsAcrossLaunches() throws {
        let defaults = try makeDefaults()
        let first = TellIntroChecklist(defaults: defaults)
        first.complete(.style)
        first.complete(.devices)
        let relaunched = TellIntroChecklist(defaults: defaults)
        XCTAssertEqual(relaunched.completedCount, 2)
        XCTAssertTrue(relaunched.isDone(.style))
        XCTAssertTrue(relaunched.isDone(.devices))
        XCTAssertTrue(relaunched.isVisible)
    }

    func testEveryStationHasItsOwnCopyAndIcon() {
        let stations = TellIntroStation.allCases
        XCTAssertEqual(Set(stations.map(\.titleKey)).count, stations.count)
        XCTAssertEqual(Set(stations.map(\.detailKey)).count, stations.count)
        XCTAssertTrue(stations.allSatisfy { !$0.icon.isEmpty })
    }

    func testReadyNowOffSaysWhatTheSwitchIsFor() {
        let dictation = DictationController.shared
        guard !dictation.keyboardSessionEnabled else { return }
        let line = InstantStartStatus.verlaufLine(dictation)
        XCTAssertNotEqual(line, String(localized: "Off"), "History never shows a bare „Aus“")
        XCTAssertEqual(line, String(localized: String.LocalizationValue(TellIntroCopy.readyNowOffKey)))
        // Settings keeps its short line beside the label.
        XCTAssertEqual(InstantStartStatus.line(dictation), String(localized: "Off"))
    }

    func testIntroAndEmptyStateCopyIsBilingualWithoutDashes() throws {
        let appBundle = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(Set(TellIntroCopy.allLocalizationKeys), Set(TellIntroCopy.expectedGermanCopy.keys))
        for key in TellIntroCopy.allLocalizationKeys {
            let german = de.localizedString(forKey: key, value: "__MISSING__", table: nil)
            let english = en.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertEqual(german, TellIntroCopy.expectedGermanCopy[key], key)
            XCTAssertNotEqual(english, "__MISSING__", key)
            XCTAssertFalse(german.isEmpty || english.isEmpty, key)
            for text in [german, english] {
                XCTAssertFalse(text.contains("—") || text.contains("–"), "no dashes: \(text)")
            }
        }
        XCTAssertTrue(TellIntroCopy.allLocalizationKeys.contains(TellIntroCopy.wordsEmptyActionKey))
        XCTAssertTrue(TellIntroCopy.allLocalizationKeys.contains(TellIntroCopy.meetingsIntroTitleKey))
    }
}
