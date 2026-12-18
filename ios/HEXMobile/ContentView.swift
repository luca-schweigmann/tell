import SwiftUI
import UIKit

private struct AppRecordingClockLabel: View {
    let dictation: DictationController
    var font: Font = .subheadline.weight(.medium)

    var body: some View {
        Text(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
            .font(font)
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
    /// The settings path the keyboard asked for (`KeyboardLaunchRequest.translationSettings`),
    /// empty for the first page.
    var openPage: Binding<[TellSettingsDestination]?> = .constant(nil)
    /// Opens the Geräte-Sync view directly inside the Settings sheet (`tell-sync://` or `--snap-state build13-sync`).
    var openSyncSheet: Binding<Bool> = .constant(false)
    /// Goes up by one at each Open Tell from the keyboard's Tell key menu
    /// (`KeyboardLaunchRequest.home`): Settings closes back to Verlauf.
    var homeRequests = 0

    @State private var selectedTab: TellTab = TellBuild13Fixture.current?.initialTab ?? TellBuild13Fixture.snapTab ?? .verlauf
    @State private var searchText = ""
    @State private var showSettingsSheet: Bool = {
        if TellBuild13Fixture.current?.opensSyncSheet == true { return true }
        return SettingsSnapshotFixture.initialPath != nil
    }()
    @State private var settingsDestinations: [TellSettingsDestination] = {
        if TellBuild13Fixture.current?.opensSyncSheet == true {
            return [.deviceSync(showWords: true)]
        }
        return SettingsSnapshotFixture.initialPath ?? []
    }()
    @State private var setupMonitor = KeyboardSetupMonitor()
    @State private var keyboardSpeech = KeyboardSpeechPreparation()
    @State private var onboardingStep = OnboardingProgress.launchStep
    @State private var intro = TellIntroChecklist()
    /// Whether Tell went to the background, so only a real return starts the keyboard's check over.
    @State private var keyboardCheckWasInBackground = false

    @ScaledMetric(relativeTo: .title3) private var headerMarkSize: CGFloat = 22
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Each touch on the handoff screen; the voice draws at full rate again.
    @State private var handoffTouches = 0
    private let handoffRibbonHeight: CGFloat = 196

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
            } else if onboardingStep != nil {
                OnboardingView(
                    dictation: dictation,
                    monitor: setupMonitor,
                    keyboardSpeech: keyboardSpeech,
                    step: $onboardingStep,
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
        .animation(HexMotion.reducedFade, value: onboardingStep == nil)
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
            Tab("History", systemImage: "clock", value: TellTab.verlauf) {
                TellVerlaufView(
                    dictation: dictation,
                    companion: companion,
                    setupMonitor: setupMonitor,
                    keyboardSpeech: keyboardSpeech,
                    onOpenSetup: { showSetup = true },
                    onOpenSettings: { openSettings() },
                    intro: intro,
                    onIntro: openIntroStation
                )
                .environment(\.keyboardSetupPresented, $showSetup)
                .modifier(TellRunningMeetingBar(recorder: meetingRecorder) { selectedTab = .meetings })
            }

            Tab("Meetings", systemImage: "person.2", value: TellTab.meetings) {
                TellMeetingsView(
                    dictation: dictation,
                    companion: companion,
                    meetingRecorder: meetingRecorder,
                    onOpenSettings: { openSettings() }
                )
            }

            Tab("Words", systemImage: "character.book.closed", value: TellTab.woerter) {
                TellWordsView(
                    companion: companion,
                    onOpenSettings: { openSettings() }
                )
                .modifier(TellRunningMeetingBar(recorder: meetingRecorder) { selectedTab = .meetings })
            }

            Tab("Search", systemImage: "magnifyingglass", value: TellTab.suche, role: .search) {
                TellSearchView(
                    companion: companion,
                    searchText: $searchText,
                    onOpenSettings: { openSettings() }
                )
                .modifier(TellRunningMeetingBar(recorder: meetingRecorder) { selectedTab = .meetings })
            }
        }
        .tint(HexTheme.textBase)
        .onChange(of: openPage.wrappedValue, initial: true) { _, path in
            guard let path else { return }
            openSettings(path)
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
                onRepeatOnboarding: {
                    OnboardingProgress.save(.speak)
                    onboardingStep = .speak
                },
                onShowIntro: {
                    intro.reopen()
                    showSettingsSheet = false
                    selectedTab = .verlauf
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

    /// „Tell kennenlernen“: each station leads straight to the real feature.
    private func openIntroStation(_ station: TellIntroStation) {
        switch station {
        case .words:
            selectedTab = .woerter
        case .meetings:
            selectedTab = .meetings
        case .style:
            openSettings()
        case .devices:
            openSettings([.deviceSync(showWords: false)])
        }
    }

    private func openSettings(_ path: [TellSettingsDestination] = []) {
        settingsDestinations = path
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
            // At rest (instant start on) the voice lies still: no frames are drawn.
            let showScope = handoffScopePhase != .hidden || (mode == .idle && dictation.keyboardSessionEnabled)
            let showRecordingControls = mode == .recording
            let showFailedRetry = mode == .failed
            let showPreparing = mode == .preparing
            let status = handoffStatusLine
            let showHomeSwipeCue = hasHomeIndicator && (showRecordingControls || dictation.keyboardSessionEnabled)

            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 9) {
                        TellMarkView(size: headerMarkSize, color: TellTheme.textBase)

                        Text("Tell")
                            .font(.title3.weight(.semibold))
                            .tracking(-0.2)
                            .foregroundStyle(HexTheme.textBase)

                        Spacer()

                        Button {
                            openedFromKeyboard = false
                        } label: {
                            Text("Settings")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(HexTheme.textMuted)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .frame(minHeight: 30)
                                .background(TellTheme.surfaceMuted, in: Capsule())
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    // The stage: Tell's voice is the centre, time and Done sit beneath it.
                    VStack(spacing: 14) {
                        Text(status ?? " ")
                            .font(.body.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .frame(minHeight: 28)
                            .hexTrayReveal(!showRecordingControls && status != nil, reduceMotion: reduceMotion, offsetY: 2)

                        ZStack {
                            TellVoiceRibbon(phase: handoffRibbonPhase, meter: { dictation.loudnessDB },
                                            interaction: handoffTouches)
                                .frame(height: handoffRibbonHeight)
                                // Calm air at both display edges for the outer lenses; the bar's
                                // capsule in the History keeps its own width.
                                .padding(.horizontal, TellHandoffWaveLayout.padding(pageMargin: HexTheme.pageMargin))
                                .hexControlReveal(showScope, reduceMotion: reduceMotion, scale: 1, blur: 0)

                            VStack(spacing: 12) {
                                ProgressView(value: dictation.modelPreparation.fractionCompleted)
                                    .tint(HexTheme.textBase)
                                    .frame(maxWidth: 200)
                                    .hexControlReveal(showPreparing, reduceMotion: reduceMotion, scale: 0.96, blur: 2.0)

                                Button("Try again") {
                                    withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                                        dictation.prepareModel()
                                    }
                                }
                                .font(.body.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 6)
                                .frame(minHeight: 44)
                                .background(TellTheme.surfaceStrong, in: Capsule())
                                .contentShape(Rectangle())
                                .buttonStyle(.plain)
                                .hexControlReveal(showFailedRetry, reduceMotion: reduceMotion, scale: 0.94, blur: 2.5)
                            }
                            .hexControlReveal(showPreparing || showFailedRetry, reduceMotion: reduceMotion, scale: 0.96, blur: 2.5)
                        }
                        .frame(minHeight: handoffRibbonHeight)

                        handoffControls
                            .hexTrayReveal(showRecordingControls, reduceMotion: reduceMotion, offsetY: 4)
                            .allowsHitTesting(showRecordingControls)
                            .accessibilityHidden(!showRecordingControls)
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
                    VStack(spacing: 6) {
                        // Readable, and pointing the way: the bar swipes right, back to the app you came from.
                        // The arrow is still; `DotSwipeCueView` moves only without Reduce Motion.
                        HStack(spacing: 6) {
                            Text("Swipe the bar to the right to go back")
                            Image(systemName: "arrow.right")
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, HexTheme.pageMargin)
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
        .background { TellVoiceBackdrop(center: UnitPoint(x: 0.5, y: 0.5)).ignoresSafeArea() }
        // Any touch wakes the voice to its full frame rate again (`TellVoiceSilk.calmAfter`).
        .simultaneousGesture(TapGesture().onEnded { handoffTouches &+= 1 })
        .persistentSystemOverlays(.hidden)
    }

    // MARK: - Pieces

    private var handoffRibbonPhase: TellVoiceRibbon.Phase {
        switch dictation.phase {
        case .recording: .live
        case .transcribing: .released
        default: .resting
        }
    }

    /// Cancel, time, Done: one row, as on the History recorder. At accessibility
    /// sizes the time moves above the two buttons.
    private var handoffControls: some View {
        let clock = AppRecordingClockLabel(dictation: dictation, font: .title2.weight(.medium))
            .accessibilityLabel("Recording")
            .accessibilityValue(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
        let cancel = Button {
            withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                dictation.cancelCurrentJob()
            }
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .frame(width: 56, height: 56)
                .background(TellTheme.surfaceMuted, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel")
        let done = Button {
            withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                dictation.finishRecording()
            }
        } label: {
            Text("Done")
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(HexTheme.textContrast)
                .padding(.horizontal, 26)
                .frame(minWidth: 108, minHeight: 56)
                .background(HexTheme.bgContrast, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        return Group {
            if typeSize.isAccessibilitySize {
                VStack(spacing: 16) {
                    clock
                    HStack(spacing: 16) { cancel; done }
                }
            } else {
                HStack(spacing: 0) {
                    cancel
                    Spacer(minLength: 12)
                    clock
                    Spacer(minLength: 12)
                    done
                }
                .padding(.horizontal, 8)
            }
        }
    }

    private var handoffStatusLine: String? {
        if let notice = dictation.handoffNotice {
            return notice
        }
        switch dictation.phase {
        case .failed(let message):
            return message
        case .requestingPermission:
            return String(localized: "Allow microphone access")
        case .preparingModel:
            return dictation.modelPreparation.detail
        case .transcribing:
            return String(localized: "Transcribing…")
        case .ready where dictation.keyboardSessionEnabled:
            return String(localized: "Ready")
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

/// A running meeting stays in sight on every other tab: one compact bar just above the tab bar, one tap back.
struct TellRunningMeetingBar: ViewModifier {
    let recorder: TellMeetingRecorder
    let onOpen: () -> Void

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if recorder.isMeetingActive {
                Button(action: onOpen) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(recorder.isInterrupted ? Color.orange : HexTheme.warmMic)
                            .frame(width: 9, height: 9)
                            .accessibilityHidden(true)
                        Text(recorder.isInterrupted ? String(localized: "Recording paused") : String(localized: "Meeting is recording"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(HexTheme.formatClock(recorder.elapsedSeconds))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(HexTheme.textMuted)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(HexTheme.textMuted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(HexTheme.bgBase, in: Capsule())
                    .overlay(Capsule().stroke(HexTheme.borderWeak, lineWidth: 0.5))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
                .accessibilityHint(Text("Opens the running meeting."))
                .accessibilityIdentifier("running-meeting-bar")
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}
