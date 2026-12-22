import EventKit
import Foundation
import Observation
import TellMeetings

/// A calendar event the user can take over as title and participants of the next meeting.
nonisolated struct TellMeetingPrefill: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let people: [String]
    var attendees: [Attendee] = []
    var recurringSeriesId: String?
    let start: Date
    let end: Date

    init(id: String, title: String?, people: [String?] = [], start: Date, end: Date) {
        self.id = id
        let cleaned = Self.clean(title)
        self.title = cleaned.isEmpty ? "Termin" : cleaned
        // Keep the compact people list display-only. The structured attendees retain the address.
        self.people = people.map(Self.clean).filter { !$0.isEmpty && !$0.contains("@") }
        self.attendees = self.people.map { Attendee(name: $0) }
        self.start = start
        self.end = end
    }

    private static func clean(_ text: String?) -> String {
        (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Reads the current or next event from the iPhone's calendar (`D-019` E4), only after the user asked for it.
/// It has no reference to the recorder: a calendar event can never start a recording (§ 201 StGB).
@MainActor
@Observable
final class TellCalendarMonitor {
    enum Access { case undecided, granted, denied }

    /// How early an upcoming event is offered.
    nonisolated static let leadTime: TimeInterval = 15 * 60

    private(set) var access: Access
    private(set) var suggestion: TellMeetingPrefill?

    @ObservationIgnored private lazy var store = EKEventStore()
    @ObservationIgnored private let readAccess: () -> Access

    init(readAccess: (() -> Access)? = nil) {
        self.readAccess = readAccess ?? { Self.systemAccess() }
        access = self.readAccess()
    }

    /// Shows the system dialog. Only ever called from the user's tap.
    func requestAccess() async {
        guard access == .undecided else { return }
        _ = try? await store.requestFullAccessToEvents()
        refresh()
    }

    /// Only granted access has events that move with the clock. Otherwise one read per return is enough.
    var polls: Bool { access == .granted }

    func refresh(now: Date = Date()) {
        access = readAccess()
        guard access == .granted else {
            suggestion = nil
            return
        }
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(Self.leadTime), calendars: nil)
        suggestion = Self.suggestion(from: store.events(matching: predicate).compactMap(Self.prefill), now: now)
    }

    /// The running or upcoming event whose start is closest to now.
    nonisolated static func suggestion(from events: [TellMeetingPrefill], now: Date) -> TellMeetingPrefill? {
        events
            .filter { $0.end > now && $0.start <= now.addingTimeInterval(leadTime) }
            .min { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }
    }

    private static func prefill(_ event: EKEvent) -> TellMeetingPrefill? {
        let attendees = event.attendees ?? []
        let declined = attendees.contains { $0.isCurrentUser && $0.participantStatus == .declined }
        guard !event.isAllDay, event.status != .canceled, !declined else { return nil }
        var result = TellMeetingPrefill(
            // Occurrences of a repeating event share the identifier.
            id: "\(event.calendarItemIdentifier)@\(Int(event.startDate.timeIntervalSince1970))",
            title: event.title,
            people: attendees.filter { !$0.isCurrentUser }.map(\.name),
            start: event.startDate,
            end: event.endDate
        )
        result.attendees = attendees.filter { !$0.isCurrentUser }.compactMap {
            Attendee.calendar(name: $0.name, url: $0.url)
        }
        result.recurringSeriesId = event.hasRecurrenceRules || event.isDetached ? event.calendarItemIdentifier : nil
        return result
    }

    private static func systemAccess() -> Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .notDetermined: .undecided
        default: .denied
        }
    }
}
