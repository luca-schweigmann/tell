import XCTest
@testable import SuperWispr

@MainActor
final class RescueCardTests: XCTestCase {
    private enum Event: CaseIterable {
        case pasteable, copyOnly, privateText, insert, copy, copyFailed, discard, expire, staleDiscard
    }

    // Alle Pfade bis Tiefe drei, einschließlich Ersatz, verspätetem Klick und Rückkehr zur älteren Karte.
    func testCardPaths() throws {
        let suite = "test.rescue.cards.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(settings: Settings(defaults: defaults))
        let history = HistoryItem(id: 1, ts: nil, app: nil, mode: nil, raw: nil, text: "Text 0")
        state.previewHistory = [history]
        let start = Date(timeIntervalSince1970: 4_000_000_000)
        for a in Event.allCases {
            for b in Event.allCases {
                for c in Event.allCases {
                    let path = [a, b, c]
                    let buffer = RescueBuffer()
                    state.bindRescue(buffer)
                    var model: [(id: UUID, text: String, kind: Event)] = []
                    var now = start
                    for (step, event) in path.enumerated() {
                        let top = model.last
                        switch event {
                        case .pasteable, .copyOnly, .privateText:
                            let text = "Text \(step)"
                            buffer.keep(text, isPrivate: event == .privateText,
                                        reason: event == .copyOnly ? .notDelivered : .appSwitched, now: now)
                            let id = try XCTUnwrap(buffer.current(now: now)?.id)
                            model.append((id, text, event))
                        case .insert:
                            if let top {
                                let item = buffer.insertableCard(id: top.id, now: now)
                                if top.kind == .copyOnly { XCTAssertNil(item) }
                                else {
                                    XCTAssertEqual(item?.text, top.text)
                                    XCTAssertEqual(buffer.take(id: top.id, now: now)?.text, top.text)
                                    model.removeLast()
                                }
                            }
                        case .copy, .copyFailed:
                            if let top {
                                let result = buffer.copyCard(id: top.id, now: now) { text, isPrivate in
                                    XCTAssertEqual(text, top.text)
                                    XCTAssertEqual(isPrivate, top.kind == .privateText)
                                    return event == .copy
                                }
                                XCTAssertEqual(result, event == .copy ? .copied(isPrivate: top.kind == .privateText) : .copyFailed)
                                if event == .copy && top.kind != .privateText { model.removeLast() }
                            }
                        case .discard:
                            if let top {
                                state.onRescueDiscard(top.id)
                                state.onRescueDiscard(top.id)
                                model.removeLast()
                            }
                        case .expire:
                            now.addTimeInterval(600)
                            model.removeAll { $0.kind == .privateText }
                            _ = buffer.latest(now: now)
                        case .staleDiscard:
                            if let old = model.dropLast().last { state.onRescueDiscard(old.id) }
                        }
                        XCTAssertEqual(state.rescueItem?.id, model.last?.id, "\(path) step \(step)")
                        XCTAssertEqual(buffer.menuEntries(now: now).map(\.id), model.reversed().map(\.id), "\(path)")
                        XCTAssertEqual(state.previewHistory, [history])
                        if let card = state.rescueItem {
                            XCTAssertEqual(RescueCardInfo(card).canInsert, model.last?.kind != .copyOnly)
                        }
                    }
                }
            }
        }
    }
}
