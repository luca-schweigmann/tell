@preconcurrency import AVFoundation
import AppKit
import SwiftUI

/// Fester Zustand für Offscreen-Renders (nie echte Freigaben, Geräte oder Dateien)
struct OnboardingPreview {
    var levels: [Float]? = nil
    var trial: FirstSentence.Phase? = nil
    var airPods: String? = nil
    var device: String? = nil
    var dictating = false
    var confirming = false
    var testText: String? = nil
    var testMs: Int? = nil
    var warmup: OnboardingWarmup? = nil
    var trigger: Trigger? = nil
    var appShot: Trigger? = nil
    /// Schritt 2: Notfall-Link „Tell nicht in der Liste?“ aufgeklappt
    var notListedOpen = false
    /// Schritt 2: Tell läuft aus einem gemounteten DMG (Warnung im Render)
    var diskImage = false
    /// Schritt 3: „Mauritz-Moment“ mit Eingabe (Entwurf) oder schon gemerkt
    var wordDraft: String? = nil
    var heardDraft: String? = nil
    var savedWord: String? = nil
}

/// Zustand des Onboarding-Fensters, der ein erneutes Öffnen überlebt (Schritt, AirPods-Hinweis, Maustasten-Erfassung)
@MainActor
final class OnboardingModel: ObservableObject {
    @Published var flow: OnboardingFlow
    @Published var testField = OnboardingTestField()
    /// Gesetzt, solange der AirPods-Schutz ein Bluetooth-Headset meidet
    @Published var airPodsHeadset: String?
    @Published var recordingMouse = false
    /// „Mauritz-Moment“: zuletzt gemerkter Begriff (nil = noch keiner) und ob das Speichern scheiterte
    @Published var savedWord: String?
    @Published var wordFailed = false
    var mouseRecordID: UUID?
    let preview: OnboardingPreview?

    init(step: OnboardingStep = .welcome, preview: OnboardingPreview? = nil) {
        flow = OnboardingFlow(step: step)
        self.preview = preview
        airPodsHeadset = preview?.airPods
        savedWord = preview?.savedWord
    }
}

/// Erster Start in vier Schritten (Vorbild Raycast, Wispr Flow, CleanShot X): Mikrofon mit Live-Pegel, eine Freigabe
/// mit Miniatur des echten Schalters und Auto-Weiter, Taste mit echtem Diktat im Fenster, ruhiger Abschluss. Das Sprachmodell
/// bereitet sich derweil im Hintergrund vor (Fuß links), damit das erste Diktat sofort sitzt.
struct OnboardingView: View {
    @ObservedObject var model: PermissionsModel
    @ObservedObject var state: AppState
    @ObservedObject var flow: OnboardingModel
    let onDone: () -> Void
    let onRelaunch: () -> Void

    @ObservedObject private var firstSentence: FirstSentence
    private var trial: FirstSentence.Phase { preview?.trial ?? firstSentence.phase }

    init(model: PermissionsModel, state: AppState, flow: OnboardingModel,
         onDone: @escaping () -> Void, onRelaunch: @escaping () -> Void) {
        self.model = model
        self.state = state
        self.flow = flow
        self.onDone = onDone
        self.onRelaunch = onRelaunch
        self.firstSentence = state.firstSentence
    }

    static let size = DS.Onboard.size

    @State private var forward = true
    @State private var needsRestart = false
    @State private var notListedOpen = false
    @State private var wordTerm = ""
    @State private var wordHeard = ""
    private var helpOpen: Bool { notListedOpen || model.returnedWithoutAccessibility || preview?.notListedOpen == true }
    private var isDiskImage: Bool { preview?.diskImage ?? (preview == nil && ScreenCaptureAccess.isRunningFromDiskImage) }
    @FocusState private var testFocused: Bool

    private var step: OnboardingStep { flow.flow.step }
    private var preview: OnboardingPreview? { flow.preview }
    private var micGranted: Bool { model.mic == .authorized }
    private var confirming: Bool { flow.flow.isConfirming || preview?.confirming == true }
    private var dictating: Bool { preview?.dictating ?? state.dictating }

    var body: some View {
        VStack(spacing: 0) {
            stepIndicator
            ZStack(alignment: .top) {
                content(step)
                    .id(step)
                    .transition(stepTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(DS.canvas)
        .ignoresSafeArea()
        .onAppear {
            guard preview == nil else { return }
            model.refresh()
            model.startPolling()
            state.onWarmModel()
            enter(step)
        }
        .onDisappear {
            if preview == nil {
                cancelMouseRecording()
                model.stopPolling()
                firstSentence.reset()
            }
        }
        .onChange(of: step) { _, s in enter(s) }
        .onChange(of: model.mic) { _, m in
            guard preview == nil, step == .welcome else { return }
            if m == .authorized { applyAirPodsGuard() }
            else { firstSentence.reset() }
        }
        .onChange(of: state.sttReady) { _, ready in
            guard preview == nil, step == .welcome, ready, trial == .waiting else { return }
            firstSentence.process()
        }
        .onChange(of: model.accessibility) { _, granted in observeAccessibility(granted) }
        .task(id: model.allGranted && !state.hotkeyActive) {
            needsRestart = false
            guard preview == nil, model.allGranted, !state.hotkeyActive else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { needsRestart = true }
        }
    }

    // MARK: Ablauf

    private var stepTransition: AnyTransition {
        if DS.reducedMotion { return .opacity }
        let o = DS.Onboard.stepOffset
        return .asymmetric(insertion: .offset(x: forward ? o : -o).combined(with: .opacity),
                           removal: .offset(x: forward ? -o : o).combined(with: .opacity))
    }

    private func go(_ s: OnboardingStep?) {
        guard let s else { return }
        forward = s > step
        withAnimation(DS.Motion.respecting(DS.Motion.gentle) ?? DS.Motion.fade) { flow.flow.go(to: s) }
    }

    /// Beim Betreten eines Schritts: Pegel nur in Schritt 1, Freigabe-Stand für das Auto-Weiter merken
    private func enter(_ s: OnboardingStep) {
        guard preview == nil else { return }
        if s != .key { cancelMouseRecording(); flow.testField = OnboardingTestField() }
        if s == .welcome && micGranted { applyAirPodsGuard() }   // vor dem Öffnen: AirPods nie ins Telefonprofil
        if s != .welcome { firstSentence.reset() }
        if s == .permissions { flow.flow.observe(accessibility: model.accessibility, now: Date().timeIntervalSinceReferenceDate) }
        if s == .key { testFocused = canTry }
    }

    private func cancelMouseRecording() {
        flow.mouseRecordID = nil
        if flow.recordingMouse {
            flow.recordingMouse = false
            state.onRecordTrigger(nil)
        }
    }

    private func observeAccessibility(_ granted: Bool) {
        guard preview == nil else { return }
        let began = flow.flow.observe(accessibility: granted, now: Date().timeIntervalSinceReferenceDate)
        guard began else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(OnboardingFlow.confirmDelay))
            forward = true
            withAnimation(DS.Motion.respecting(DS.Motion.gentle) ?? DS.Motion.fade) {
                _ = flow.flow.tick(now: Date().timeIntervalSinceReferenceDate)
            }
        }
    }

    /// Hinweis nur, wenn der gemeinsame AirPods-Schutz gerade wirklich ein Headset meidet
    private func applyAirPodsGuard() {
        let avoided = AirPodsGuard.avoided(preferredUID: state.settings.inputDeviceUID, systemDefault: AudioDevices.systemDefaultInput(),
                                           devices: AudioDevices.inputs(), enabled: state.settings.avoidBluetoothMic)
        flow.airPodsHeadset = avoided.map { AirPodsGuard.headsetName($0) }
    }

    // MARK: Rahmen

    /// Vier schmale Segmente in der Titelleiste: wo du bist, ohne Zahlen
    private var stepIndicator: some View {
        HStack(spacing: DS.Onboard.gapXS) {
            ForEach(OnboardingStep.allCases, id: \.self) { s in
                Capsule()
                    .fill(s == step ? Color.primary.opacity(0.72) : (s < step ? Color.primary.opacity(0.28) : DS.switchOff))
                    .frame(width: s == step ? 22 : 12, height: 3)
            }
        }
        .animation(DS.Motion.respecting(DS.Motion.gentle), value: step)
        .frame(maxWidth: .infinity)
        .frame(height: DS.Onboard.titlebar)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Schritt \(step.rawValue + 1) von \(OnboardingStep.allCases.count)")
    }

    @ViewBuilder private func content(_ s: OnboardingStep) -> some View {
        VStack(spacing: 0) {
            switch s {
            case .welcome: welcome
            case .permissions: permissions
            case .key: keyStep
            case .done: done
            }
        }
        .frame(width: DS.Onboard.column)
        .padding(.top, centered(s) ? 0 : DS.Onboard.gapL)
        // Abschluss und die eine Freigabe: ruhig in der Mitte statt oben mit leerem Rest
        .frame(maxWidth: .infinity, maxHeight: centered(s) ? .infinity : nil)
        .padding(.bottom, centered(s) ? DS.Onboard.gapL : 0)
    }

    private func centered(_ s: OnboardingStep) -> Bool { s == .done || s == .permissions }

    /// `compact`: Schritt 3 trägt Tasten, Probefeld und Wort-Karte, dort ruhigere Abstände um den Kopf
    private func header(_ title: String, _ subtitle: String, tile: Bool, compact: Bool = false) -> some View {
        VStack(spacing: 0) {
            if tile {
                // das echte Tell-Icon, dieselbe Komponente wie in der Miniatur von Schritt 2
                TellAppIcon(size: DS.Onboard.heroIcon)
                    .padding(.bottom, DS.Onboard.gapM)
            }
            Text(title).font(DS.Onboard.title).tracking(DS.Onboard.titleTracking)
            Text(subtitle).font(DS.Onboard.subtitle).foregroundStyle(DS.detail)
                .multilineTextAlignment(.center)
                .padding(.top, DS.Onboard.gapXS)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, tile ? 0 : (compact ? DS.Onboard.gapL : DS.Onboard.gapXL))
        .padding(.bottom, compact ? DS.Onboard.gapL : DS.Onboard.gapXL)
    }

    // MARK: Schritt 1 · Willkommen und Mikrofon

    @ViewBuilder private var welcome: some View {
        if case .result(let text) = trial {
            // Der Satz hat Vorrang vor Logo und Mikrofonkarte. Erst bei noch längeren
            // Aufnahmen braucht es Scrollen. Kein Abschneiden und kein zusätzlicher Klick.
            ViewThatFits(in: .vertical) {
                welcomeContent.fixedSize(horizontal: false, vertical: true)
                TellCard {
                    VStack(alignment: .leading, spacing: DS.Onboard.gapM) {
                        Text(OnboardingCopy.trialResult).font(DS.Onboard.rowTitle)
                        ViewThatFits(in: .vertical) {
                            Text(text).fixedSize(horizontal: false, vertical: true)
                            ScrollView { Text(text).frame(maxWidth: .infinity, alignment: .leading) }
                        }
                        .font(DS.Onboard.field)
                        .privacySensitive()
                        trialAction(OnboardingCopy.trialDone, button: OnboardingCopy.trialAgain)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Onboard.cardPadding)
                }
                .padding(.bottom, DS.Onboard.gapL)
            }
        } else {
            welcomeContent
        }
    }

    private var welcomeContent: some View {
        VStack(spacing: 0) {
            header(OnboardingCopy.welcomeTitle, OnboardingCopy.welcomeSubtitle, tile: true, compact: true)
            TellCard {
                HStack(spacing: DS.Onboard.gapM) {
                    iconTile("mic.fill")
                    VStack(alignment: .leading, spacing: DS.Onboard.gapHair) {
                        Text(OnboardingCopy.micTitle).font(DS.Onboard.rowTitle)
                        Text(micGranted ? (preview?.device ?? state.inputInUse ?? OnboardingCopy.micBefore) : OnboardingCopy.micBefore)
                            .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail).lineLimit(1)
                    }
                    Spacer(minLength: DS.Onboard.gapS)
                    if micGranted { grantedLabel(confirmed: false) }
                }
                .padding(.horizontal, DS.rowInset)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                if trial == .listening {
                    TellDivider(inset: DS.rowInset)
                    OnboardingMeter(meter: state.micMeter, active: true, preview: preview?.levels)
                        .padding(.horizontal, DS.rowInset)
                        .padding(.vertical, DS.Onboard.gapM)
                }
            }
            trialPanel.padding(.top, DS.Onboard.gapM)
            if let headset = flow.airPodsHeadset, trial == .idle || trial == .unavailable || trial == .silent {
                airPodsLine(headset).padding(.top, DS.Onboard.gapM)
            }
        }
    }

    /// Die Regel arbeitet auch vor der ersten Freigabe und während der Vorbereitung.
    private static let sampleResult = FirstSentence.clean(OnboardingCopy.sampleSpoken)

    private var queuedHint: String {
        guard preview == nil, !state.sttLoading, !state.sttReady else { return OnboardingCopy.trialQueued }
        return state.modelRetryPlanned ? OnboardingCopy.modelRetrying : OnboardingCopy.trialOffline
    }

    private var modelReady: Bool { preview?.warmup.map { $0 == .ready } ?? state.sttReady }
    private var actions: WelcomeActions { welcomeActions(phase: trial, ready: modelReady, mic: micGranted) }

    private var trialPanel: some View {
        TellCard {
            VStack(alignment: .leading, spacing: DS.Onboard.gapS) {
                switch trial {
                case .idle:
                    HStack(spacing: DS.Onboard.gapM) {
                        VStack(alignment: .leading, spacing: DS.Onboard.gapXS) {
                            Text(actions.offersTrial ? OnboardingCopy.micHint : OnboardingCopy.sampleLabel)
                                .font(DS.Onboard.rowTitle)
                            Text(OnboardingCopy.sampleSpoken).font(DS.Onboard.subtitle).foregroundStyle(DS.detail)
                            if !actions.offersTrial {
                                Label(Self.sampleResult, systemImage: "arrow.turn.down.right").font(DS.Onboard.field)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    if actions.offersTrial {
                        Text(OnboardingCopy.trialLocal).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                    } else if preview == nil, state.modelRetryPlanned, !state.sttLoading {
                        Text(OnboardingCopy.modelRetrying).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                    }
                case .listening:
                    Text(OnboardingCopy.trialListening).font(DS.Onboard.rowTitle)
                    Text(OnboardingCopy.sampleSpoken).font(DS.Onboard.field)
                    Text(OnboardingCopy.trialLocal).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                case .waiting, .recognizing, .failed:
                    HStack(spacing: DS.Onboard.gapS) {
                        if trial == .waiting || trial == .recognizing {
                            TellStateMark(state: .processing, size: 16, onDark: false)
                        }
                        Text(trial == .failed ? OnboardingCopy.trialFailed :
                                (trial == .waiting ? queuedHint : OnboardingCopy.trialWorking))
                            .font(DS.Onboard.rowTitle)
                    }
                    if trial == .failed && (state.sttReady || preview != nil) {
                        Button(OnboardingCopy.trialRetry) {
                            firstSentence.process()
                        }.buttonStyle(TellSecondaryButtonStyle(height: 30))
                    }
                case .result(let text):
                    Text(OnboardingCopy.trialResult).font(DS.Onboard.capText).foregroundStyle(DS.detail)
                    // 0 ms Textfreigabe: der Satz steht sofort da, der Treffer bestätigt nur daneben.
                    HStack(alignment: .firstTextBaseline, spacing: DS.Onboard.gapS) {
                        TellStateMark(state: .hit, size: 16, onDark: false)
                        Text(text).font(DS.Onboard.field)
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                    }
                    trialAction(OnboardingCopy.trialDone, button: OnboardingCopy.trialAgain)
                case .silent, .unavailable:
                    trialAction(trial == .silent ? OnboardingCopy.trialSilent : OnboardingCopy.trialNoMic,
                                button: OnboardingCopy.trialStart)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Onboard.cardPadding)
        }
    }

    private func trialAction(_ hint: String, button: String) -> some View {
        HStack(spacing: DS.Onboard.gapS) {
            Text(hint).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
            Spacer(minLength: 0)
            if actions.offersTrial {
                Button(button) { firstSentence.start() }
                    .buttonStyle(TellSecondaryButtonStyle(height: 30))
                    .fixedSize()
            }
        }
    }

    private func airPodsLine(_ headset: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Onboard.gapS) {
            Image(systemName: headset == "AirPods" ? "airpodspro" : "headphones")
                .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
            Text(AirPodsGuard.notice(headset: headset))
                .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Menu {
                ForEach(state.inputDevices) { d in
                    Button(d.name) {
                        state.settings.inputDeviceUID = d.uid
                        if d.bluetooth { flow.airPodsHeadset = nil }
                    }
                }
            } label: {
                Text(OnboardingCopy.micChange).font(DS.Onboard.rowDetail).foregroundStyle(Color.accentColor)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .tint(.accentColor)
        }
        .padding(.horizontal, DS.Onboard.gapXS)
        .transition(.opacity)
    }

    // MARK: Schritt 2 · Eine Freigabe

    /// Eine Pflicht-Freigabe (Bedienungshilfen). Bildschirmaufnahme fragt Tell erst beim ersten App-Shot.
    private var permissions: some View {
        VStack(spacing: 0) {
            header(OnboardingCopy.permissionsTitle, OnboardingCopy.permissionsSubtitle, tile: false, compact: helpOpen || isDiskImage)
            if isDiskImage && !model.accessibility {
                HStack(spacing: DS.Onboard.gapS) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .font(DS.Onboard.rowDetail).foregroundStyle(DS.warning)
                    Text(OnboardingCopy.diskImageWarning)
                        .font(DS.Onboard.footnote).foregroundStyle(DS.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, DS.Onboard.gapM)
                .padding(.vertical, DS.Onboard.gapS)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).fill(DS.warning.opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).strokeBorder(DS.warning.opacity(0.32), lineWidth: 1))
                .padding(.bottom, DS.Onboard.gapM)
            }
            AccessibilityPreview(granted: model.accessibility, confirming: confirming, live: preview == nil)
            ZStack(alignment: .top) {
                if model.accessibility {
                    accessibilityGrantedLine.transition(.opacity)
                } else {
                    notListedHelp.transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, DS.Onboard.gapM)
            .animation(DS.Motion.respecting(DS.Motion.pillIn), value: model.accessibility)
        }
    }

    /// Bestätigung unter der Miniatur: beim Auto-Weiter grün, sonst ruhig
    private var accessibilityGrantedLine: some View {
        HStack(spacing: DS.Onboard.gapXS + DS.Onboard.gapHair) {
            Image(systemName: "checkmark.circle.fill").font(DS.Onboard.check)
            Text(OnboardingCopy.accessibilityGranted).font(DS.Onboard.capText)
        }
        .foregroundStyle(confirming ? DS.successText : DS.detail)
        .frame(minHeight: DS.Onboard.footnoteRow)
        .accessibilityElement(children: .combine)
    }

    /// Hilfe bei fehlendem oder hängendem Eintrag: klappt bei Rückkehr ohne Freigabe von selbst auf, mit ziehbarem
    /// Tell-App-Chip (reines SwiftUI `.onDrag`, kein NSImageView), Finder-Button und Sofort-Prüfung.
    private var notListedHelp: some View {
        VStack(spacing: DS.Onboard.gapS) {
            Button {
                withAnimation(DS.Motion.respecting(DS.Motion.gentle)) {
                    if helpOpen {
                        notListedOpen = false
                        model.returnedWithoutAccessibility = false
                    } else {
                        notListedOpen = true
                    }
                }
            } label: {
                HStack(spacing: DS.Onboard.gapXS) {
                    Text(OnboardingCopy.notListed)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .rotationEffect(.degrees(helpOpen ? 90 : 0))
                }
                .font(DS.Onboard.footnote)
                .foregroundStyle(DS.detail)
                .frame(minHeight: DS.Onboard.footnoteRow)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(helpOpen ? "aufgeklappt" : "eingeklappt")
            if helpOpen {
                VStack(alignment: .leading, spacing: DS.Onboard.gapS) {
                    HStack(spacing: DS.Onboard.gapS) {
                        TellAppIcon(size: 22)
                        Text(OnboardingCopy.dragBadge)
                            .font(DS.Onboard.capText)
                            .foregroundStyle(.primary)
                        Spacer(minLength: DS.Onboard.gapS)
                        Image(systemName: "hand.draw")
                            .font(DS.Onboard.footnote)
                            .foregroundStyle(DS.detail)
                    }
                    .padding(.horizontal, DS.Onboard.gapM)
                    .padding(.vertical, DS.Onboard.gapS)
                    .background(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).fill(DS.inset))
                    .overlay(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous)
                        .strokeBorder(DS.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .contentShape(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous))
                    .onDrag { NSItemProvider(object: ScreenCaptureAccess.appBundleURL as NSURL) }
                    .help(OnboardingCopy.notListedDetail)

                    HStack(spacing: DS.Onboard.gapM) {
                        Button(OnboardingCopy.revealInFinder) { ScreenCaptureAccess.revealAppInFinder() }
                            .buttonStyle(.link)
                        Button(OnboardingCopy.recheck) {
                            model.refresh()
                            state.onPermissionsChanged()
                        }
                        .buttonStyle(.link)
                    }
                    .font(DS.Onboard.footnote)
                }
                .padding(DS.Onboard.gapM)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius + 2, style: .continuous).fill(DS.card))
                .overlay(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius + 2, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
                .transition(.opacity)
            }
        }
    }

    // MARK: Schritt 3 · Deine Taste und das erste Diktat

    private var primaryTrigger: Trigger { preview?.trigger ?? state.settings.triggers.primary.trigger }
    private var appShotTrigger: Trigger {
        preview?.appShot ?? state.settings.triggers.t3Quick?.trigger ?? TriggerConfig.defaultT3Quick.trigger
    }
    private var selectedKey: OnboardingKey? { OnboardingKey.of(primaryTrigger) }
    private var mouseButton: Int? { if case .mouse(let b, 0) = primaryTrigger { return b }; return nil }

    private var keyStep: some View {
        VStack(spacing: 0) {
            header(OnboardingCopy.keyTitle, OnboardingCopy.keySubtitle, tile: false, compact: true)
            HStack(spacing: DS.Onboard.gapM) {
                ForEach(OnboardingKey.allCases) { k in
                    Button { choose(k) } label: {
                        Keycap(key: k, caret: Trigger.layoutCharacter(OnboardingKey.caretKeyCode()),
                               mouseButton: k == .mouse ? mouseButton : nil, selected: selectedKey == k,
                               lit: selectedKey == k && dictating, waiting: k == .mouse && flow.recordingMouse)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(k.label(mouseButton: k == .mouse ? mouseButton : nil))
                    .accessibilityAddTraits(selectedKey == k ? .isSelected : [])
                }
            }
            Text(flow.recordingMouse ? OnboardingCopy.keyMouseWaiting
                 : OnboardingCopy.keyHint(primary: primaryTrigger, shot: appShotTrigger))
                .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                .padding(.top, DS.Onboard.gapM)
                .contentTransition(.opacity)
                .animation(DS.Motion.respecting(DS.Motion.gentle), value: flow.recordingMouse)
                .animation(DS.Motion.respecting(DS.Motion.gentle), value: selectedKey)
            stage.padding(.top, DS.Onboard.gapM)
            wordCard.padding(.top, DS.Onboard.gapM)
        }
    }

    private func choose(_ k: OnboardingKey) {
        guard preview == nil else { return }
        if k == .mouse {
            let token = UUID()
            flow.mouseRecordID = token
            flow.recordingMouse = true
            state.onRecordTrigger { t in
                guard flow.mouseRecordID == token, flow.recordingMouse, step == .key else { return }
                flow.mouseRecordID = nil
                flow.recordingMouse = false
                guard case .mouse(let b, _) = t else { return }
                setPrimary(.mouse(button: b, modifiers: 0))
            }
            return
        }
        cancelMouseRecording()
        setPrimary(k.trigger())
    }

    private func setPrimary(_ t: Trigger) {
        guard let c = OnboardingKey.apply(t, to: state.settings.triggers) else { return }
        withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { state.settings.triggers = c }
        testFocused = canTry
    }

    private var restartShown: Bool { step == .key && needsRestart && preview == nil }
    private var measuredMs: Int? { preview?.testMs ?? flow.testField.ms }
    private var ready: Bool {
        if let preview { return model.allGranted && preview.warmup == .ready }
        return model.allGranted && state.hotkeyActive && state.sttReady
    }
    private var canTry: Bool { preview?.testText != nil || (preview == nil && ready) }
    private var setupHint: String {
        if !model.allGranted { return OnboardingCopy.grantMissing }
        if let preview { return preview.warmup?.label ?? OnboardingCopy.modelMissing }
        if needsRestart { return OnboardingCopy.restartDetail }
        if !state.sttReady && !state.sttLoading {
            return state.modelRetryPlanned ? OnboardingCopy.modelRetrying : OnboardingCopy.modelMissing
        }
        return OnboardingCopy.waiting(granted: model.allGranted, hotkey: state.hotkeyActive)
    }

    @ViewBuilder private var stage: some View {
        if restartShown {
            TellCard {
                HStack(spacing: DS.Onboard.gapM) {
                    iconTile("arrow.clockwise", tint: DS.warning)
                    VStack(alignment: .leading, spacing: DS.Onboard.gapHair) {
                        Text(OnboardingCopy.restartTitle).font(DS.Onboard.rowTitle)
                        Text(OnboardingCopy.restartDetail).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(DS.Onboard.cardPadding)
            }
        } else {
            liveTest
        }
    }

    private var liveTest: some View {
        TellCard {
            VStack(alignment: .leading, spacing: DS.Onboard.gapM) {
                Text(canTry ? OnboardingCopy.tryPrompt : setupHint)
                    .font(DS.Onboard.rowTitle)
                TextField("", text: preview?.testText.map { .constant($0) } ?? $flow.testField.text,
                          prompt: Text(OnboardingCopy.tryPlaceholder(word: savedWord)), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(DS.Onboard.field)
                    .lineLimit(2, reservesSpace: true)
                    .focused($testFocused)
                    .disabled(!canTry)
                    .padding(.horizontal, DS.Onboard.gapM)
                    .padding(.vertical, DS.Onboard.gapS + DS.Onboard.gapHair)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).fill(DS.inset))
                    .overlay(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous)
                        .strokeBorder(testFocused ? Color.accentColor.opacity(0.65) : DS.hairline, lineWidth: 1))
                    .accessibilityLabel("Testfeld für dein erstes Diktat")
                ZStack(alignment: .leading) {
                    if let measuredMs {
                        HStack(spacing: DS.Onboard.gapS) {
                            TellLogo(size: 16, accent: false)
                            Text(OnboardingCopy.confirmation(ms: measuredMs))
                                .font(DS.Onboard.capText).monospacedDigit().foregroundStyle(DS.detail)
                        }
                        .accessibilityElement(children: .combine)
                        .transition(.scale(scale: 0.85, anchor: .leading).combined(with: .opacity))
                    } else {
                        Text(OnboardingCopy.cursorHint)
                            .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                            .transition(.opacity)
                    }
                }
                .frame(height: 18, alignment: .leading)
                .animation(DS.Motion.respecting(DS.Motion.pillIn), value: measuredMs)
            }
            .padding(DS.Onboard.cardPadding)
        }
        .opacity(canTry ? 1 : 0.55)
        .onChange(of: canTry) { _, ready in if ready && preview == nil && step == .key { testFocused = true } }
    }

    // MARK: Schritt 3 · Der „Mauritz-Moment“

    private var savedWord: String? { flow.savedWord }
    private var termText: Binding<String> { preview.map { .constant($0.wordDraft ?? "") } ?? $wordTerm }
    private var heardText: Binding<String> { preview.map { .constant($0.heardDraft ?? "") } ?? $wordHeard }
    private var canRemember: Bool { !termText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Ein Name oder Fachwort direkt ins echte Glossar (dasselbe wie Wörter), ganz optional: Weiter geht immer
    private var wordCard: some View {
        TellCard {
            VStack(alignment: .leading, spacing: DS.Onboard.gapS) {
                Text(flow.wordFailed ? OnboardingCopy.wordFailed : OnboardingCopy.wordTitle)
                    .font(DS.Onboard.rowTitle)
                    .foregroundStyle(flow.wordFailed ? DS.warning : Color.primary)
                ZStack(alignment: .leading) {
                    if savedWord != nil {
                        HStack(alignment: .firstTextBaseline, spacing: DS.Onboard.gapXS + DS.Onboard.gapHair) {
                            Image(systemName: "checkmark").font(DS.Onboard.check)
                            Text(OnboardingCopy.wordSaved).font(DS.Onboard.rowDetail)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(DS.detail)
                        .accessibilityElement(children: .combine)
                        .transition(.opacity)
                    } else {
                        wordInput.transition(.opacity)
                    }
                }
                .frame(minHeight: DS.Onboard.wordField, alignment: .leading)
                .animation(DS.Motion.respecting(DS.Motion.pillIn), value: savedWord)
            }
            .padding(.horizontal, DS.Onboard.cardPadding)
            .padding(.vertical, DS.Onboard.gapM)
        }
    }

    private var wordInput: some View {
        HStack(spacing: DS.Onboard.gapS) {
            TextField("", text: termText, prompt: Text(OnboardingCopy.wordPlaceholder))
                .modifier(OnboardingInputChrome())
                .onSubmit(rememberWord)
                .accessibilityLabel("Name oder Begriff, den Tell richtig schreiben soll")
            TextField("", text: heardText, prompt: Text(OnboardingCopy.heardPlaceholder))
                .modifier(OnboardingInputChrome())
                .frame(width: DS.Onboard.wordHeardWidth)
                .onSubmit(rememberWord)
                .accessibilityLabel("Gehört als, optional")
            Button(OnboardingCopy.wordSave, action: rememberWord)
                .buttonStyle(TellSecondaryButtonStyle(height: DS.Onboard.wordField))
                .fixedSize()
                .disabled(!canRemember)
        }
        .onChange(of: wordTerm) { _, _ in flow.wordFailed = false }
    }

    /// Speichert über `AppState` (Glossar neu laden, Sync anstoßen); danach zeigt das Probefeld den Begriff im Beispiel
    private func rememberWord() {
        guard preview == nil, canRemember else { return }
        let term = wordTerm, heard = wordHeard
        Task { @MainActor in
            let result = await state.rememberOnboardingWord(term, heard: heard)
            withAnimation(DS.Motion.respecting(DS.Motion.gentle)) {
                guard let saved = result.term else { flow.wordFailed = true; return }
                flow.wordFailed = false
                flow.savedWord = saved
                wordTerm = ""; wordHeard = ""
                flow.testField = OnboardingTestField()
            }
            testFocused = canTry
        }
    }

    // MARK: Schritt 4 · Fertig

    /// Ruhiger Abschluss: Taste, Mikrofon und Menüleiste in einer Zeile, darunter vier Fähigkeiten zum Entdecken
    /// (Sync direkt einrichtbar).
    private var done: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                TellAppIcon(size: DS.Onboard.doneIcon).padding(.bottom, DS.Onboard.gapS)
                Text(ready ? OnboardingCopy.doneTitle : OnboardingCopy.notReadyTitle).font(DS.Onboard.title).tracking(DS.Onboard.titleTracking)
                Text(ready ? OnboardingCopy.doneSubtitle : setupHint).font(DS.Onboard.subtitle).foregroundStyle(DS.detail)
                    .multilineTextAlignment(.center)
                    .padding(.top, DS.Onboard.gapXS)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, DS.Onboard.gapL)
            TellCard {
                HStack(spacing: DS.Onboard.gapM) {
                    iconTile("keyboard")
                    VStack(alignment: .leading, spacing: DS.Onboard.gapHair) {
                        Text(OnboardingCopy.keyUsage(primaryTrigger)).font(DS.Onboard.rowTitle)
                        Text(OnboardingCopy.micLine(preview?.device ?? state.inputInUse ?? OnboardingCopy.systemDefault))
                            .font(DS.Onboard.rowDetail).foregroundStyle(DS.detail).lineLimit(1)
                    }
                    Spacer(minLength: DS.Onboard.gapS)
                    MenuBarMini()
                }
                .padding(.horizontal, DS.rowInset)
                .frame(maxWidth: .infinity, minHeight: DS.Onboard.summaryRow, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            Text(OnboardingCopy.featuresTitle)
                .font(DS.Typo.sectionLabel).foregroundStyle(DS.detail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, DS.Onboard.gapXS)
                .padding(.top, DS.Onboard.gapL)
                .padding(.bottom, DS.Onboard.gapS)
            TellCard {
                ForEach(OnboardingCopy.features.indices, id: \.self) { i in
                    if i > 0 { TellDivider(inset: DS.rowInset + DS.Onboard.iconTile + DS.Onboard.gapM) }
                    featureRow(OnboardingCopy.features[i], sync: i == OnboardingCopy.features.count - 1)
                }
            }
        }
    }

    private func featureRow(_ f: (symbol: String, title: String, detail: String), sync: Bool) -> some View {
        HStack(spacing: DS.Onboard.gapM) {
            iconTile(f.symbol)
            VStack(alignment: .leading, spacing: DS.Onboard.gapHair) {
                Text(f.title).font(DS.Onboard.rowTitle)
                Text(f.detail).font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: DS.Onboard.gapS)
            if sync {
                Button(OnboardingCopy.syncSetup, action: openSync)
                    .buttonStyle(TellSecondaryButtonStyle())
                    .fixedSize()
            }
        }
        .padding(.horizontal, DS.rowInset)
        .padding(.vertical, DS.Onboard.gapXS)
        .frame(maxWidth: .infinity, minHeight: DS.Onboard.featureRow, alignment: .leading)
    }

    /// „Sync einrichten“: Onboarding schließen, Einstellungen › Allgemein mit offenem Sync-Sheet
    private func openSync() {
        guard preview == nil else { return }
        onDone()
        state.openDeviceSync()
    }

    // MARK: Fuß

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(DS.rowSeparator).frame(height: 1)
            HStack(spacing: DS.buttonGap) {
                warmupStatus
                Spacer(minLength: DS.Onboard.gapS)
                if step != .welcome && !restartShown {
                    Button(OnboardingCopy.back) { go(step.previous) }
                        .buttonStyle(TellSecondaryButtonStyle(height: 30))
                        .fixedSize()
                }
                if restartShown {
                    Button(OnboardingCopy.later) { go(.done) }.buttonStyle(TellSecondaryButtonStyle(height: 30))
                }
                if step == .welcome, let secondary = actions.secondary {
                    if secondary == .skip {
                        Button(OnboardingCopy.trialSkip) { go(.permissions) }
                            .buttonStyle(TellSecondaryButtonStyle(height: 30)).fixedSize()
                    } else {
                        discardTrial
                    }
                }
                primaryButton.fixedSize()
            }
            .padding(.horizontal, DS.pageHorizontal)
            .frame(height: DS.Onboard.footerHeight)
        }
    }

    private var discardTrial: some View {
        Button(OnboardingCopy.trialDiscard) { firstSentence.reset() }
            .buttonStyle(TellSecondaryButtonStyle(height: 30))
            .keyboardShortcut(.cancelAction)
            .fixedSize()
    }

    @ViewBuilder private var primaryButton: some View {
        switch step {
        case .welcome:
            switch actions.primary {
            case .stop:
                Button(OnboardingCopy.trialStop) {
                    firstSentence.finish(ready: state.sttReady)
                }.buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            case .discard:
                discardTrial
            case .start:
                Button(OnboardingCopy.trialStart) { firstSentence.start() }.buttonStyle(TellPrimaryButtonStyle())
            case .next, .skip, .finish:
                Button(actions.primary == .finish ? OnboardingCopy.trialContinue : OnboardingCopy.next) { go(.permissions) }.buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            case .allowMic:
                Button(model.mic == .notDetermined ? OnboardingCopy.micAllow : OnboardingCopy.openSettings) { model.requestMic() }
                    .buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        case .permissions:
            if model.accessibility {
                Button(OnboardingCopy.next) { go(.key) }.buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            } else {
                Button(OnboardingCopy.accessibilityAllow) { model.requestAccessibility() }
                    .buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        case .key:
            if restartShown {
                Button(OnboardingCopy.relaunch, action: onRelaunch).buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            } else {
                Button(OnboardingCopy.next) { go(.done) }.buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        case .done:
            Button(ready ? OnboardingCopy.finish : OnboardingCopy.close, action: onDone).buttonStyle(TellPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        }
    }

    /// Bereitschaft des Sprachmodells: ruhiger Tintenbalken mit einer Zeile, dann „bereit“ mit Haken
    @ViewBuilder private var warmupStatus: some View {
        if let fixed = preview?.warmup {
            fittedWarmup(fixed)
        } else if !state.sttReady && !state.sttLoading {
            Button(OnboardingCopy.retryLoad) {
                firstSentence.retryWhenReady()
                state.onWarmModel()
            }
            .buttonStyle(TellSecondaryButtonStyle(height: 30))
        } else {
            TimelineView(.periodic(from: .now, by: 0.5)) { tl in
                fittedWarmup(OnboardingWarmup.phase(
                    ready: state.sttReady, loading: state.sttLoading, download: state.modelDownloadProgress,
                    elapsed: tl.date.timeIntervalSince(state.sttLoadingSince ?? tl.date)))
            }
        }
    }

    /// Ist der Primär-Knopf breit („Bedienungshilfen erlauben“), bleibt im Fuß nur der Balken (Satz für VoiceOver)
    private func fittedWarmup(_ phase: OnboardingWarmup) -> some View {
        ViewThatFits(in: .horizontal) {
            WarmupLabel(phase: phase)
            WarmupLabel(phase: phase, compact: true)
        }
        .layoutPriority(1)
    }

    // MARK: Bausteine

    private func iconTile(_ symbol: String, tint: Color? = nil) -> some View {
        Image(systemName: symbol)
            .font(DS.Onboard.iconGlyph)
            .foregroundStyle(tint ?? Color.primary.opacity(0.78))
            .frame(width: DS.Onboard.iconTile, height: DS.Onboard.iconTile)
            .background(RoundedRectangle(cornerRadius: DS.Onboard.iconRadius, style: .continuous).fill(tint.map { $0.opacity(0.12) } ?? DS.inset))
            .overlay(RoundedRectangle(cornerRadius: DS.Onboard.iconRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
    }

    /// „Erlaubt“ mit Haken; beim Auto-Weiter kurz in Systemgrün (echte Statusmeldung im Fenster, DESIGN.md 2)
    private func grantedLabel(confirmed: Bool) -> some View {
        HStack(spacing: DS.Onboard.gapXS + DS.Onboard.gapHair) {
            Image(systemName: confirmed ? "checkmark.circle.fill" : "checkmark")
                .font(DS.Onboard.check)
                .foregroundStyle(confirmed ? DS.successText : DS.detail)
            Text(OnboardingCopy.granted).font(DS.Onboard.capText)
                .foregroundStyle(confirmed ? DS.successText : DS.detail)
        }
        .animation(DS.Motion.respecting(DS.Motion.pillIn), value: confirmed)
    }
}

/// Eingabefeld im „Mauritz-Moment“: dieselbe Einlassung wie das Probefeld, nur eine Zeile hoch
private struct OnboardingInputChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(1)
            .padding(.horizontal, DS.Onboard.gapS)
            .frame(height: DS.Onboard.wordField)
            .background(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).fill(DS.inset))
            .overlay(RoundedRectangle(cornerRadius: DS.Onboard.fieldRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
    }
}

/// Bereitschafts-Zeile im Fuß
private struct WarmupLabel: View {
    let phase: OnboardingWarmup
    var compact = false
    private var shortLabel: String {
        switch phase {
        case .ready: "Bereit"
        case .waiting: "Modell startet"
        case .preparing: "Modell lädt"
        case .downloading(let fraction): "Lädt \(Int((fraction * 100).rounded())) %"
        }
    }

    var body: some View {
        HStack(spacing: DS.Onboard.gapS) {
            if let p = phase.progress {
                InkProgressBar(value: p).frame(width: 44, height: 3)
                    .animation(DS.Motion.respecting(DS.Motion.gentle), value: p)
            } else if phase == .ready {
                Image(systemName: "checkmark").font(DS.Onboard.check).foregroundStyle(DS.detail)
            }
            Text(compact ? shortLabel : phase.label).monospacedDigit().lineLimit(1).fixedSize()
        }
        .font(DS.Onboard.footer)
        .foregroundStyle(DS.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase.label)
        .help(phase.label)
    }
}

/// Live-Pegel in Schritt 1: das Tell-Signet hört mit (Vermilion bei Stimme), daneben ein ruhiger Verlauf der letzten
/// Sekunde. Eigenes Objekt, damit 30 Bilder/s nicht das ganze Fenster neu zeichnen.
struct OnboardingMeter: View {
    @ObservedObject var meter: MicMeter
    var active: Bool
    var preview: [Float]?
    @State private var history = [Float](repeating: 0, count: DS.Onboard.meterBars)

    private var levels: [Float] { preview ?? history }
    private var current: Float { levels.last ?? 0 }

    var body: some View {
        HStack(spacing: DS.Onboard.gapM) {
            TellStateMark(state: !active ? .cold : (current > 0.12 ? .listening : .ready), level: current, size: 20, onDark: false)
            GeometryReader { g in
                let n = levels.count
                let w = DS.Onboard.meterBarWidth
                let gap = max(1, (g.size.width - w * CGFloat(n)) / CGFloat(max(1, n - 1)))
                HStack(alignment: .center, spacing: gap) {
                    ForEach(0..<n, id: \.self) { i in
                        let l = CGFloat(active ? levels[i] : 0)
                        Capsule()
                            .fill(l > 0.7 ? AnyShapeStyle(DS.vermilion) : AnyShapeStyle(Color.primary.opacity(active ? 0.18 + 0.5 * l : 0.12)))
                            .frame(width: w, height: DS.Onboard.meterBarMin + l * (g.size.height - DS.Onboard.meterBarMin))
                    }
                }
                .frame(width: g.size.width, height: g.size.height)
            }
            .frame(height: DS.Onboard.meterHeight)
        }
        .onChange(of: meter.level) { _, l in
            guard preview == nil else { return }
            history.removeFirst()
            history.append(meter.testing ? l : 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mikrofonpegel")
        .accessibilityValue(active ? "\(Int(current * 100)) Prozent" : "Mikrofon noch nicht erlaubt")
    }
}

/// Große Taste in Schritt 3: gewählt in Obsidian-Tinte, beim Sprechen glüht sie Signal-Vermilion
private struct Keycap: View {
    let key: OnboardingKey
    var caret: String?
    var mouseButton: Int?
    var selected: Bool
    var lit: Bool
    var waiting: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: DS.Onboard.keyRadius, style: .continuous)
        let ink: Color = selected ? (dark ? DS.pillBottom : .white) : .primary
        VStack(spacing: DS.Onboard.gapXS + DS.Onboard.gapHair) {
            Group {
                if key == .mouse {
                    Image(systemName: "computermouse").font(DS.Onboard.keyGlyph).imageScale(.small)
                } else {
                    Text(key.glyph(caretChar: caret)).font(DS.Onboard.keyGlyph)
                }
            }
            .foregroundStyle(lit ? DS.vermilion : ink)
            .frame(height: 32)
            Text(waiting ? OnboardingCopy.keyPressNow : key.label(mouseButton: mouseButton))
                .font(DS.Onboard.keyLabel)
                .foregroundStyle(selected ? ink.opacity(0.72) : DS.detail)
                .lineLimit(1)
        }
        .frame(width: DS.Onboard.keySize.width, height: DS.Onboard.keySize.height)
        .background {
            ZStack {
                if selected {
                    shape.fill(dark ? DS.Onboard.keyPlatinum : DS.Onboard.keyObsidian)
                } else {
                    shape.fill(DS.card)
                }
                // Tastenkante unten: leicht dunkler, wie eine echte Kappe
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(selected ? (dark ? 0.9 : 0.20) : (dark ? 0.12 : 0.6)),
                                                           .black.opacity(selected ? 0.25 : (dark ? 0.2 : 0.10))],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1)
                if !selected { shape.strokeBorder(DS.hairline, lineWidth: 1) }
            }
            .shadow(color: .black.opacity(dark ? 0.4 : 0.10), radius: 0.8, y: 1)
            .shadow(color: lit ? DS.vermilion.opacity(0.55) : .black.opacity(selected ? 0.16 : 0.04), radius: lit ? 14 : 6, y: lit ? 0 : 3)
        }
        .overlay { if lit { shape.strokeBorder(DS.vermilion.opacity(0.9), lineWidth: 1.5) } }
        .scaleEffect(lit && !DS.reducedMotion ? 0.97 : (hover && !selected && !DS.reducedMotion ? 1.02 : 1))
        .animation(DS.Motion.respecting(DS.Motion.snappy), value: lit)
        .animation(DS.Motion.respecting(DS.Motion.snappy), value: selected)
        .animation(DS.Motion.respecting(DS.Motion.snappy), value: hover)
        .contentShape(shape)
        .onHover { hover = $0 }
    }
}

/// Miniatur der Bedienungshilfen-Liste in den Systemeinstellungen, rein SwiftUI: Kopf mit Seitentitel, darunter die
/// eine Zeile „Tell“ mit echtem App-Icon und Schalter. Solange die Freigabe fehlt, gleitet der Schalter ruhig auf Grün
/// und zurück (zeigt, was zu tun ist; Bewegung reduzieren: steht aus). Erlaubt: Schalter fest grün.
private struct AccessibilityPreview: View {
    var granted: Bool
    var confirming: Bool
    /// echtes Fenster (Vorführung läuft); Offscreen-Render zeigt den festen Zustand
    var live: Bool
    @State private var demoOn = false

    private var isOn: Bool { granted || confirming || demoOn }

    var body: some View {
        TellCard {
            HStack(spacing: DS.Onboard.gapS) {
                Image(systemName: "chevron.left").font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
                Text(OnboardingCopy.accessibilityTitle).font(DS.Onboard.rowTitle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DS.rowInset)
            .frame(maxWidth: .infinity, minHeight: DS.Onboard.previewHeader, alignment: .leading)
            .background(DS.inset)
            TellDivider(inset: 0)
            HStack(spacing: DS.Onboard.gapM) {
                TellAppIcon(size: DS.Onboard.previewIcon)
                Text(OnboardingCopy.appName).font(DS.Typo.rowTitle)
                Spacer(minLength: DS.Onboard.gapS)
                TellSwitch(isOn: isOn, onColor: DS.success, motion: DS.Motion.settle)
            }
            .padding(.horizontal, DS.rowInset)
            .frame(maxWidth: .infinity, minHeight: DS.Onboard.previewRow, alignment: .leading)
            .contentShape(Rectangle())
            .onDrag { NSItemProvider(object: ScreenCaptureAccess.appBundleURL as NSURL) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Vorschau: Tell in den Bedienungshilfen einschalten")
        .accessibilityValue(granted ? OnboardingCopy.granted : "noch aus")
        .task(id: live && !granted) {
            demoOn = false
            guard live, !granted, !DS.reducedMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(DS.Onboard.demoOff))
                if Task.isCancelled { break }
                demoOn = true
                try? await Task.sleep(for: .seconds(DS.Onboard.demoOn))
                if Task.isCancelled { break }
                demoOn = false
            }
        }
    }
}

/// Mini-Menüleiste mit dem Tell-Symbol: zeigt, wo Tell ab jetzt wohnt
private struct MenuBarMini: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DS.Onboard.gapS) {
            Image(systemName: "wifi").font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
            Image(nsImage: MenuBarIcon.image(recording: false))
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: DS.Onboard.menuBarGlyph, height: DS.Onboard.menuBarGlyph)
                .clipped()
                .foregroundStyle(Color.primary)
            Image(systemName: "battery.75percent").font(DS.Onboard.rowDetail).foregroundStyle(DS.detail)
        }
        .padding(.horizontal, DS.Onboard.gapS)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: DS.Onboard.capRadius, style: .continuous).fill(DS.inset))
        .overlay(RoundedRectangle(cornerRadius: DS.Onboard.capRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
        .accessibilityHidden(true)
    }
}
