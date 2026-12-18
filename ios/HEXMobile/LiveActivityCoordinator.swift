import ActivityKit
import Foundation
import UIKit

/// The one Dynamic Island and Lock Screen activity of Tell's dictation and warm session.
///
/// A dictation started by the Action Button, Control Center, Siri, or Shortcuts shows
/// `.recording` → `.transcribing` → `.copied`. A warm keyboard dictation that finishes while
/// the keyboard is hidden shows `.readyToPaste` („Fertig · Tastatur öffnen“) for 3 s first.
/// While the warm session runs, the same activity shows `.warmReady` with a 1-tap "Aus" and
/// returns to it after each dictation; without a warm session it ends once the dictation is
/// done. Ending one also ends every other Hex activity, so
/// none outlives its owner; each end runs under a background task, so a suspending app can't
/// leave one behind.
/// What `DictationController` asks of the dictation Live Activity (`LiveActivityCoordinator`;
/// a spy in tests).
@MainActor
protocol DictationLiveActivityManaging: AnyObject {
    /// Whether the warm session's Warm-Ready is what the activity shows, or returns to once a
    /// dictation is done.
    var showsWarmReady: Bool { get }
    func startRecording(startedAt: Date)
    func markTranscribing(startedAt: Date)
    func finishCopied()
    func finishReadyToPaste()
    func showWarmReady(expiresAt: Date?)
    func endWarmReady()
    func endImmediately()
}

@MainActor
final class LiveActivityCoordinator: DictationLiveActivityManaging {
    /// A recording's activity stays fresh for the whole recording limit, plus a minute: it never
    /// reads as stale while the microphone may still be open.
    static func recordingStaleDate(startedAt: Date) -> Date {
        startedAt.addingTimeInterval(DictationController.maxCaptureDuration + 60)
    }

    /// A 20-minute recording's transcription takes a while: stale only well after that.
    static let transcribingFreshFor: TimeInterval = 10 * 60

    private var currentActivityID: String?
    private var currentStage: HexDictationActivityAttributes.Stage?
    /// The warm session as `DictationController` last reported it.
    private var isWarm = false
    /// Whether Warm-Ready is what this activity shows, or returns to once a dictation is done.
    var showsWarmReady: Bool { isWarm }
    private var warmExpiresAt: Date?
    /// Bumped on every stage change, so a delayed return to `.warmReady` can't override a newer stage.
    private var stageGeneration: UInt64 = 0
    /// Updates and ends run one after another, in the order they were asked for.
    private var pendingWork: Task<Void, Never>?
    /// Holds the app awake from transcribing until the activity ends: the microphone, which
    /// kept it running in the background, is already released.
    private var transcribingAssertion: BackgroundAssertion?

    func startRecording(startedAt: Date) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = HexDictationActivityAttributes.ContentState(
            stage: .recording,
            startedAt: startedAt,
            subtitle: "Aufnahme auf diesem iPhone"
        )
        setStage(.recording)
        upsert(state: state, staleDate: Self.recordingStaleDate(startedAt: startedAt))
    }

    func markTranscribing(startedAt: Date) {
        guard let id = currentActivityID, currentStage == .recording else { return }
        if transcribingAssertion == nil {
            transcribingAssertion = BackgroundAssertion(name: "Tell transcription")
        }
        let state = HexDictationActivityAttributes.ContentState(
            stage: .transcribing,
            startedAt: startedAt,
            subtitle: "Wird lokal transkribiert…"
        )
        setStage(.transcribing)
        let staleDate = Date().addingTimeInterval(Self.transcribingFreshFor)
        enqueue { await Self.updateActivity(id: id, state: state, staleDate: staleDate) }
    }

    /// Shows Copied for 2 s, then returns to Warm-Ready while the warm session runs, or ends.
    func finishCopied() {
        guard let id = currentActivityID, currentStage == .recording || currentStage == .transcribing else {
            endImmediately()
            return
        }
        let state = HexDictationActivityAttributes.ContentState(
            stage: .copied,
            startedAt: Date(),
            subtitle: "In die Zwischenablage kopiert"
        )
        guard isWarm else {
            setStage(nil)
            currentActivityID = nil
            let others = Self.activityIDs().filter { $0 != id }
            runEnding {
                await Self.endActivities(ids: others)
                await Self.endActivity(
                    id: id,
                    state: state,
                    staleDate: Date().addingTimeInterval(4),
                    dismissAfterSeconds: 2
                )
            }
            return
        }
        setStage(.copied)
        let generation = stageGeneration
        let staleDate = Date().addingTimeInterval(4)
        enqueue { await Self.updateActivity(id: id, state: state, staleDate: staleDate) }
        let assertion = BackgroundAssertion(name: "Tell Live Activity copied")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            defer { assertion.end() }
            guard let self, self.stageGeneration == generation else { return }
            if self.isWarm {
                self.showCurrentWarmReady()
            } else {
                self.endAll()
            }
            self.transcribingAssertion?.end()
            self.transcribingAssertion = nil
        }
    }

    /// Build 37 D1: a warm dictation finished while the keyboard was hidden. Shows
    /// „Fertig · Tastatur öffnen“ for 3 s, then returns to Warm-Ready while the warm session
    /// runs (or ends the activity when it doesn't).
    func finishReadyToPaste() {
        guard let id = currentActivityID, currentStage == .recording || currentStage == .transcribing else {
            endImmediately()
            return
        }
        let state = HexDictationActivityAttributes.ContentState(
            stage: .readyToPaste,
            startedAt: Date(),
            subtitle: "Fertig · Tastatur öffnen"
        )
        guard isWarm else {
            setStage(nil)
            currentActivityID = nil
            let others = Self.activityIDs().filter { $0 != id }
            runEnding {
                await Self.endActivities(ids: others)
                await Self.endActivity(
                    id: id,
                    state: state,
                    staleDate: Date().addingTimeInterval(4),
                    dismissAfterSeconds: 3
                )
            }
            return
        }
        setStage(.readyToPaste)
        let generation = stageGeneration
        let staleDate = Date().addingTimeInterval(4)
        enqueue { await Self.updateActivity(id: id, state: state, staleDate: staleDate) }
        let assertion = BackgroundAssertion(name: "Tell Live Activity ready to paste")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            defer { assertion.end() }
            guard let self, self.stageGeneration == generation else { return }
            if self.isWarm {
                self.showCurrentWarmReady()
            } else {
                self.endAll()
            }
            self.transcribingAssertion?.end()
            self.transcribingAssertion = nil
        }
    }

    /// Warm session on or refreshed. Shown now unless a dictation owns the activity; that one
    /// returns to Warm-Ready when it's done. `expiresAt` is `nil` for Fokus.
    func showWarmReady(expiresAt: Date?) {
        isWarm = true
        warmExpiresAt = expiresAt
        guard currentStage == nil || currentStage == .warmReady else { return }
        showCurrentWarmReady()
    }

    /// Warm session off or suspended: Warm-Ready goes; a dictation in flight keeps its activity
    /// and ends it when it's done.
    func endWarmReady() {
        isWarm = false
        warmExpiresAt = nil
        guard currentStage == nil || currentStage == .warmReady else { return }
        endAll()
    }

    /// Ends the dictation's part now. While the warm session runs the activity goes back to
    /// Warm-Ready; otherwise every Hex activity ends, the current one and any a suspended or
    /// killed process left behind.
    func endImmediately() {
        if isWarm {
            setStage(nil)
            showCurrentWarmReady()
            transcribingAssertion?.end()
            transcribingAssertion = nil
        } else {
            endAll()
        }
    }

    // MARK: - Private

    private func setStage(_ stage: HexDictationActivityAttributes.Stage?) {
        currentStage = stage
        stageGeneration &+= 1
    }

    private func showCurrentWarmReady() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = HexDictationActivityAttributes.ContentState(
            stage: .warmReady,
            startedAt: Date(),
            subtitle: "Musik bleibt an",
            expiresAt: warmExpiresAt
        )
        if currentStage != .warmReady { setStage(.warmReady) }
        upsert(state: state, staleDate: warmExpiresAt?.addingTimeInterval(60))
    }

    private func endAll() {
        setStage(nil)
        currentActivityID = nil
        let ids = Self.activityIDs()
        guard !ids.isEmpty else {
            transcribingAssertion?.end()
            transcribingAssertion = nil
            return
        }
        runEnding {
            await Self.endActivities(ids: ids)
        }
    }

    /// Updates the current activity, or starts one (ending any other Hex activity left over).
    private func upsert(state: HexDictationActivityAttributes.ContentState, staleDate: Date?) {
        if let id = currentActivityID, Self.isActive(id) {
            enqueue { await Self.updateActivity(id: id, state: state, staleDate: staleDate) }
            return
        }
        let leftovers = Self.activityIDs()
        if !leftovers.isEmpty {
            enqueue { await Self.endActivities(ids: leftovers) }
        }
        let attributes = HexDictationActivityAttributes(sessionID: UUID().uuidString)
        currentActivityID = try? Activity.request(
            attributes: attributes,
            content: ActivityContent(state: state, staleDate: staleDate),
            pushType: nil
        ).id
    }

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = pendingWork
        pendingWork = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func runEnding(_ work: @escaping @Sendable () async -> Void) {
        let assertion = BackgroundAssertion(name: "Tell Live Activity end")
        let transcribing = transcribingAssertion
        transcribingAssertion = nil
        let previous = pendingWork
        pendingWork = Task { @MainActor in
            await previous?.value
            await work()
            assertion.end()
            transcribing?.end()
        }
    }

    private static func activityIDs() -> [String] {
        Activity<HexDictationActivityAttributes>.activities.map(\.id)
    }

    private static func isActive(_ id: String) -> Bool {
        Activity<HexDictationActivityAttributes>.activities.contains { $0.id == id && $0.activityState == .active }
    }

    nonisolated private static func updateActivity(
        id: String,
        state: HexDictationActivityAttributes.ContentState,
        staleDate: Date?
    ) async {
        guard let activity = Activity<HexDictationActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    nonisolated private static func endActivity(
        id: String,
        state: HexDictationActivityAttributes.ContentState,
        staleDate: Date?,
        dismissAfterSeconds: TimeInterval
    ) async {
        guard let activity = Activity<HexDictationActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.end(
            ActivityContent(state: state, staleDate: staleDate),
            dismissalPolicy: .after(Date().addingTimeInterval(dismissAfterSeconds))
        )
    }

    nonisolated private static func endActivities(ids: [String]) async {
        let state = HexDictationActivityAttributes.ContentState(
            stage: .copied,
            startedAt: Date(),
            subtitle: "Fertig"
        )
        for activity in Activity<HexDictationActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(
                ActivityContent(state: state, staleDate: nil),
                dismissalPolicy: .immediate
            )
        }
    }
}

/// A UIKit background task, ended once (or by the system's expiry).
@MainActor
private final class BackgroundAssertion {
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
