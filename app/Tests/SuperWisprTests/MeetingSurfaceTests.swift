import SwiftUI
import TellCore
import TellMeetings
import XCTest
@testable import SuperWispr

@MainActor
final class MeetingSurfaceTests: XCTestCase {
    func testLongNoticeGetsTheHeightItsTextNeeds() {
        func height(_ text: String) -> CGFloat {
            NSHostingView(rootView: MeetingNoticeLine(icon: "mic.slash", text: text, action: "Mikrofon wählen")
                .frame(width: 344).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        XCTAssertEqual(height("Kein Ton"), 30)
        let long = "Sprachmodell lädt. Tell puffert beim Start bis zu zwei Minuten lokal."
        XCTAssertGreaterThan(height(long), 44, "mehrzeiliger Hinweis ragt in die nächste Zeile")
    }

    func testOnlyScrollingUpStopsFollowingTheTranscript() {
        func position(_ y: CGFloat, height: CGFloat = 400, content: CGFloat = 2_000) -> MeetingTranscriptView.Tail.Position? {
            .init(viewport: CGRect(x: 0, y: y, width: 300, height: height), content: CGSize(width: 300, height: content))
        }
        let tail = MeetingTranscriptView.Tail()
        tail.moved(to: position(1_600))
        for missing in [.init(viewport: nil, content: CGSize(width: 300, height: 2_000)), position(0, height: 0), position(0, content: 0)] {
            tail.moved(to: missing)
            XCTAssertTrue(tail.following)
        }
        tail.moved(to: position(1_600, content: 2_300))
        XCTAssertTrue(tail.following, "neuer Text unter der Ansicht")
        tail.moved(to: position(1_200, content: 2_300))
        XCTAssertFalse(tail.following, "selbst hochgescrollt")
        tail.moved(to: nil)
        XCTAssertFalse(tail.following, "eine fehlende Messung holt auch niemanden ans Ende zurück")
        tail.moved(to: position(1_900, content: 2_300))
        XCTAssertTrue(tail.following)
    }

    func testGrowingLastParagraphMovesTheEnd() {
        func end(_ last: String) -> MeetingTranscriptView.End {
            let speaker = SpeakerAttribution(speakerId: "me", label: "", status: .unknown, evidence: "")
            let segments = ["Ein erfundener erster Satz.", last].enumerated().map { i, text in
                TranscriptSegment(id: "s\(i)", source: .microphone, attribution: speaker, t0: Double(i * 4), t1: Double(i * 4 + 3), text: text)
            }
            return .init(MeetingTranscriptView.items(MeetingTranscriptGroups.make(segments, markers: []), markers: []))
        }
        XCTAssertEqual(end("Der zweite").count, 1, "beide Sätze stehen im selben Absatz")
        XCTAssertEqual(end("Der zweite"), end("Der zweite"))
        XCTAssertNotEqual(end("Der zweite"), end("Der zweite Satz wächst"))
    }
}
