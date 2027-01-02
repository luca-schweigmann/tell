import ActivityKit
import Foundation
import TellShared
import UIKit

/// Manages the Lock-Screen & Dynamic Island Live Activity for both (every state goes through
/// `TellMeetingActivityAttributes.lockScreenState`, which never carries a local customer label):
/// - **Warm Ready**: legacy only. Build 20 never shows a meeting activity for the warm session;
///   `endWarmReady()` still clears orphaned pre-Build-20 warm activities.
/// - **Active Meeting**: Signal Vermilion dot, live duration timer, `"+60s"` pre-roll badge,
///   marker count, pause and interruption state, and interactive **Marker** / **Pause** / **Stopp** buttons.
@MainActor
protocol TellMeetingActivityManaging: AnyObject {
    /// True when at least one `TellMeetingActivityAttributes` Live Activity is currently registered
    /// with ActivityKit (including an orphaned activity surviving a prior crash).
    var hasOrphanedLiveActivity: Bool { get }
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?)
    func endWarmReady()
    func startMeeting(
        meetingID: String,
        startedAt: Date,
        includedPreRollSeconds: Int,
        isLocalOnly: Bool,
        localLabel: String?
    )
    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        pausedAt: Date?,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    )
    /// Shows "Meeting gesichert". Only after the meeting is durably committed (Build 21 P0 #4).
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?)
    /// The meeting could not be committed: its audio stays on the iPhone for the next launch.
    func failMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?)
    func endImmediately()
    /// Returns once every update so far is with iOS, so an intent's process may be suspended.
    func flushPendingUpdates() async
}

extension TellMeetingActivityManaging {
    var hasOrphanedLiveActivity: Bool { false }

    func flushPendingUpdates() async {}

    func failMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        endImmediately()
    }
}

@MainActor
final class TellMeetingLiveActivityCoordinator: TellMeetingActivityManaging {
    private var currentActivityID: String?
    private var currentStage: TellMeetingActivityAttributes.Stage?
    private var pendingUpdate: Task<Void, Never>?

    static func safeStatus(_ text: String, for stage: TellMeetingActivityAttributes.Stage) -> String {
        switch stage {
        case .warmReady: "Tell · Bereit"
        case .recording: (MeetingAudibility.Status(rawValue: text) ?? .audible).rawValue
        case .interrupted: TellMeetingRecorder.pausedMarker
        case .paused: TellMeetingMarker.pauseLabel
        case .saving: TellMeetingRecorder.savingStatus
        case .saved: "Gesichert"
        case .unsaved: unsavedStatus
        }
    }

    var hasOrphanedLiveActivity: Bool {
        !Self.activityIDs().isEmpty
    }

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if currentStage == .recording || currentStage == .interrupted || currentStage == .paused {
            return
        }
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: .warmReady,
            startedAt: Date(),
            warmExpiresAt: expiresAt,
            includedPreRollSeconds: 0,
            markerCount: 0,
            isLocalOnly: isLocalOnly,
            statusText: "Tell · Bereit"
        )
        currentStage = .warmReady
        upsert(meetingID: "warm-ready", state: state, staleDate: expiresAt)
    }

    func endWarmReady() {
        guard currentStage == .warmReady else { return }
        endImmediately()
    }

    func startMeeting(
        meetingID: String,
        startedAt: Date,
        includedPreRollSeconds: Int,
        isLocalOnly: Bool,
        localLabel: String?
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: .recording,
            startedAt: startedAt,
            warmExpiresAt: nil,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: 0,
            isLocalOnly: isLocalOnly,
            statusText: "Aufnahme"
        )
        currentStage = .recording
        // A meeting has no time limit, so a running one never goes stale (Build 21).
        upsert(meetingID: meetingID, state: state, staleDate: nil)
    }

    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        pausedAt: Date?,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {
        guard let id = currentActivityID else { return }
        currentStage = stage
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: stage,
            startedAt: startedAt,
            pausedAt: pausedAt,
            warmExpiresAt: nil,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markerCount,
            isLocalOnly: isLocalOnly,
            statusText: Self.safeStatus(statusText, for: stage)
        )
        scheduleUpdate(id: id, state: state, staleDate: nil)
    }

    func finishMeeting(
        startedAt: Date,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?
    ) {
        currentStage = nil
        guard let id = currentActivityID else {
            endImmediately()
            return
        }
        currentActivityID = nil
        let others = Self.activityIDs().filter { $0 != id }
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: .saved,
            startedAt: startedAt,
            warmExpiresAt: nil,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markerCount,
            isLocalOnly: isLocalOnly,
            statusText: "Gesichert"
        )
        runEnding {
            await Self.endActivities(ids: others)
            await Self.endActivity(
                id: id,
                state: state,
                staleDate: Date().addingTimeInterval(4),
                dismissAfterSeconds: 2
            )
        }
    }

    func failMeeting(
        startedAt: Date,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?
    ) {
        currentStage = nil
        guard let id = currentActivityID else {
            endImmediately()
            return
        }
        currentActivityID = nil
        let others = Self.activityIDs().filter { $0 != id }
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: .unsaved,
            startedAt: startedAt,
            warmExpiresAt: nil,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markerCount,
            isLocalOnly: isLocalOnly,
            statusText: Self.unsavedStatus
        )
        runEnding {
            await Self.endActivities(ids: others)
            await Self.endActivity(
                id: id,
                state: state,
                staleDate: Date().addingTimeInterval(30),
                dismissAfterSeconds: 20
            )
        }
    }

    /// Commit failed, or the end of the audio still waits in RAM for the disk: Tell finishes the save
    /// (or rescues the recording) when it is opened.
    static let unsavedStatus = "Noch nicht gesichert · Tell öffnen"

    func endImmediately() {
        currentActivityID = nil
        currentStage = nil
        let ids = Self.activityIDs()
        guard !ids.isEmpty else { return }
        runEnding {
            await Self.endActivities(ids: ids)
        }
    }

    func flushPendingUpdates() async {
        await pendingUpdate?.value
    }

    // MARK: - Private

    private func upsert(
        meetingID: String,
        state: TellMeetingActivityAttributes.ContentState,
        staleDate: Date?
    ) {
        if let id = currentActivityID, Self.isActive(id) {
            scheduleUpdate(id: id, state: state, staleDate: staleDate)
            return
        }

        let staleIDs = Self.activityIDs()
        if !staleIDs.isEmpty {
            Task.detached {
                await Self.endActivities(ids: staleIDs)
            }
        }

        let attributes = TellMeetingActivityAttributes(meetingID: meetingID)
        if let created = try? Activity.request(
            attributes: attributes,
            content: ActivityContent(state: state, staleDate: staleDate),
            pushType: nil
        ) {
            currentActivityID = created.id
        }
    }

    // An earlier signal update must never overtake a pause, marker, or stop.
    private func scheduleUpdate(id: String, state: TellMeetingActivityAttributes.ContentState, staleDate: Date?) {
        let previous = pendingUpdate
        pendingUpdate = Task {
            await previous?.value
            await Self.updateActivity(id: id, state: state, staleDate: staleDate)
        }
    }

    private func runEnding(_ work: @escaping @Sendable () async -> Void) {
        let assertion = MeetingBackgroundAssertion(name: "Tell Meeting Live Activity end")
        let previous = pendingUpdate
        pendingUpdate = nil
        Task { @MainActor in
            await previous?.value
            await work()
            assertion.end()
        }
    }

    private static func activityIDs() -> [String] {
        Activity<TellMeetingActivityAttributes>.activities.map(\.id)
    }

    private static func isActive(_ id: String) -> Bool {
        Activity<TellMeetingActivityAttributes>.activities.contains { $0.id == id && $0.activityState == .active }
    }

    nonisolated private static func updateActivity(
        id: String,
        state: TellMeetingActivityAttributes.ContentState,
        staleDate: Date?
    ) async {
        guard let activity = Activity<TellMeetingActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    nonisolated private static func endActivity(
        id: String,
        state: TellMeetingActivityAttributes.ContentState,
        staleDate: Date?,
        dismissAfterSeconds: TimeInterval
    ) async {
        guard let activity = Activity<TellMeetingActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.end(
            ActivityContent(state: state, staleDate: staleDate),
            dismissalPolicy: .after(Date().addingTimeInterval(dismissAfterSeconds))
        )
    }

    /// Ends activities without proof that their meeting was committed (orphans after a crash, the
    /// old activity under a new one), so never as "gesichert": a neutral ended state, dismissed at once.
    nonisolated private static func endActivities(ids: [String]) async {
        let state = TellMeetingActivityAttributes.lockScreenState(
            stage: .unsaved,
            startedAt: Date(),
            warmExpiresAt: nil,
            includedPreRollSeconds: 0,
            markerCount: 0,
            isLocalOnly: false,
            statusText: "Beendet"
        )
        for activity in Activity<TellMeetingActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(
                ActivityContent(state: state, staleDate: nil),
                dismissalPolicy: .immediate
            )
        }
    }
}

@MainActor
private final class MeetingBackgroundAssertion {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
