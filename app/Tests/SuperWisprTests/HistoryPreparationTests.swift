import Foundation
import TellCore
import Testing
@testable import SuperWispr

struct HistoryPreparationTests {
    @Test @MainActor func wordIDsFollowReplacementsAndInPlaceEdits() {
        let state = AppState()
        state.localGlossary = LocalGlossaryData(terms: [" ", "Strasse", "Straße"], aliases: ["weg": "straße"])
        #expect(state.wordEntries.map(\.id) == ["strasse"])
        #expect(state.wordEntries.first?.term == "Straße")
        #expect(state.wordEntries.first?.heard.map(\.heard) == ["weg"])
        state.localGlossary.aliases["neu"] = "Übung"
        #expect(state.wordEntries.map(\.id) == ["strasse", "ubung"])
        #expect(state.wordEntries.last?.isTerm == false)
        state.localGlossary = LocalGlossaryData()
        #expect(state.wordEntries.isEmpty)
    }

    @Test func daysKeepInputOrderAndGroupNonAdjacentRows() {
        let items = [0.0, nil, 86_400, nil, 60].enumerated().map {
            HistoryItem(id: $0.offset, ts: $0.element, app: nil, mode: nil, raw: nil, text: nil)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let days = HistoryDay.group(items, now: Date(timeIntervalSince1970: 86_400), calendar: calendar)
        #expect(days.map(\.title) == ["Gestern", "Früher", "Heute"])
        #expect(days.map { $0.items.map(\.id) } == [[0, 4], [1, 3], [2]])
    }

    @Test func invitationUsesCorrectionsAndReevaluatesTheWeekBoundary() {
        let text = String(repeating: " Wort\t\n🎉\u{a0}", count: 140)
        let item = HistoryItem(id: 1, ts: 10, app: nil, mode: nil, raw: nil, text: "alt", corrected: text)
        let samples = [EarnedInvitation.Sample(item)]
        let now = Date(timeIntervalSince1970: 10 + EarnedInvitation.week)
        #expect(samples[0].words == 280)
        #expect(EarnedInvitation.evaluate(items: samples, firstUse: 1, dismissed: false, now: now)
            == .init(minutes: 5, period: .week))
        #expect(EarnedInvitation.evaluate(items: samples, firstUse: 1, dismissed: false, now: now.addingTimeInterval(1))
            == .init(minutes: 5, period: .total))
        #expect(EarnedInvitation.evaluate(items: samples, firstUse: 1, dismissed: true, now: now) == nil)
    }
}
