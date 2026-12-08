import SwiftUI
import UIKit

private struct AppRecordingClockLabel: View {
    let dictation: DictationController

    var body: some View {
        Text(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(HexTheme.textBase)
    }
}

struct ContentView: View {
    private enum AppStageMode: Equatable {
        case idle
        case recording
        case transcribing
        case preparing
        case permission
        case failed
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    @Bindable var meetingRecorder: TellMeetingRecorder = TellMeetingRecorder.shared
    @Binding var openedFromKeyboard: Bool
    @Binding var showSetup: Bool
    /// A settings page the keyboard asked for (`KeyboardLaunchRequest.translationSettings`).
    var openPage: Binding<SettingsPage?> = .constant(nil)
    /// Opens the Geräte-Sync view directly inside the Settings sheet (`tell-sync://` or `--snap-state build13-sync`).
    var openSyncSheet: Binding<Bool> = .constant(false)
    /// Goes up by one at each Open Tell from the keyboard's Tell key menu
    /// (`KeyboardLaunchRequest.home`): Settings closes back to Verlauf.
    var homeRequests = 0

    @State private var selectedTab: TellTab = TellBuild13Fixture.current?.initialTab ?? .verlauf
    @State private var searchText = ""
    @State private var showSettingsSheet: Bool = {
        if TellBuild13Fixture.current?.opensSyncSheet == true { return true }
        return !SettingsSnapshotFixture.initialPath.isEmpty
    }()
    @State private var settingsDestinations: [TellSettingsDestination] = {
        if TellBuild13Fixture.current?.opensSyncSheet == true {
            return [.deviceSync(showWords: true)]
        }
        return SettingsSnapshotFixture.initialPath.map { .page($0) }
    }()
    @State private var setupMonitor = KeyboardSetupMonitor()
    @State private var keyboardSpeech = KeyboardSpeechPreparation()
    @State private var onboardingPage = OnboardingProgress.launchPage
    /// Settings › Dictation opened from the speech model card: it starts at that card's row.
    @State private var dictationOpensAtSpeechModel = false
    /// Whether Tell went to the background, so only a real return starts the keyboard's check over.
    @State private var keyboardCheckWasInBackground = false

    @ScaledMetric(relativeTo: .title3) private var headerMarkSize: CGFloat = 22

    private static var simulatesHomeButtonDevice: Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count else { return false }
        return args[idx + 1] == "handoff-no-home-bar"
    }

    var body: some View {
        ZStack {
            HexTheme.bgDeep
                .ignoresSafeArea()

            if openedFromKeyboard {
                keyboardHandoffView
                    .transition(.opacity)
            } else if onboardingPage != nil {
                OnboardingView(
                    dictation: dictation,
                    monitor: setupMonitor,
                    keyboardSpeech: keyboardSpeech,
                    page: $onboardingPage,
                    companion: companion,
                    onOpen: openAfterOnboarding
                )
                .transition(.opacity)
            } else {
                standaloneView
                    .transition(.opacity)
            }
        }
        .background {
            // Translate what I say's session before iOS 26 (TranslationSessionHost).
            if #available(iOS 26.0, *) {
                EmptyView()
            } else {
                TranslationSessionHostView()
            }
        }
        .task { keyboardSpeech.start { dictation.engine } }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                keyboardCheckWasInBackground = true
            case .active:
                // Only after a real background trip: an alert, Face ID or Control Center goes
                // inactive and back without suspending anything, and launch starts active. The
                // app's own preparation resumes in HEXMobileApp, which tracks it the same way.
                if keyboardCheckWasInBackground {
                    keyboardCheckWasInBackground = false
                    keyboardSpeech.resumeOnForeground { dictation.engine }
                }
                // Opened from a keyboard handing its dictations to Hex: check again whether it must.
                keyboardSpeech.recheckKeyboardHandoff { dictation.engine }
            default:
                break
            }
        }
        .animation(HexMotion.reducedFade, value: openedFromKeyboard)
        .animation(HexMotion.reducedFade, value: onboardingPage == nil)
    }

    private var appStageMode: AppStageMode {
        switch dictation.phase {
        case .recording:
            .recording
        case .transcribing:
            .transcribing
        case .preparingModel:
            .preparing
        case .requestingPermission:
            .permission
        case .failed:
            .failed
        case .modelRequired, .ready:
            .idle
        }
    }

    private var handoffScopePhase: DotScopePhase {
        switch dictation.phase {
        case .recording:
            .recording
        case .transcribing:
            .processing
        default:
            .hidden
        }
    }

    // MARK: - Standalone App (3 Content Tabs + Search + Settings Sheet)

    private var standaloneView: some View {
        TabView(selection: $selectedTab) {
            Tab("Verlauf", systemImage: "clock", value: TellTab.verlauf) {
                TellVerlaufView(
                    dictation: dictation,
                    companion: companion,
                    setupMonitor: setupMonitor,
                    keyboardSpeech: keyboardSpeech,
                    onOpenSetup: { showSetup = true },
                    onOpenSettings: { page in
                        openSettings(page: page, atSpeechModel: page == .dictation)
                    }
                )
            }

            Tab("Meetings", systemImage: "person.2", value: TellTab.meetings) {
                TellMeetingsView(
                    dictation: dictation,
                    companion: companion,
                    meetingRecorder: meetingRecorder,
                    onOpenSettings: { openSettings(page: nil) }
                )
            }

            Tab("Wörter", systemImage: "character.book.closed", value: TellTab.woerter) {
                TellWordsView(
                    companion: companion,
                    onOpenSettings: { openSettings(page: nil) }
                )
            }

            Tab("Suche", systemImage: "magnifyingglass", value: TellTab.suche) {
                TellSearchView(
                    companion: companion,
                    searchText: $searchText,
                    onOpenSettings: { openSettings(page: nil) }
                )
            }
        }
        .tint(HexTheme.textBase)
        .onChange(of: openPage.wrappedValue, initial: true) { _, page in
            guard let page else { return }
            openSettings(page: page)
            openPage.wrappedValue = nil
        }
        .onChange(of: openSyncSheet.wrappedValue, initial: true) { _, shouldOpen in
            guard shouldOpen else { return }
            settingsDestinations = [.deviceSync(showWords: TellBuild13Fixture.current == .sync)]
            showSettingsSheet = true
            openSyncSheet.wrappedValue = false
        }
        .onChange(of: homeRequests) { _, _ in
            showSettingsSheet = false
            settingsDestinations = []
            selectedTab = .verlauf
        }
        .sheet(isPresented: $showSettingsSheet) {
            TellSettingsSheet(
                dictation: dictation,
                companion: companion,
                setupMonitor: setupMonitor,
                path: $settingsDestinations,
                dictationOpensAtSpeechModel: $dictationOpensAtSpeechModel,
                onRepeatOnboarding: {
                    OnboardingProgress.save(.setup)
                    onboardingPage = .setup
                }
            )
        }
        .sheet(isPresented: $showSetup) {
            SetupSheet(dictation: dictation, monitor: setupMonitor, keyboardSpeech: keyboardSpeech)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                setupMonitor.refresh()
                companion.drainKeyboardSpool()
            }
        }
        .task(id: setupIsShowing) {
            while setupIsShowing, !Task.isCancelled {
                setupMonitor.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The last onboarding page's overview: Wörter, Meetings, or Geräte-Sync in Settings.
    private func openAfterOnboarding(_ destination: OnboardingDestination) {
        switch destination {
        case .words:
            selectedTab = .woerter
        case .meetings:
            selectedTab = .meetings
        case .sync:
            settingsDestinations = [.deviceSync(showWords: false)]
            showSettingsSheet = true
        }
    }

    private func openSettings(page: SettingsPage?, atSpeechModel: Bool = false) {
        dictationOpensAtSpeechModel = atSpeechModel
        if let page {
            settingsDestinations = [.page(page)]
        } else {
            settingsDestinations = []
        }
        showSettingsSheet = true
    }

    private var setupIsShowing: Bool {
        scenePhase == .active && (!showSettingsSheet || showSetup)
    }

    // MARK: - Cold-Start Handoff Screen (unified bar + home-indicator swipe cue)

    private var keyboardHandoffView: some View {
        GeometryReader { geo in
            let bottomInset: CGFloat = Self.simulatesHomeButtonDevice ? 0 : geo.safeAreaInsets.bottom
            let hasHomeIndicator = bottomInset > 0

            let mode = appStageMode
            let showScope = handoffScopePhase != .hidden
            let showRecordingControls = mode == .recording
            let showFailedRetry = mode == .failed
            let showPreparing = mode == .preparing
            let status = handoffStatusLine
            let showHomeSwipeCue = hasHomeIndicator && (showRecordingControls || dictation.keyboardSessionEnabled)

            let handoffWellHeight: CGFloat = 52
            let handoffControlHeight: CGFloat = 38
            let handoffInset: CGFloat = 7
            let handoffCancelWidth: CGFloat = 38
            let handoffDoneWidth: CGFloat = 74
            let leadInset: Float = showRecordingControls
                ? Float(handoffInset + handoffCancelWidth + 6)
                : 0.0
            let trailInset: Float = showRecordingControls
                ? Float(handoffInset + handoffDoneWidth + 6)
                : 0.0

            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 9) {
                        HexMarkView(
                            size: headerMarkSize,
                            color: TellTheme.textBase,
                            coreColor: showRecordingControls ? TellTheme.warmMic : nil
                        )

                        Text("Tell")
                            .font(.title3.weight(.semibold))
                            .tracking(-0.2)
                            .foregroundStyle(HexTheme.textBase)

                        Spacer()

                        Button("Einstellungen") {
                            openedFromKeyboard = false
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .frame(minHeight: 30)
                        .background(TellTheme.surfaceMuted, in: Capsule())
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    // Centered unified dictation stage platter
                    VStack(spacing: 14) {
                        ZStack {
                            HStack(spacing: 6) {
                                HexStatusDot(color: HexTheme.danger, size: 6.5)
                                AppRecordingClockLabel(dictation: dictation)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 4)
                            .frame(minHeight: 28)
                            .background(TellTheme.surfaceSubtle, in: Capsule())
                            .hexTrayReveal(showRecordingControls, reduceMotion: reduceMotion, offsetY: 2)

                            Text(status ?? " ")
                                .font(.body.weight(.medium))
                                .foregroundStyle(HexTheme.textMuted)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .hexTrayReveal(!showRecordingControls && status != nil, reduceMotion: reduceMotion, offsetY: 2)
                        }
                        .frame(minHeight: 28)

                        ZStack {
                            ZStack {
                                HexRecessedWell(isDark: colorScheme == .dark)

                                TellVoiceWaveSwiftUI(
                                    phase: handoffScopePhase,
                                    style: TellVoiceWaveStyle.resolved(),
                                    look: .ios,
                                    leadingInset: CGFloat(leadInset),
                                    trailingInset: CGFloat(trailInset),
                                    edgeFade: 28,
                                    loudnessProvider: { dictation.loudnessDB }
                                )
                                .clipShape(Capsule())
                                .allowsHitTesting(false)

                                HStack(spacing: 10) {
                                    Button {
                                        withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                                            dictation.cancelCurrentJob()
                                        }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(HexTheme.textMuted)
                                            .frame(width: handoffCancelWidth, height: handoffControlHeight)
                                            .background(TellTheme.surfaceMuted, in: Circle())
                                            .frame(minWidth: 44, minHeight: handoffWellHeight, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Abbrechen")
                                    .hexControlReveal(
                                        showRecordingControls,
                                        reduceMotion: reduceMotion,
                                        scale: 0.90,
                                        blur: 2.5,
                                        anchor: .leading
                                    )

                                    Spacer(minLength: 0)

                                    Button {
                                        withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                                            dictation.finishRecording()
                                        }
                                    } label: {
                                        Text("Fertig")
                                            .font(.body.weight(.semibold))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.85)
                                            .foregroundStyle(HexTheme.textBase)
                                            .frame(width: handoffDoneWidth, height: handoffControlHeight)
                                            .background(TellTheme.surfaceStrong, in: Capsule())
                                            .frame(minHeight: handoffWellHeight, alignment: .trailing)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .hexControlReveal(
                                        showRecordingControls,
                                        reduceMotion: reduceMotion,
                                        scale: 0.90,
                                        blur: 2.5,
                                        anchor: .trailing
                                    )
                                }
                                .padding(.horizontal, handoffInset)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: handoffWellHeight)
                            .clipShape(Capsule())
                            .hexControlReveal(showScope, reduceMotion: reduceMotion, scale: 0.96, blur: 0.0)

                            VStack(spacing: 12) {
                                ProgressView(value: dictation.modelPreparation.fractionCompleted)
                                    .tint(HexTheme.textBase)
                                    .frame(maxWidth: 200)
                                    .hexControlReveal(showPreparing, reduceMotion: reduceMotion, scale: 0.96, blur: 2.0)

                                Button("Erneut versuchen") {
                                    withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                                        dictation.prepareModel()
                                    }
                                }
                                .font(.body.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 6)
                                .frame(minHeight: 38)
                                .background(TellTheme.surfaceStrong, in: Capsule())
                                .buttonStyle(.plain)
                                .hexControlReveal(showFailedRetry, reduceMotion: reduceMotion, scale: 0.94, blur: 2.5)
                            }
                            .hexControlReveal(showPreparing || showFailedRetry, reduceMotion: reduceMotion, scale: 0.96, blur: 2.5)
                        }
                        .frame(minHeight: handoffWellHeight)
                    }
                    .frame(maxWidth: .infinity)

                    Spacer()
                }
                .frame(maxWidth: 500)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Full-bottom-width Home-Indicator return cue (21 pt flush with screen bottom => center 10.5 pt
                // above bottom edge, aligned dead-on the iOS Home Indicator pill across the full screen width).
                if hasHomeIndicator {
                    VStack(spacing: 3) {
                        Text("Leiste zum Zurückkehren wischen")
                            .font(.caption.weight(.medium))
                            .tracking(0.1)
                            .foregroundStyle(HexTheme.textFaint)
                            .opacity(showHomeSwipeCue ? 1 : 0)

                        DotSwipeCueView(isActive: showHomeSwipeCue)
                            .frame(width: geo.size.width, height: 21)
                    }
                    .allowsHitTesting(false)
                    .offset(y: bottomInset)
                }
            }
            .animation(HexMotion.stageAnimation(reduceMotion: reduceMotion), value: mode)
            .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: showHomeSwipeCue)
        }
        .persistentSystemOverlays(.hidden)
    }

    // MARK: - Pieces

    private var handoffStatusLine: String? {
        if let notice = dictation.handoffNotice {
            return notice
        }
        switch dictation.phase {
        case .failed(let message):
            return message
        case .requestingPermission:
            return String(localized: "Mikrofonzugriff erlauben")
        case .preparingModel:
            return dictation.modelPreparation.detail
        case .transcribing:
            return String(localized: "Transkribiere…")
        case .ready where dictation.keyboardSessionEnabled:
            return String(localized: "Bereit")
        default:
            return nil
        }
    }
}

#Preview {
    ContentView(
        dictation: DictationController.shared,
        companion: TellCompanionStore.shared,
        openedFromKeyboard: .constant(false),
        showSetup: .constant(false)
    )
}
