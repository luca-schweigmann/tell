import SwiftUI
import UIKit

/// Tell's 3-step iOS 27 Liquid Glass onboarding: speak, keyboard, practice. „Später“ always ends it.
/// Zero blind splash delay, zero passive cartoons, zero blocking model-wait screens.
struct OnboardingView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let dictation: DictationController
    let monitor: KeyboardSetupMonitor
    let keyboardSpeech: KeyboardSpeechPreparation
    @Binding var step: OnboardingStep?
    var companion: TellCompanionStore = .shared
    var onOpen: (OnboardingDestination) -> Void = { _ in }

    @State private var machine: OnboardingStateMachine

    init(
        dictation: DictationController,
        monitor: KeyboardSetupMonitor,
        keyboardSpeech: KeyboardSpeechPreparation,
        step: Binding<OnboardingStep?>,
        companion: TellCompanionStore = .shared,
        onOpen: @escaping (OnboardingDestination) -> Void = { _ in }
    ) {
        self.dictation = dictation
        self.monitor = monitor
        self.keyboardSpeech = keyboardSpeech
        self._step = step
        self.companion = companion
        self.onOpen = onOpen

        let initialStep = step.wrappedValue ?? .speak
        let isTryDone = OnboardingFixture.current?.showsHit == true
        let isTryOff = OnboardingFixture.current == .tryOff
        let initial = OnboardingStateMachine(
            initialStep: initialStep,
            microphoneGranted: monitor.microphone == .granted,
            microphoneDenied: monitor.microphone == .denied,
            fullAccess: monitor.fullAccess,
            practiceText: isTryDone ? String(localized: String.LocalizationValue(OnboardingCopy.suggestionSentenceKey)) : "",
            practiceDictated: isTryDone,
            practiceKeyboardShown: isTryDone,
            practiceFullAccessTimedOut: isTryOff
        )
        switch OnboardingFixture.current {
        case .personal, .result, .demo, .preferences:
            initial.completeFirstSpeak(transcript: String(localized: String.LocalizationValue(OnboardingCopy.personalSampleKey)))
        case .transcribing: initial.beginTranscribing()
        case .failed: initial.failFirstSpeak()
        case .listening: initial.beginListening()
        default: break
        }
        self._machine = State(initialValue: initial)
    }

    var body: some View {
        ZStack {
            switch machine.step {
            case .speak:
                OnboardingSpeakScreen(
                    machine: machine,
                    dictation: dictation,
                    monitor: monitor,
                    companion: companion,
                    onContinue: advanceFromSpeak
                )
                .transition(stepTransition)

            case .keyboard:
                OnboardingKeyboardScreen(
                    machine: machine,
                    monitor: monitor,
                    onLater: later,
                    onConfirmed: {
                        machine.advanceFromKeyboardConfirmed()
                        syncBoundStep()
                    }
                )
                .transition(stepTransition)

            case .practice:
                OnboardingPracticeScreen(
                    machine: machine,
                    monitor: monitor,
                    companion: companion,
                    onLater: later,
                    onFinish: finish
                )
                .transition(stepTransition)
            }
        }
        .frame(maxWidth: 500)
        .clipped()
        .padding(.horizontal, HexTheme.pageMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if machine.step == .speak {
                TellVoiceBackdrop().ignoresSafeArea()
            }
        }
        .task {
            while !Task.isCancelled {
                monitor.refresh()
                machine.syncMicrophoneStatus(
                    granted: monitor.microphone == .granted,
                    denied: monitor.microphone == .denied
                )
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            monitor.refresh()
            machine.syncMicrophoneStatus(
                granted: monitor.microphone == .granted,
                denied: monitor.microphone == .denied
            )
            if machine.step == .keyboard {
                machine.returnedFromSettingsOnKeyboard(keyboardAdded: monitor.keyboardAdded == true)
            }
        }
        .onChange(of: shouldPrepareModel, initial: true) { _, shouldStart in
            if shouldStart {
                dictation.prepareModel()
            }
        }
        .onChange(of: step) { _, externalStep in
            if let externalStep, externalStep != machine.step {
                withAnimation(reduceMotion ? HexMotion.reducedFade : OnboardingMotion.enter) {
                    machine.move(to: externalStep)
                }
            }
        }
        .task { await runTourIfNeeded() }
    }

    /// Background on-device Apple Speech preparation runs quietly without ever blocking onboarding.
    private var shouldPrepareModel: Bool {
        guard !OnboardingFixture.isSnapshot,
              scenePhase == .active,
              dictation.engine != .undecided,
              !dictation.isModelReady,
              dictation.phase == .modelRequired
        else {
            return false
        }
        return dictation.engineDownloads || monitor.microphone == .granted
    }

    private var stepTransition: AnyTransition {
        reduceMotion ? .identity : .push(from: .trailing).animation(OnboardingMotion.enter)
    }

    private func cancelActiveRecordingIfNeeded() {
        if dictation.phase == .recording || dictation.phase == .requestingPermission {
            dictation.cancelCurrentJob()
        }
    }

    private func advanceFromSpeak() {
        machine.advanceFromSpeak(
            microphoneGranted: monitor.microphone == .granted,
            keyboardReady: monitor.keyboardReady && monitor.fullAccess == .on
        )
        syncBoundStep()
    }

    /// One „Später“ on any step: straight to History, no extra page in between.
    private func later() {
        machine.later()
        finish()
    }

    private func syncBoundStep() {
        let target = machine.step
        OnboardingProgress.save(target)
        withAnimation(reduceMotion ? HexMotion.reducedFade : OnboardingMotion.enter) {
            step = target
        }
    }

    private func finish() {
        cancelActiveRecordingIfNeeded()
        OnboardingProgress.complete()
        withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
            step = nil
        }
    }

    private func runTourIfNeeded() async {
        guard OnboardingFixture.current == .tour else { return }
        typealias Tour = OnboardingFixture.Tour
        if Tour.start == nil {
            Tour.start = Date().addingTimeInterval(Tour.leadIn)
        }
        while !Task.isCancelled {
            let t = Tour.elapsed
            monitor.refresh()
            if t >= Tour.done {
                finish()
                return
            } else if t >= Tour.text, machine.step == .practice, !machine.practiceDictated {
                machine.practiceText += " " + String(localized: String.LocalizationValue(OnboardingCopy.suggestionSentenceKey))
                machine.notePracticeDictationInserted(resultID: "tour-\(UUID().uuidString)")
            } else if t >= Tour.toPractice, machine.step == .keyboard {
                machine.advanceFromKeyboardConfirmed()
                syncBoundStep()
            } else if t >= Tour.toPreferences, machine.step == .speak {
                machine.advanceFromSpeak(microphoneGranted: true)
                syncBoundStep()
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

// MARK: - Screen 1: "Sprich einfach."

private struct OnboardingSpeakScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @Bindable var machine: OnboardingStateMachine
    let dictation: DictationController
    let monitor: KeyboardSetupMonitor
    let companion: TellCompanionStore
    let onContinue: () -> Void

    @State private var attempt: UInt64?
    @State private var sawActiveCapture = false
    @State private var styleChoice: OnboardingStyleChoice
    @State private var languageChoice: OnboardingLanguageChoice
    @State private var tappedWord: TappedWord?
    @State private var selectionTrigger = 0

    private struct TappedWord: Identifiable {
        let index: Int
        let word: String
        var id: Int { index }
    }

    init(
        machine: OnboardingStateMachine,
        dictation: DictationController,
        monitor: KeyboardSetupMonitor,
        companion: TellCompanionStore,
        onContinue: @escaping () -> Void
    ) {
        self.machine = machine
        self.dictation = dictation
        self.monitor = monitor
        self.companion = companion
        self.onContinue = onContinue
        self._styleChoice = State(initialValue: OnboardingStyleChoice(style: dictation.style) ?? .polished)
        let storedLanguage = OnboardingFixture.isSnapshot ? nil : dictation.dictationLanguage
        self._languageChoice = State(initialValue: OnboardingLanguageChoice(dictationLanguage: storedLanguage))
    }

    private var formattingLanguage: String? {
        languageChoice.dictationLanguageIdentifier ?? dictation.transcriptionLanguageID
    }

    /// The user's own sentence in the picked style. Never swapped for a canned example.
    private var shownSentence: String? {
        machine.firstSentence.map { styleChoice.version(of: $0, language: formattingLanguage) }
    }

    private var shownPhase: FirstSpeakPhase {
        shownSentence.map(FirstSpeakPhase.result) ?? machine.firstSpeak
    }

    private var waiting: Bool {
        machine.firstSpeak == .ready && !dictation.isModelReady && dictation.phase == .preparingModel
    }

    private var showSkip: Bool {
        switch machine.firstSpeak {
        case .needsMic, .result, .listening: false
        case .ready: !waiting
        default: true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            OnboardingTopBar(
                activeSegment: OnboardingStep.speak.progressIndex,
                trailingTitle: showSkip ? LocalizedStringKey(OnboardingCopy.skipKey) : nil,
                trailingAction: showSkip ? {
                    if let attempt { dictation.dismissOnboardingFailure(for: attempt) }
                    onContinue()
                } : nil
            )

            ScrollView {
                VStack(spacing: 24) {
                    voice
                    content
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 20)
            }
            .onboardingScrollEdge()

            VStack(spacing: 8) {
                primaryAction
                if case .result = machine.firstSpeak {
                    OnboardingQuietButton(
                        title: LocalizedStringKey(OnboardingCopy.speakAgainKey),
                        action: startListening
                    )
                    .accessibilityIdentifier("onboarding-speak-again")
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: machine.firstSpeak)
        .onChange(of: dictation.phase) { _, phase in
            handleDictationPhaseChange(phase)
        }
        .sensoryFeedback(.selection, trigger: selectionTrigger) { _, _ in TellMomentFeedback.haptics }
        .sheet(item: $tappedWord) { tapped in
            TellWordFixSheet(companion: companion, heard: tapped.word) { written in
                guard let sentence = shownSentence else { return }
                machine.completeFirstSpeak(transcript: TellWordFix.replacingWord(at: tapped.index, in: sentence, with: written))
            }
        }
        .onChange(of: shownSentence, initial: true) { _, sentence in
            if let sentence { machine.chooseSentence(sentence) }
        }
    }

    private var voice: some View {
        TellVoiceStage(
            phase: shownPhase,
            meter: { dictation.loudnessDB },
            onTapWord: shownSentence.map { sentence in
                { index in
                    let words = TellWordFix.words(in: sentence)
                    guard words.indices.contains(index) else { return }
                    tappedWord = TappedWord(index: index, word: words[index].word)
                }
            }
        )
    }

    /// Compact switchers under the sentence: „Ausformuliert ⌄ · Deutsch ⌄“.
    private var switchers: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(OnboardingStyleChoice.allCases, id: \.self) { choice in
                    Button { selectStyle(choice) } label: {
                        if styleChoice == choice {
                            Label(LocalizedStringKey(choice.titleKey), systemImage: "checkmark")
                        } else {
                            Text(LocalizedStringKey(choice.titleKey))
                        }
                    }
                    .accessibilityIdentifier("onboarding-style-\(choice.rawValue)")
                }
            } label: {
                switcherLabel(LocalizedStringKey(styleChoice.titleKey))
            }
            .accessibilityIdentifier("onboarding-style-menu")
            Text(verbatim: "·").accessibilityHidden(true)
            Menu {
                ForEach(OnboardingLanguageChoice.allCases, id: \.self) { choice in
                    Button { selectLanguage(choice) } label: {
                        if languageChoice == choice {
                            Label(LocalizedStringKey(choice.localizationKey), systemImage: "checkmark")
                        } else {
                            Text(LocalizedStringKey(choice.localizationKey))
                        }
                    }
                    .accessibilityIdentifier("onboarding-lang-\(choice.rawValue)")
                }
            } label: {
                switcherLabel(LocalizedStringKey(languageChoice.localizationKey))
            }
            .accessibilityLabel(Text(LocalizedStringKey(OnboardingCopy.languageSectionKey)))
            .accessibilityIdentifier("onboarding-language-menu")
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(HexTheme.textMuted)
    }

    private func switcherLabel(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func selectStyle(_ choice: OnboardingStyleChoice) {
        guard styleChoice != choice else { return }
        styleChoice = choice
        selectionTrigger += 1
        guard !OnboardingFixture.isSnapshot else { return }
        dictation.setStyle(choice.dictationStyle)
    }

    private func selectLanguage(_ choice: OnboardingLanguageChoice) {
        guard languageChoice != choice else { return }
        languageChoice = choice
        selectionTrigger += 1
        guard !OnboardingFixture.isSnapshot else { return }
        dictation.setDictationLanguage(choice.dictationLanguageIdentifier)
    }

    @ViewBuilder private var content: some View {
        switch machine.firstSpeak {
        case .result(let sentence):
            VStack(spacing: 6) {
                switchers
                if styleChoice.soundsLikeAnother(sentence, language: formattingLanguage) {
                    Text(LocalizedStringKey(OnboardingCopy.soundsSameKey))
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .accessibilityIdentifier("onboarding-sounds-same")
                }
                Text(LocalizedStringKey(OnboardingCopy.recognizedLocallyKey))
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                Text(LocalizedStringKey(OnboardingCopy.tapWordHintKey))
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
            }
            .transition(reduceMotion ? .opacity : .opacity.animation(.easeIn(duration: 0.14).delay(0.22)))
        case .transcribing:
            // The system label grey reads at 3.4:1 on the warm ground; the text keeps Tell's muted tone.
            HStack(spacing: 10) {
                ProgressView().tint(HexTheme.textMuted)
                Text(LocalizedStringKey(OnboardingCopy.recognizingKey))
                    .foregroundStyle(HexTheme.textMuted)
            }
            .accessibilityElement(children: .combine)
            .transition(reduceMotion ? .opacity : .opacity.animation(.easeIn(duration: 0.12).delay(0.18)))
        case .micDenied:
            OnboardingTitle(LocalizedStringKey(OnboardingCopy.micDeniedTitleKey))
            Text(LocalizedStringKey(OnboardingCopy.micDeniedBodyKey))
        case .failed, .silent:
            OnboardingTitle(LocalizedStringKey(machine.firstSpeak == .failed ? OnboardingCopy.failedKey : OnboardingCopy.silentHintKey))
        default:
            Text(LocalizedStringKey(OnboardingCopy.speakHeadlineKey))
                .font(.largeTitle.weight(.bold))
                .tracking(-1.1)
                .foregroundStyle(HexTheme.textBase)
                .fixedSize(horizontal: false, vertical: true)
            if machine.firstSpeak == .needsMic {
                // The example sentence is visible before iOS asks for the microphone.
                VStack(spacing: 6) {
                    Text(LocalizedStringKey(OnboardingCopy.trySayingLabelKey)).foregroundStyle(HexTheme.textMuted)
                    Text(LocalizedStringKey(OnboardingCopy.suggestionSentenceKey)).font(.title3)
                        .accessibilityIdentifier("onboarding-example-sentence")
                }
                Text(LocalizedStringKey(OnboardingCopy.speakSubcopyKey))
                    .foregroundStyle(HexTheme.textMuted)
            } else if waiting {
                Text(LocalizedStringKey(OnboardingCopy.preparingKey)).font(.headline)
                Text(LocalizedStringKey(OnboardingCopy.waitHintKey)).foregroundStyle(HexTheme.textMuted)
            } else {
                VStack(spacing: 6) {
                    Text(LocalizedStringKey(OnboardingCopy.trySayingLabelKey)).foregroundStyle(HexTheme.textMuted)
                    Text(LocalizedStringKey(OnboardingCopy.suggestionSentenceKey)).font(.title3)
                }
            }
        }
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch machine.firstSpeak {
        case .needsMic:
            // App Review 5.1.1(iv): never say "Allow" before Apple's system prompt.
            OnboardingGlassPrimaryButton(
                title: LocalizedStringKey(OnboardingCopy.continueKey),
                action: requestMicrophoneAndListen
            )
            .accessibilityIdentifier("onboarding-speak-continue")

        case .ready where waiting:
            OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.continueKey), action: onContinue)
                .accessibilityIdentifier("onboarding-waiting-continue")

        case .ready, .silent, .failed:
            OnboardingGlassPrimaryButton(
                title: LocalizedStringKey(machine.firstSpeak == .failed ? OnboardingCopy.retryKey : OnboardingCopy.speakKey),
                action: startListening
            )
            .accessibilityIdentifier("onboarding-speak-start")

        case .listening:
            OnboardingGlassPrimaryButton(
                title: LocalizedStringKey(OnboardingCopy.doneKey),
                tint: Color(uiColor: TellRecordingCapsule.action),
                foreground: .white,
                action: finishListening
            )
            .accessibilityIdentifier("onboarding-speak-done")

        case .transcribing:
            EmptyView()

        case .result:
            OnboardingGlassPrimaryButton(
                title: LocalizedStringKey(OnboardingCopy.tryOnKeyboardKey),
                action: onContinue
            )
            .accessibilityIdentifier("onboarding-speak-next")

        case .micDenied:
            OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.openSettingsKey)) {
                openSettings(openURL)
            }
            .accessibilityIdentifier("onboarding-speak-denied-continue")
        }
    }

    private func requestMicrophoneAndListen() {
        guard !OnboardingFixture.isSnapshot else {
            machine.microphonePromptFinished(granted: true)
            return
        }
        monitor.requestMicrophone {
            let granted = monitor.microphone == .granted
            machine.microphonePromptFinished(granted: granted)
            if granted {
                beginDictationCapture()
            }
        }
    }

    private func startListening() {
        if monitor.microphone == .denied {
            machine.syncMicrophoneStatus(granted: false, denied: true)
            return
        }
        if monitor.microphone == .undetermined {
            requestMicrophoneAndListen()
            return
        }
        machine.retryFirstSpeak(microphoneGranted: true, microphoneDenied: false)
        beginDictationCapture()
    }

    private func beginDictationCapture() {
        guard !OnboardingFixture.isSnapshot else { return }
        if dictation.primaryActionPreparesModel, dictation.engine != .undecided {
            dictation.prepareModel()
        }
        sawActiveCapture = true
        dictation.transcript = ""
        dictation.startRecording()
        attempt = dictation.attemptID
    }

    private func finishListening() {
        guard !OnboardingFixture.isSnapshot else {
            machine.completeFirstSpeak(transcript: String(localized: String.LocalizationValue(OnboardingCopy.suggestionSentenceKey)))
            return
        }
        machine.beginTranscribing()
        dictation.finishRecording()
    }

    private func handleDictationPhaseChange(_ phase: DictationController.Phase) {
        switch phase {
        case .recording:
            sawActiveCapture = true
            if machine.firstSpeak != .listening {
                machine.beginListening()
            }
        case .transcribing:
            sawActiveCapture = true
            if machine.firstSpeak != .transcribing {
                machine.beginTranscribing()
            }
        case .requestingPermission:
            sawActiveCapture = true
        case .ready, .modelRequired, .preparingModel, .failed:
            guard sawActiveCapture,
                  machine.firstSpeak == .listening || machine.firstSpeak == .transcribing
            else {
                return
            }
            sawActiveCapture = false
            monitor.refresh()
            if monitor.microphone == .denied {
                machine.syncMicrophoneStatus(granted: false, denied: true)
                return
            }
            if case .failed = phase, dictation.transcript.isEmpty {
                machine.failFirstSpeak()
                return
            }
            machine.completeFirstSpeak(transcript: dictation.transcript)
        }
    }
}

// MARK: - Step 2: "Auch in deinen Nachrichten."

private struct OnboardingKeyboardScreen: View {
    @Environment(\.openURL) private var openURL
    @Bindable var machine: OnboardingStateMachine
    let monitor: KeyboardSetupMonitor
    let onLater: () -> Void
    let onConfirmed: () -> Void

    @State private var confirmedTrigger = 0

    private var guide: KeyboardGuide {
        .resolve(added: monitor.keyboardAdded, access: monitor.fullAccess)
    }

    private var shouldAutoAdvance: Bool {
        machine.canAutoAdvanceFromKeyboard(keyboardAdded: monitor.keyboardAdded == true, fullAccess: monitor.fullAccess)
    }

    private var keyboardListMissing: Bool {
        machine.keyboardReturnedWithoutAdding || OnboardingFixture.current == .returned
    }

    private var actions: OnboardingKeyboardActions {
        .resolve(guide: guide, openedSettings: machine.openedSettingsOnKeyboardScreen)
    }

    private func openKeyboardSettings() {
        machine.markOpenedSettingsFromKeyboard()
        openSettings(openURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            OnboardingTopBar(
                activeSegment: OnboardingStep.keyboard.progressIndex,
                trailingTitle: LocalizedStringKey(OnboardingCopy.laterKey),
                trailingAction: onLater
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    OnboardingTitle(LocalizedStringKey(OnboardingCopy.keyboardHeadlineKey))
                        .frame(maxWidth: .infinity)
                    OnboardingKeyboardSteps(guide: guide, onOpenSettings: openKeyboardSettings)
                    if keyboardListMissing && guide == .add {
                        Text(LocalizedStringKey(OnboardingCopy.keyboardsMissingBodyKey))
                            .font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(LocalizedStringKey(OnboardingCopy.fullAccessTrustKey))
                            .font(.subheadline)
                            .foregroundStyle(HexTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            SafariSheet.present(HexLinks.privacyPolicy)
                        } label: {
                            Text(LocalizedStringKey(OnboardingCopy.whatTellStoresKey))
                                .font(.subheadline.weight(.medium))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(HexTheme.textBase)
                        .accessibilityIdentifier("onboarding-what-tell-stores")
                    }
                }
                .padding(.vertical, 20)
            }
            .onboardingScrollEdge()

            VStack(spacing: 4) {
                // Never a dead end while Full Access isn't confirmed: „Open Settings“ stays one tap
                // away, as the main action or quietly under „Continue to try“.
                switch actions.primary {
                case .continueToTry:
                    OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.continueToTryKey), action: onConfirmed)
                        .accessibilityIdentifier("onboarding-keyboard-continue")
                case .openSettings:
                    OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.openSettingsKey), action: openKeyboardSettings)
                        .accessibilityIdentifier("onboarding-keyboard-open-settings")
                }
                switch actions.secondary {
                case .continueToTry:
                    OnboardingQuietButton(title: LocalizedStringKey(OnboardingCopy.continueToTryKey), action: onConfirmed)
                        .accessibilityIdentifier("onboarding-keyboard-continue-secondary")
                case .openSettings:
                    OnboardingQuietButton(title: LocalizedStringKey(OnboardingCopy.openSettingsKey), action: openKeyboardSettings)
                        .accessibilityIdentifier("onboarding-keyboard-open-settings-secondary")
                case nil:
                    EmptyView()
                }
                if keyboardListMissing && guide == .add {
                    // No dead end when Settings hides the keyboard list: the field here shows what works.
                    OnboardingQuietButton(title: LocalizedStringKey(OnboardingCopy.testHereKey), action: onConfirmed)
                        .accessibilityIdentifier("onboarding-keyboard-test-here")
                }
            }
            .padding(.vertical, 12)
        }
        .onAppear {
            if machine.openedSettingsOnKeyboardScreen {
                machine.returnedFromSettingsOnKeyboard(keyboardAdded: monitor.keyboardAdded == true)
            }
        }
        .sensoryFeedback(.success, trigger: confirmedTrigger) { _, _ in TellMomentFeedback.haptics }
        .task(id: shouldAutoAdvance) {
            // Confirmed Full Access, or back from Settings with Tell listed: the practice step
            // checks Full Access in a real field, so nobody waits here on a grey ③.
            guard shouldAutoAdvance, OnboardingFixture.autoAdvances else { return }
            confirmedTrigger += 1
            try? await Task.sleep(for: OnboardingStateMachine.keyboardAdvanceDelay)
            guard !Task.isCancelled, shouldAutoAdvance else { return }
            onConfirmed()
        }
    }
}

/// ① Tastaturen öffnen ② Tell einschalten ③ Vollen Zugriff erlauben. A static list, no animation:
/// a step shows a check only when iOS reported it, and access that can't be known yet says so.
private struct OnboardingKeyboardSteps: View {
    let guide: KeyboardGuide
    /// Every open row is a way to Settings, so the list itself is never a dead end.
    let onOpenSettings: () -> Void

    private static let keys = [
        OnboardingCopy.openKeyboardsStepKey,
        OnboardingCopy.turnOnTellStepKey,
        OnboardingCopy.allowFullAccessKey,
    ]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Self.keys.indices, id: \.self) { index in
                if index > 0 { Divider().padding(.leading, 52) }
                row(index)
            }
        }
        .background(HexTheme.bgBase, in: .rect(cornerRadius: HexTheme.cardRadius))
        .accessibilityIdentifier("onboarding-keyboard-steps")
    }

    @ViewBuilder
    private func row(_ index: Int) -> some View {
        if guide.rowOpensSettings(index) {
            Button(action: onOpenSettings) {
                rowContent(index, opens: true)
            }
            .buttonStyle(OnboardingPressStyle())
            .accessibilityHint(Text(LocalizedStringKey(OnboardingCopy.openSettingsKey)))
            .accessibilityIdentifier("onboarding-keyboard-step-\(index + 1)")
        } else {
            rowContent(index, opens: false)
        }
    }

    private func rowContent(_ index: Int, opens: Bool) -> some View {
        let done = index < guide.completed
        let checkedLater = index == 2 && guide.accessRow == .checkedWhenTrying
        return HStack(spacing: 12) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(HexTheme.warmMic)
                } else {
                    Text(verbatim: String(index + 1))
                        .font(.subheadline.bold().monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: 26, height: 26)
                        .overlay(Circle().strokeBorder(HexTheme.textMuted.opacity(0.5), lineWidth: 1))
                }
            }
            .frame(width: 28)
            .accessibilityHidden(true)
            Text(LocalizedStringKey(Self.keys[index]))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if checkedLater {
                Text("Checked when you try it")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if opens {
                // A quiet hint that the row leaves for iOS Settings, as on the Help page.
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HexTheme.textFaint)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(HexTheme.textBase)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(done ? .isSelected : [])
    }
}

// MARK: - Step 3: "Auf deiner Tastatur"

private struct OnboardingPracticeScreen: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var machine: OnboardingStateMachine
    let monitor: KeyboardSetupMonitor
    let companion: TellCompanionStore
    let onLater: () -> Void
    let onFinish: () -> Void

    @FocusState private var fieldFocused: Bool
    @State private var keyboardActivity = 0
    @State private var showsCorrectionSheet = OnboardingFixture.current == .word
    @State private var hitTrigger = OnboardingFixture.current?.showsHit == true ? -1 : 0
    @State private var copyCount = 0
    /// The hit line under "Hit." waits until the sentence card has settled, so the card never slides over it.
    @State private var hitCopyShown = OnboardingFixture.current?.showsHit == true

    private var isHit: Bool {
        if case .hit = machine.practiceGuidance { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            OnboardingTopBar(
                activeSegment: isHit ? nil : OnboardingStep.practice.progressIndex,
                trailingTitle: isHit ? nil : LocalizedStringKey(OnboardingCopy.laterKey),
                trailingAction: isHit ? nil : onLater
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                        .frame(maxWidth: .infinity)

                    // The field always stays, also while Full Access is unclear.
                    TextField(
                        LocalizedStringKey(OnboardingCopy.practicePlaceholderKey),
                        text: $machine.practiceText,
                        prompt: Text(LocalizedStringKey(OnboardingCopy.practicePlaceholderKey)).foregroundStyle(HexTheme.textMuted),
                        axis: .vertical
                    )
                    .font(.title3)
                    .focused($fieldFocused)
                    .lineLimit(3...6)
                    .padding(16)
                    .background(HexTheme.bgBase, in: .rect(cornerRadius: HexTheme.cardRadius))
                    .accessibilityIdentifier("onboarding-practice-field")

                    if !isHit {
                        guidance
                            // Leaves at once: the moving sentence card must not pass over a fading hint.
                            .transition(.asymmetric(insertion: .opacity, removal: .identity))
                    }

                    if machine.practiceShowsSettingsLink {
                        // The safety net: until iOS confirms Full Access, Settings is one tap away
                        // under every hint, also before Tell's silent keyboard is recognised.
                        Button {
                            openSettings(openURL)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "gearshape")
                                    .font(.footnote.weight(.medium))
                                    .accessibilityHidden(true)
                                Text(LocalizedStringKey(OnboardingCopy.openFullAccessSettingsKey))
                                    .font(.subheadline.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HexTheme.textFaint)
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(HexTheme.textMuted)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OnboardingPressStyle())
                        .accessibilityIdentifier("onboarding-practice-full-access-link")
                        .transition(.opacity)
                    }

                    if isHit {
                        Button {
                            showsCorrectionSheet = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "character.book.closed")
                                    .font(.footnote.weight(.medium))
                                Text(LocalizedStringKey(OnboardingCopy.wordCorrectionChipKey))
                                    .font(.subheadline.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HexTheme.textFaint)
                            }
                            .foregroundStyle(HexTheme.textMuted)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(OnboardingPressStyle())
                        .accessibilityIdentifier("onboarding-word-correction-chip")
                        .transition(.opacity)
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            .onboardingScrollEdge()

            if machine.practiceGuidance == .enableFullAccess && !isHit {
                // Anchored like every other step's main action, not floating in the middle.
                OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.openSettingsKey)) {
                    openSettings(openURL)
                }
                .accessibilityIdentifier("onboarding-practice-open-settings")
                .padding(.vertical, 12)
            }
            if isHit {
                VStack(spacing: 4) {
                    OnboardingGlassPrimaryButton(
                        title: LocalizedStringKey(OnboardingCopy.doneKey),
                        action: onFinish
                    )
                    .accessibilityIdentifier("onboarding-practice-finish")
                    OnboardingQuietButton(title: LocalizedStringKey(OnboardingCopy.copyMessageKey)) {
                        UIPasteboard.general.string = machine.practiceText.trimmingCharacters(in: .whitespacesAndNewlines)
                        copyCount += 1
                    }
                    .accessibilityIdentifier("onboarding-practice-copy")
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: isHit)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: machine.practiceGuidance == .enableFullAccess)
        .tellCopiedFeedback(copyCount) { $0 > 0 }
        .sheet(isPresented: $showsCorrectionSheet) {
            OnboardingWordCorrectionSheet(companion: companion)
        }
        .task {
            monitor.refresh()
            if !OnboardingFixture.isSnapshot { machine.beginPracticeCheck() }
            machine.updatePracticeEnvironment(
                fullAccess: monitor.fullAccess,
                keyboardShown: KeyboardBridge().isKeyboardShown()
            )
            if TellMomentFixture.name == "onboarding-moment-hit" {
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled else { return }
                machine.practiceText += " " + String(localized: String.LocalizationValue(OnboardingCopy.suggestionSentenceKey))
                machine.notePracticeDictationInserted(resultID: "fixture-\(UUID().uuidString)")
                return
            }
            await focusFieldSoon()
        }
        .task {
            await watchKeyboard()
        }
        .task {
            await watchSilentTellKeyboard()
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextInputMode.currentInputModeDidChangeNotification)) { _ in
            noteKeyboardActivity()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            keyboardActivity = 0
            machine.beginPracticeCheck()
            monitor.refresh()
            machine.updatePracticeEnvironment(
                fullAccess: monitor.fullAccess,
                keyboardShown: KeyboardBridge().isKeyboardShown()
            )
            if !fieldFocused && !isHit && OnboardingFixture.current != .tryDone {
                Task { await focusFieldSoon() }
            }
        }
        .onChange(of: monitor.fullAccess) { _, fullAccess in
            machine.updatePracticeEnvironment(
                fullAccess: fullAccess,
                keyboardShown: KeyboardBridge().isKeyboardShown()
            )
        }
        .onChange(of: machine.practiceText) { old, new in
            let shown = OnboardingFixture.isSnapshot || KeyboardBridge().isKeyboardShown()
            machine.handlePracticeTextChange(from: old, to: new, tellKeyboardShown: shown)
            if !new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                noteKeyboardActivity()
            }
        }
        .task(id: isHit) {
            guard isHit, !hitCopyShown else { return }
            if !reduceMotion {
                // Keyboard leaves and the card settles first; only then the line fades in.
                try? await Task.sleep(for: .seconds(HexMotion.settleDuration + 0.25))
                guard !Task.isCancelled else { return }
            }
            withAnimation(.easeIn(duration: 0.14)) { hitCopyShown = true }
        }
        .onChange(of: isHit) { _, nowHit in
            guard nowHit else { return }
            fieldFocused = false
            hitTrigger += 1
            // Only a real keyboard dictation marks the keyboard as activated, and History syncs at once.
            OnboardingProgress.markKeyboardActivated()
            if !OnboardingFixture.isSnapshot { companion.drainKeyboardSpool() }
            UIAccessibility.post(
                notification: .announcement,
                argument: String(localized: String.LocalizationValue(OnboardingCopy.hitHeadlineKey))
            )
        }
        .task(id: keyboardActivity) {
            guard keyboardActivity > 0, !monitor.fullAccessOn else { return }
            try? await Task.sleep(for: OnboardingStateMachine.fullAccessGrace)
            guard !Task.isCancelled, !monitor.fullAccessOn else { return }
            // The Apple keyboard never times out Full Access; only Tell's own keyboard can.
            machine.notePracticeFullAccessTimedOut(tellKeyboardShown: KeyboardBridge().isKeyboardShown())
        }
    }

    @ViewBuilder
    private var guidance: some View {
        switch machine.practiceGuidance {
        case .switchWithGlobe:
            GlobeGuidance()
        case .tapTellKey:
            Text(LocalizedStringKey(OnboardingCopy.tapTellKeyKey))
        case .keyboardSetUp:
            Text(LocalizedStringKey(OnboardingCopy.keyboardSetUpKey))
                .accessibilityIdentifier("onboarding-practice-keyboard-set-up")
        case .nothingHeard:
            Text(LocalizedStringKey(OnboardingCopy.nothingHeardKey))
                .accessibilityIdentifier("onboarding-practice-nothing-heard")
        case .enableFullAccess:
            VStack(alignment: .leading, spacing: 12) {
                Text(LocalizedStringKey(OnboardingCopy.tellActiveAllowAccessKey))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(HexTheme.textBase)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-practice-tell-active")
                // Build 45: one calm path line instead of the settings miniature, which the
                // open keyboard and the anchored „Einstellungen öffnen“ button cut in half.
                Text(LocalizedStringKey(OnboardingCopy.fullAccessPathKey))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-practice-full-access-path")
            }
        case .hit:
            EmptyView()
        }
    }

    @ViewBuilder
    private var header: some View {
        VStack(spacing: 10) {
            if isHit {
                HStack(alignment: .center, spacing: 10) {
                    TellHit(size: 58, feedback: hitTrigger == 1 ? .practice : .none,
                            arrow: hitTrigger != 0 || !machine.practiceDictated)
                        .id(hitTrigger)
                    OnboardingTitle(LocalizedStringKey(OnboardingCopy.hitHeadlineKey))
                }
                Text(LocalizedStringKey(OnboardingCopy.hitSubcopyKey))
                    .opacity(hitCopyShown ? 1 : 0)
                    .accessibilityHidden(!hitCopyShown)
                    .transition(.identity)
                    .font(.body)
                    .foregroundStyle(HexTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                OnboardingTitle(LocalizedStringKey(OnboardingCopy.practiceHeadlineKey))
                    .transition(.identity)
                Text(LocalizedStringKey(OnboardingCopy.practiceHintKey))
                    .font(.body)
                    .foregroundStyle(HexTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-practice-hint")
            }
        }
    }

    private func focusFieldSoon() async {
        guard OnboardingFixture.current != .tryDone, !isHit else { return }
        try? await Task.sleep(for: OnboardingStateMachine.practiceFocusDelay)
        guard !Task.isCancelled, !isHit else { return }
        fieldFocused = true
    }

    private func noteKeyboardActivity() {
        guard !monitor.fullAccessOn else { return }
        keyboardActivity += 1
    }

    /// Tell's keyboard without Full Access never reports (iOS blocks the shared group), so the
    /// field's own input mode decides: a silent third-party keyboard turns into the Full Access
    /// guide after `extensionWithoutReportGrace`, instead of the globe hint for ever.
    private func watchSilentTellKeyboard() async {
        guard !OnboardingFixture.isSnapshot else { return }
        let bridge = KeyboardBridge()
        while !Task.isCancelled {
            if !isHit {
                machine.notePracticeKeyboardMode(
                    extensionActive: fieldFocused && KeyboardExtensionProbe.thirdPartyKeyboardActive(),
                    tellReported: bridge.isKeyboardShown() || monitor.fullAccessOn
                )
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Polls the keyboard's reports: a new insert (each ID counts once) and an empty dictation.
    private func watchKeyboard() async {
        guard !OnboardingFixture.isSnapshot else { return }
        let bridge = KeyboardBridge()
        machine.notePracticeBaselineResult(bridge.lastInsertedResultID)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            machine.updatePracticeEnvironment(fullAccess: monitor.fullAccess, keyboardShown: bridge.isKeyboardShown())
            if let result = bridge.lastInsertedResultID {
                machine.notePracticeDictationInserted(resultID: result)
            }
            machine.notePracticeEmptyDictation(at: bridge.lastEmptyDictationAt)
        }
    }
}
