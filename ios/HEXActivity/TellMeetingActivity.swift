import ActivityKit
import AppIntents
import Foundation
import os

/// Live Activity & Dynamic Island state for Tell iPhone meetings:
/// - `.warmReady`: legacy case kept for Codable compatibility; Build 20 never starts a meeting
///   activity for the warm session (Warm-Ready lives in `HexDictationLiveActivity`).
/// - `.recording`: active meeting capture with live duration timer, optional `"+60s"` pre-roll badge,
///   marker count, and interactive **Marker** / **Pause** / **Stopp** controls.
/// - `.interrupted`: paused cleanly by phone call / Siri with flushed spool chunks.
/// - `.paused`: paused by the user; the timer stands still at the recorded time.
/// - `.saving` / `.saved`: brief completion feedback before dismissing. `.saved` only after the
///   meeting is durably committed (Build 21 P0 #4).
/// - `.unsaved`: the meeting entry could not be written; its audio stays on the iPhone and Tell
///   rescues it on the next launch.
nonisolated struct TellMeetingActivityAttributes: ActivityAttributes {
    nonisolated enum Stage: String, Codable, Hashable, Sendable {
        case warmReady
        case recording
        case interrupted
        case paused
        case saving
        case saved
        case unsaved
    }

    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var stage: Stage
        /// Where the timer counts from: the start, moved forward by every pause.
        var startedAt: Date
        /// Only while paused: the timer stands still here.
        var pausedAt: Date?
        var warmExpiresAt: Date?
        var includedPreRollSeconds: Int
        var markerCount: Int
        var isLocalOnly: Bool
        var localLabel: String?
        var statusText: String

        /// Never display arbitrary payload text on the Lock Screen.
        var signal: String? {
            guard stage == .recording else { return nil }
            switch statusText {
            case "Kein Ton", "Sehr leise": return statusText
            default: return nil
            }
        }

        var title: String {
            switch stage {
            case .warmReady: "Tell bereit"
            case .recording: signal ?? "Aufnahme läuft"
            case .interrupted: "Aufnahme unterbrochen"
            case .paused: "Pausiert"
            case .saving: "Wird gesichert"
            case .unsaved: "Noch nicht gesichert"
            case .saved: "Meeting gesichert"
            }
        }
    }

    var meetingID: String

    /// The stage the Live Activity shows. Staleness never turns a running or interrupted meeting into
    /// "Meeting gesichert": only a `.saved` state says that (Build 21).
    static func displayStage(of state: ContentState, isStale: Bool) -> Stage {
        state.stage
    }

    /// The one line the Lock Screen and the Dynamic Island show (Oracle #5 P0.7). It names the
    /// privacy mode, never a local customer label: those stay inside the open app.
    static func headline(of state: ContentState, isStale: Bool = false) -> String {
        switch displayStage(of: state, isStale: isStale) {
        case .warmReady: "Tell · Bereit"
        case .recording: state.isLocalOnly ? "Aufnahme läuft · Nur auf diesem iPhone" : "Aufnahme läuft · Standard"
        case .interrupted: "Aufnahme unterbrochen · Fortsetzen"
        case .paused: state.isLocalOnly ? "Pausiert · Nur auf diesem iPhone" : "Pausiert · Standard"
        case .saving, .unsaved: state.statusText
        case .saved: "Meeting gesichert"
        }
    }

    /// The content state handed to ActivityKit. The system keeps it outside the app (Lock Screen,
    /// Dynamic Island), so a local label such as a customer name is dropped here, always.
    static func lockScreenState(
        stage: Stage,
        startedAt: Date,
        pausedAt: Date? = nil,
        warmExpiresAt: Date? = nil,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        statusText: String
    ) -> ContentState {
        ContentState(
            stage: stage,
            startedAt: startedAt,
            pausedAt: pausedAt,
            warmExpiresAt: warmExpiresAt,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markerCount,
            isLocalOnly: isLocalOnly,
            localLabel: nil,
            statusText: statusText
        )
    }
}

nonisolated enum TellMeetingSystemCommand: String, Codable, Sendable {
    /// Control Center and Action Button: starts a meeting, or stops the running one.
    case startOrToggleMeeting
    /// Home Screen widget „Aufnehmen“: starts a meeting, never stops one. A running meeting stays
    /// as it is and Tell opens it (Oracle #5 P0.2).
    case startMeeting
    /// Lock Screen „Pause“ while recording.
    case pauseMeeting
    /// Lock Screen „Weiter“ after a pause or an interruption.
    case resumeMeeting
    case addMarker
    case stopMeeting
}

/// Why a command did not do what it was asked (Build 21 P1 #8), e.g. the microphone did not start.
/// Its message is plain German for the Shortcuts / Action Button error sheet.
nonisolated struct TellMeetingCommandFailure: Error, LocalizedError, Equatable, Sendable {
    let message: String

    var errorDescription: String? { message }
}

/// Bridges Lock-Screen ControlWidget, Action Button, and Live Activity intents back into
/// `TellMeetingRecorder` inside the main `TellIOS` process.
///
/// Uses a synchronous lock so `HEXMobileApp.init()` registers the handler before any
/// background `AudioRecordingIntent` / `LiveActivityIntent` executes `perform()`.
/// Build 21 (P1 #4): a command runs only while its intent waits for the result. When the app does
/// not register within the timeout, the command is dropped (never queued to fire later) and the
/// intent throws, so a start can neither report success it did not have nor toggle a meeting later.
nonisolated final class TellMeetingCommandBus: @unchecked Sendable {
    static let shared = TellMeetingCommandBus()
    static let darwinNotificationName = "app.usetell.Tell.meeting.command"
    static let handlerTimeout: Duration = .seconds(2)

    private let handler = OSAllocatedUnfairLock<(@MainActor @Sendable (TellMeetingSystemCommand) async -> TellMeetingCommandFailure?)?>(
        initialState: nil
    )

    func register(_ handler: @escaping @MainActor @Sendable (TellMeetingSystemCommand) async -> TellMeetingCommandFailure?) {
        self.handler.withLock { $0 = handler }
    }

    /// The plain German error an intent shows when Tell did not answer in time.
    static func unreachable(_ command: TellMeetingSystemCommand) -> TellMeetingCommandFailure {
        switch command {
        case .startOrToggleMeeting, .startMeeting:
            TellMeetingCommandFailure(message: "Meeting konnte nicht gestartet werden. Bitte Tell öffnen und erneut versuchen.")
        case .pauseMeeting:
            TellMeetingCommandFailure(message: "Aufnahme konnte nicht pausiert werden. Bitte Tell öffnen und erneut versuchen.")
        case .resumeMeeting:
            TellMeetingCommandFailure(message: "Aufnahme konnte nicht fortgesetzt werden. Bitte Tell öffnen und erneut versuchen.")
        case .addMarker:
            TellMeetingCommandFailure(message: "Marker konnte nicht gesetzt werden. Bitte Tell öffnen und erneut versuchen.")
        case .stopMeeting:
            TellMeetingCommandFailure(message: "Meeting konnte nicht beendet werden. Bitte Tell öffnen und erneut versuchen.")
        }
    }

    /// Runs `command` in the app and returns its result: throws when it failed, so an intent never
    /// reports a recording that did not start, and throws `unreachable` when the app's handler did
    /// not register within `timeout`. Nothing is left behind to run later.
    func dispatch(_ command: TellMeetingSystemCommand, timeout: Duration = TellMeetingCommandBus.handlerTimeout) async throws {
        if let handler = handler.withLock({ $0 }) {
            if let failure = await handler(command) { throw failure }
            return
        }

        // Wake a launching app via the Darwin notification center and wait while
        // `HEXMobileApp.init()` registers the handler.
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.darwinNotificationName as CFString),
            nil,
            nil,
            true
        )

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let handler = handler.withLock({ $0 }) {
                if let failure = await handler(command) { throw failure }
                return
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        throw Self.unreachable(command)
    }
}

/// Primary Lock-Screen ControlWidget & Action Button entry point for Tell Meetings:
/// - **Move 37 (Primary):** When a Warm Session is active, sets `persist = true` for a 0 ms start
///   including the last 60 s from RAM without cold background audio activation.
/// - **Direct Move (Fallback):** Conforms to `AudioRecordingIntent` + `LiveActivityIntent` with
///   `supportedModes = .background` (iOS 26+) so iOS permits starting a cold background meeting
///   recording straight from the Lock Screen or Action Button when no Warm Session is armed.
@available(iOS 18.0, *)
nonisolated struct StartMeetingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting aufnehmen"
    static let description = IntentDescription(
        "Startet eine Tell-Meeting-Aufnahme direkt im Hintergrund."
    )
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
    static let isDiscoverable = true

    init() {}

    func perform() async throws -> some IntentResult {
        try await Self.start()
        return .result()
    }

    /// Throws `TellMeetingCommandFailure` when the recording did not start (Build 21 P1 #8).
    static func start(using bus: TellMeetingCommandBus = .shared) async throws {
        try await bus.dispatch(.startOrToggleMeeting)
    }
}

/// Home Screen widget „Aufnehmen“: an idempotent start. Tapping it during a meeting never stops
/// the recording; Tell opens on the running meeting instead (`openAppWhenRun`).
@available(iOS 18.0, *)
nonisolated struct RecordMeetingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting aufnehmen"
    static let description = IntentDescription(
        "Startet eine Tell-Meeting-Aufnahme. Ein laufendes Meeting bleibt unverändert."
    )
    static let openAppWhenRun = true
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        try await Self.start()
        return .result()
    }

    static func start(using bus: TellMeetingCommandBus = .shared) async throws {
        try await bus.dispatch(.startMeeting)
    }
}

/// Lock Screen „Pause“: closes the microphone, the meeting stays open.
nonisolated struct PauseMeetingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting pausieren"
    static let description = IntentDescription("Pausiert die laufende Tell-Meeting-Aufnahme.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        try await TellMeetingCommandBus.shared.dispatch(.pauseMeeting)
        return .result()
    }
}

/// Lock Screen „Weiter“: resumes a paused or interrupted meeting.
nonisolated struct ResumeMeetingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting fortsetzen"
    static let description = IntentDescription("Setzt eine pausierte oder unterbrochene Tell-Meeting-Aufnahme fort.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        try await TellMeetingCommandBus.shared.dispatch(.resumeMeeting)
        return .result()
    }
}

/// Drops a timestamped `"Marker"` into the active Tell meeting from the Lock Screen or Dynamic Island.
nonisolated struct AddMeetingMarkerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting-Marker setzen"
    static let description = IntentDescription("Setzt eine Zeitmarke im laufenden Tell-Meeting.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        try await TellMeetingCommandBus.shared.dispatch(.addMarker)
        return .result()
    }
}

/// Stops the active Tell meeting cleanly, flushes the final 30 s audio spool chunk, saves the
/// meeting locally, and ends the Meeting Live Activity.
nonisolated struct StopMeetingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Meeting beenden"
    static let description = IntentDescription("Beendet die Meeting-Aufnahme und sichert alle Audio-Blöcke lokal.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        try await TellMeetingCommandBus.shared.dispatch(.stopMeeting)
        return .result()
    }
}
