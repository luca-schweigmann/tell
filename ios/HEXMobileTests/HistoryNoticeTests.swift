import Foundation
import XCTest
@testable import Tell

@MainActor
final class HistoryNoticeTests: XCTestCase {
    private let draft = KeyboardHeldDictation(id: "test", text: "Test", heard: nil, document: nil, finishedAt: 100)

    private func notice(recoveries: Int = 0, held: KeyboardHeldDictation? = nil, partial: String? = nil,
                        failure: String? = nil, missing: Bool = false, paste: Bool = false,
                        download: Bool = false, language: String? = nil, warm: Bool = false) -> HistoryNotice? {
        HistoryNotice.first(recoveries: recoveries, held: held, partial: partial, failure: failure,
                            missingKeyboard: missing, needsPaste: paste, downloading: download,
                            language: language, warmHint: warm)
    }

    func testRecoveryWinsEvenWhenEveryOtherNoticeIsPresent() {
        XCTAssertEqual(notice(recoveries: 2, held: draft, partial: "partial", failure: "error", missing: true,
                              paste: true, download: true, language: "language", warm: true), .recovery(2))
    }

    func testUninsertedAndPartialRecordingsComeBeforeSetupAndFailures() {
        XCTAssertEqual(notice(held: draft, partial: "partial", failure: "error", missing: true), .uninserted(draft))
        XCTAssertEqual(notice(partial: "partial", failure: "error", paste: true), .message("partial"))
    }

    func testFailureAndKeyboardRepairTakeTurns() {
        XCTAssertEqual(notice(failure: "error", missing: true), .failure("error"))
        XCTAssertEqual(notice(missing: true, paste: true), .missingKeyboard)
        XCTAssertEqual(notice(paste: true, download: true), .allowPaste)
    }

    func testHintsGiveWayToDownloadsAndLeaveNoEmptySection() {
        XCTAssertEqual(notice(download: true, language: "language", warm: true), .download)
        XCTAssertEqual(notice(language: "language", warm: true), .message("language"))
        XCTAssertEqual(notice(warm: true), .warmHint)
        XCTAssertNil(notice())
    }

    func testViewingADraftDoesNotConsumeItOrReviveADeliveredResult() throws {
        let bridge = KeyboardBridge(defaults: try makeDefaults())
        bridge.heldDictation = draft
        XCTAssertEqual(HistoryNotice.uninserted(in: bridge, at: 101), draft)
        XCTAssertEqual(bridge.heldDictation, draft)
        XCTAssertFalse(bridge.hasDelivered(draft.id))
        bridge.lastInsertedResultID = draft.id
        XCTAssertNil(HistoryNotice.uninserted(in: bridge, at: 101))
        XCTAssertEqual(bridge.heldDictation, draft)
    }

    func testLegacyOffersExpireButOpenRecordingsRemainVisible() throws {
        let bridge = KeyboardBridge(defaults: try makeDefaults())
        bridge.heldDictation = draft
        let expiry = draft.finishedAt + KeyboardHeldDictation.offerWindow
        XCTAssertNil(HistoryNotice.uninserted(in: bridge, at: expiry))
        var open = draft
        open.recordingID = "recording"
        bridge.heldDictation = open
        XCTAssertEqual(HistoryNotice.uninserted(in: bridge, at: expiry + 3600), open)
    }

    func testWordsAndRecoveryCopyIsBilingual() throws {
        let appBundle = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let expected = [
            "Names, terms and abbreviations: Tell writes them right from now on.": "Namen, Fachbegriffe und Kürzel: Tell schreibt sie künftig direkt richtig.",
            "You can also tap a word in History at any time.": "Du kannst auch jederzeit im Verlauf auf ein Wort tippen.",
            "Add your first word": "Erstes Wort hinzufügen",
            "Dictation not inserted": "Diktat nicht eingefügt",
            "Instant start": "Sofortstart",
        ]
        for (key, value) in expected {
            XCTAssertEqual(de.localizedString(forKey: key, value: "__MISSING__", table: nil), value)
            XCTAssertEqual(en.localizedString(forKey: key, value: "__MISSING__", table: nil), key)
        }
    }
}
