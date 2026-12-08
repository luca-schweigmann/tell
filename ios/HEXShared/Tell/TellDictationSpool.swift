import Foundation

/// One dictated text item in Tell's chronological Verlauf (from the keyboard spool, the iOS app,
/// or synced from the Mac via `TellSync`).
nonisolated struct TellHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case keyboard
        case app
        case mac

        var label: String {
            switch self {
            case .keyboard: "Tastatur"
            case .app: "iPhone"
            case .mac: "Mac"
            }
        }

        var icon: String {
            switch self {
            case .keyboard: "keyboard"
            case .app: "waveform"
            case .mac: "laptopcomputer"
            }
        }
    }

    var id: String
    var text: String
    var createdAt: Date
    var source: Source
    var language: String?
    var durationSeconds: Double?

    init(
        id: String = UUID().uuidString,
        text: String,
        createdAt: Date = Date(),
        source: Source,
        language: String? = nil,
        durationSeconds: Double? = nil
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.source = source
        self.language = language
        self.durationSeconds = durationSeconds
    }
}

/// Lightweight file-per-dictation App Group spool (`D-017` S4).
///
/// The keyboard extension NEVER opens SQLite (preventing `0xdead10cc` termination on suspend).
/// Instead it writes one tiny atomic JSON file into `<AppGroup>/dictation-spool/`, and the main
/// `TellIOS` app drains those files into its Verlauf store on launch and foreground return.
nonisolated struct TellDictationSpool: Sendable {
    static let shared = TellDictationSpool()

    let directory: URL

    init(container: URL = TellAppGroup.containerURL) {
        self.directory = container.appendingPathComponent("dictation-spool", isDirectory: true)
    }

    /// Writes a single dictation entry atomically without file locks or SQLite.
    @discardableResult
    func enqueue(_ entry: TellHistoryEntry) -> Bool {
        let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var clean = entry
        clean.text = trimmed
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let safeID = clean.id.replacingOccurrences(of: "/", with: "_")
            let fileURL = directory.appendingPathComponent("\(safeID).json")
            let data = try JSONEncoder.tell.encode(clean)
            try data.write(to: fileURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    /// What the spool holds, read without removing anything: its entries newest-first, and
    /// the files they were read from, for `acknowledge` once the entries are stored. A file
    /// that can't be read or decoded (locked by data protection, an I/O error, a torn write) is
    /// in neither: it stays where it is for the next read, and nothing ever deletes it unread.
    struct Pending: Sendable {
        var entries: [TellHistoryEntry]
        var files: [URL]
        /// Files left in place because they couldn't be read or decoded this time.
        var unreadable: [URL] = []
    }

    /// Reads every spooled entry and leaves the files in place: they go only through
    /// `acknowledge`, after the reader has stored the entries, so a failed save loses nothing.
    func peekPending() -> Pending {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return Pending(entries: [], files: [])
        }

        var entries: [TellHistoryEntry] = []
        var files: [URL] = []
        var unreadable: [URL] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let entry = try? JSONDecoder.tell.decode(TellHistoryEntry.self, from: data) else {
                unreadable.append(url)
                continue
            }
            // Read and decoded: safe to acknowledge once stored. One with no words holds nothing.
            files.append(url)
            if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entries.append(entry)
            }
        }
        return Pending(entries: entries.sorted { $0.createdAt > $1.createdAt }, files: files, unreadable: unreadable)
    }

    /// Removes spool files whose entries are now stored elsewhere.
    func acknowledge(_ files: [URL]) {
        for url in files {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Reads all spooled entries, removes their files, and returns them newest-first. Only
    /// for a caller with nowhere to lose them; Verlauf uses `peekPending` and `acknowledge`.
    func drain() -> [TellHistoryEntry] {
        let pending = peekPending()
        acknowledge(pending.files)
        return pending.entries
    }

    /// Non-destructive count of currently pending spool files (for diagnostics/tests).
    func pendingCount() -> Int {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { $0.pathExtension == "json" }.count
    }
}

/// Items grouped by calendar day, newest day first: "Heute", "Gestern", "Morgen", or German date.
nonisolated struct TellDayGroup<Item: Identifiable>: Identifiable {
    let day: Date
    let title: String
    let items: [Item]
    var id: Date { day }

    static func make(
        _ items: [Item],
        date: (Item) -> Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [TellDayGroup] {
        let byDay = Dictionary(grouping: items) { calendar.startOfDay(for: date($0)) }
        return byDay.keys.sorted(by: >).map { day in
            TellDayGroup(
                day: day,
                title: dayTitle(day, now: now, calendar: calendar),
                items: byDay[day] ?? []
            )
        }
    }

    static func dayTitle(_ day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Heute" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Gestern"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(day, inSameDayAs: tomorrow) {
            return "Morgen"
        }
        return day.formatted(
            .dateTime.weekday(.wide).day().month(.wide).locale(Locale(identifier: "de_DE"))
        )
    }
}
