import EventKit
import Foundation
import TellMeetings

/// Lokaler Kalender (D-019 E4): eine Minute vor einem Termin ein sanfter Hinweis mit Titel und Teilnehmern. Liest nur
/// über EventKit auf diesem Mac (Titel, Zeit, Teilnehmernamen); nichts verlässt das Gerät.
/// Harte Regeln: startet nie eine Aufnahme (§ 201 StGB, nur `MeetingsController.observe(events:)`), und fragt nie
/// ungebeten. Der Systemdialog kommt erst nach dem Klick auf „Termine vorschlagen“; ohne Freigabe läuft nichts, auch
/// nicht im Selftest.
@MainActor
final class LocalCalendarMonitor: ObservableObject {
    enum Access: Equatable { case undecided, granted, denied }

    @Published private(set) var access: Access
    private let meetings: MeetingsController
    private var store: EKEventStore?
    private var timer: Timer?
    /// Abfragetakt: der Hinweis erscheint 40 bis 60 s vor Beginn
    static let interval: TimeInterval = 20

    init(meetings: MeetingsController) {
        self.meetings = meetings
        access = Self.currentAccess()
    }

    static func currentAccess() -> Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .notDetermined: .undecided
        default: .denied
        }
    }

    /// App-Start: nur mit bestehender Freigabe
    func start() {
        guard access == .granted, timer == nil else { return }
        store = store ?? EKEventStore()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    /// Nach dem Klick auf „Termine vorschlagen“: einmal fragen, bei Zustimmung beobachten
    func requestAccess() async {
        guard access == .undecided else { return }
        let s = EKEventStore()
        let granted = (try? await s.requestFullAccessToEvents()) ?? false
        access = granted ? .granted : .denied
        guard granted else { return }
        store = s
        start()
    }

    private func poll() {
        guard let store else { return }
        let now = Date()
        let window = store.predicateForEvents(withStart: now.addingTimeInterval(-CalendarDetectionPolicy.grace),
                                              end: now.addingTimeInterval(CalendarDetectionPolicy.leadTime + Self.interval), calendars: nil)
        meetings.observe(events: store.events(matching: window).map(Self.candidate))
    }

    /// Termin → Kandidat. ID je Vorkommen (wiederkehrende Termine teilen sich die Termin-ID), Teilnehmer ohne mich.
    static func candidate(_ e: EKEvent) -> CalendarEventCandidate {
        let id = (e.eventIdentifier ?? e.calendarItemIdentifier) + "@\(Int(e.startDate.timeIntervalSince1970))"
        let names = (e.attendees ?? []).filter { !$0.isCurrentUser }.compactMap { p -> String? in
            if let n = p.name?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
            let mail = p.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            return mail.isEmpty ? nil : mail
        }
        let title = e.title?.trimmingCharacters(in: .whitespaces) ?? ""
        return CalendarEventCandidate(id: id, title: title.isEmpty ? "Termin" : title, start: e.startDate, isAllDay: e.isAllDay, attendees: names)
    }
}
