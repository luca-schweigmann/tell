import Foundation
import TellCore
import TellMeetings
import Testing
@testable import SuperWispr

/// TELL_COMPUTE_BENCH=1 swift test --package-path app --filter ComputeBenchmarks
/// Keine Zeitgrenzen in CI. Die Eingaben werden vor dem ersten Aufruf angelegt.
struct ComputeBenchmarks {
    /// Für den Footprint einzeln starten. Der Aufbau hält nur eine Zeile im Speicher.
    @Test func lastOfLongDictations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let text = String(repeating: "heute testen wir Wörter und Zahlen. ", count: 400)
        let entry = DictationStore.Entry(ts: 1, raw: text, text: text, status: "pending")
        var line = try JSONEncoder().encode(entry)
        line.append(10)
        try line.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        for _ in 1..<DictationStore.cap { try file.write(contentsOf: line) }
        #expect(DictationStore(url: url).last() == entry)
    }

    @Test @MainActor func synthetic() throws {
        let measure = ProcessInfo.processInfo.environment["TELL_COMPUTE_BENCH"] == "1"
        func median(_ name: String, expected: Int, _ run: () -> Int) {
            #expect(run() == expected)
            guard measure else { return }
            var times = [Double]()
            var cpu = [Double]()
            for _ in 0..<11 {
                let start = DispatchTime.now().uptimeNanoseconds
                let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let result = run()
                cpu.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                #expect(result == expected)
            }
            print("BENCH \(name) \(times.sorted()[5]) ms, CPU \(cpu.sorted()[5]) ms, result \(expected)")
        }

        let meetings = (0..<(measure ? 500 : 25)).map { i in
            var meeting = SyntheticMeeting.make(start: Date(timeIntervalSince1970: Double(i)))
            meeting.id = "test-\(i)"
            return meeting
        }
        for term in ["Budget", "Fehlanzeige"] {
            median("Meeting \(term)", expected: term == "Budget" ? 40 : 0) {
                MeetingSearch.search(term, in: meetings, includeProtected: true, limit: 40).hits.count
            }
        }

        let state = AppState()
        state.localGlossary = LocalGlossaryData(terms: (0..<LocalGlossaryStore.maxTerms).map { "Übung \($0)" })
        median("Wörter neu sortieren", expected: LocalGlossaryStore.maxTerms) {
            WordList.entries(state.localGlossary).count
        }
        median("Wörter mit IDs", expected: state.localGlossary.terms.reduce(0) { $0 + $1.count }) {
            state.wordEntries.map(\.id).reduce(0) { $0 + $1.utf8.count }
        }

        let text = String(repeating: "heute testen wir Wörter und Zahlen. ", count: 40)
        let items = (0..<400).map { i in
            HistoryItem(id: i, ts: Double(i * 3600), app: nil, mode: nil, raw: text, text: text)
        }
        median("Verlauf Text", expected: items.count * (text.utf8.count - 1)) { items.reduce(0) { $0 + $1.displayText.utf8.count } }
        let days = Set(items.compactMap(\.ts).map { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0)) }).count
        median("Verlauf Tage", expected: days) { HistoryDay.group(items).count }
        median("Verlauf Wörter zählen", expected: 400 * 40 * 6) {
            items.map(EarnedInvitation.Sample.init).reduce(0) { $0 + $1.words }
        }
        let usage = items.map(EarnedInvitation.Sample.init)
        median("Verlauf Minuten", expected: EarnedInvitation.savedMinutes(words: 400 * 40 * 6)) {
            EarnedInvitation.evaluate(items: usage, firstUse: 1, dismissed: false)?.minutes ?? 0
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DictationStore(url: url)
        var data = Data()
        for i in 0..<DictationStore.cap {
            let entry = DictationStore.Entry(ts: Double(i), raw: text, text: text, status: "pending")
            data.append(try JSONEncoder().encode(entry))
            data.append(10)
        }
        try data.write(to: url)
        median("Letztes Diktat", expected: DictationStore.cap - 1) { Int(store.last()?.ts ?? -1) }
        median("Alle Diktate", expected: DictationStore.cap) { store.all().count }
        if measure, TellHome.url.lastPathComponent.hasPrefix("tell-isoliert-") {
            let backup = DictationStore.shared.url
            try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: backup, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: backup) }
            let db = DictationHistory(url: backup.deletingLastPathComponent().appendingPathComponent("bench.db"))
            for i in 0..<400 {
                _ = try #require(db.record(app: nil, mode: nil, raw: text, text: text,
                                       sttMs: nil, polishMs: nil, ts: Double(i), recording: "test-\(i).wav"))
            }
            let rows = db.search(limit: 400)
            median("Verlauf Audio", expected: 400) { HistoryItem.linked(rows).count }
        }
        let short = DictationStore.Entry(ts: 200, raw: "kurzer test", text: "Kurzer Test.", status: "pending")
        median("Sichern vor Einfügen", expected: short.text.utf8.count) {
            store.append(short)
            return short.text.utf8.count
        }
        #expect(store.last() == short)
    }
}
