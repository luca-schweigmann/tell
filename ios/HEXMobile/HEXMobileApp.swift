import SwiftUI
import UIKit

@main
struct HEXMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var dictation = DictationController.shared
    @State private var companion = TellCompanionStore.shared
    @State private var meetingRecorder = TellMeetingRecorder.shared
    @State private var openedFromKeyboard = Self.initialOpenedFromKeyboard
    @State private var showSetup = SettingsSnapshotFixture.showsSetupSheet
    @State private var openPage: [TellSettingsDestination]?
    @State private var openSyncSheet = TellBuild13Fixture.current?.opensSyncSheet ?? false
    /// Counts the keyboard's Open Tell taps from the Tell key menu: each one shows Verlauf.
    @State private var homeRequests = 0

    init() {
        FullKeyboardSettings().applyLaunchArguments()
        TypingLogSettings().turnOffOnce()
        TypingLogSettings().applyLaunchArguments()
        HinglishSettings().applyLaunchArguments()
        GreeklishSettings().applyLaunchArguments()
        TwoLanguageDictationSettings().applyLaunchArguments()
        KeyboardParakeetSettings.normalizeRouteBIfNeeded()
        MultilingualParakeetSettings().applyLaunchArguments()
        KeyboardParakeetSettings().applyLaunchArguments()
        KeyboardParakeetSettings().forgetUnavailableWithoutReason()
        SettingsSnapshotFixture.applyDefaults()
        TellBuild13Fixture.applyIfPresent(to: TellCompanionStore.shared)
        HexInbox.sweep()
        DictationController.shared.sharingAtStart = { MobileSharing.read(TellCompanionStore.shared.agents.file) }
        TellCompanionStore.shared.agents.resume()
        DictationController.shared.onDictationRecorded = { text, source, language, duration, entryID in
            return TellCompanionStore.shared.recordDictation(
                id: entryID,
                text: text,
                source: source,
                language: language,
                durationSeconds: duration,
                shareable: DictationController.shared.canShareCurrent
            )
        }
        // Wire TellMeetingRecorder synchronously so Lock-Screen StartMeetingIntent (Move 37 + Direct Move)
        // is immediately ready even on cold background audio activation.
        let recorder = TellMeetingRecorder.shared
        // Wiring already recovers orphaned recordings before registering commands.
        recorder.wireSystemCommandBus()
        DictationController.shared.onWarmSessionChanged = { isWarm, expiresAt in
            recorder.updateWarmSessionState(isWarm: isWarm, expiresAt: expiresAt)
        }
        DictationController.shared.isMeetingRecording = {
            recorder.isMeetingActive
        }
        // A meeting shows its own Live Activity: Warm-Ready goes while it runs and comes back after.
        recorder.onMeetingActiveChanged = { _ in
            DictationController.shared.syncWarmLiveActivity()
        }
        DictationController.shared.onMeetingAudioSystemEvent = { event in
            recorder.handleAudioSystemEvent(event)
        }
        // Local edits go out a little later on their own, never while a meeting records.
        let companion = TellCompanionStore.shared
        companion.onLocalChange = { [weak companion] in
            guard let companion else { return }
            companion.sync.scheduleDebouncedSync(companion: companion) { !recorder.isMeetingActive }
        }
    }

    private static var initialOpenedFromKeyboard: Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count else {
            return false
        }
        return args[idx + 1].hasPrefix("handoff-")
    }

    private static var snapshotColorScheme: ColorScheme? {
        if let fixtureScheme = TellBuild13Fixture.current?.preferredColorScheme {
            return fixtureScheme
        }
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-color-scheme"), idx + 1 < args.count else {
            return nil
        }
        switch args[idx + 1].lowercased() {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.clear
            } else {
                ContentView(
                    dictation: dictation,
                    companion: companion,
                    meetingRecorder: meetingRecorder,
                    openedFromKeyboard: $openedFromKeyboard,
                    showSetup: $showSetup,
                    openPage: $openPage,
                    openSyncSheet: $openSyncSheet,
                    homeRequests: homeRequests
                )
                .preferredColorScheme(Self.snapshotColorScheme)
                .onOpenURL { url in
                    // `tell-sync://v1/…` pairing URI from QR scan or deep link: only a preview. Geräte-Sync
                    // asks before the key or relay is applied (Build 22 P0), never pairs silently.
                    if url.scheme?.lowercased() == "tell-sync" {
                        openedFromKeyboard = false
                        companion.sync.preparePairing(from: url.absoluteString)
                        openSyncSheet = true
                        return
                    }
                    // A Tell words file from AirDrop, Files or Open in Tell: its review sheet.
                    if HexInbox.open(url) { return }
                    guard let request = KeyboardLaunchRequest(url: url) else { return }
                    if case .setup = request {
                        openedFromKeyboard = false
                        showSetup = true
                    } else if case .translationSettings = request {
                        openedFromKeyboard = false
                        openPage = [.advanced(atTranslation: true)]
                    } else if case .home = request {
                        openedFromKeyboard = false
                        showSetup = false
                        homeRequests += 1
                    } else if case .pasteSettings = request {
                        openedFromKeyboard = false
                        openPage = []
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(settingsURL)
                        }
                    } else {
                        openedFromKeyboard = true
                    }
                    dictation.handleKeyboardLaunch(request)
                }
                .onChange(of: scenePhase, initial: true) { old, phase in
                    // A pairing shown before Tell left the foreground is dropped (Build 22 P0).
                    if old == .active && phase != .active {
                        companion.sync.sceneLeftForeground()
                    }
                    if phase == .background {
                        openedFromKeyboard = false
                        dictation.appMovedToBackground()
                    } else if phase == .active {
                        companion.agents.resume()
                        // Ready audio before the history and meeting directory scans.
                        dictation.endStaleLiveActivities()
                        dictation.appBecameActive()
                        companion.drainKeyboardSpool()
                        Task.detached(priority: .utility) { DictationRecordings.shared.pruneKeptPartials() }
                        companion.restoreLockedMeetingsIfPossible()
                        meetingRecorder.cleanupOrphanedStateOnLaunch()
                        if meetingRecorder.hasUnsavedMeeting {
                            Task { await meetingRecorder.retryUnsavedMeetings() }
                        }
                        if !meetingRecorder.isMeetingActive {
                            companion.sync.autoSyncIfDue(companion: companion)
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                    dictation.deviceDidLock()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    dictation.deviceDidUnlock()
                }
            }
        }
    }
}
