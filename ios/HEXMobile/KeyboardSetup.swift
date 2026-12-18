import AVFAudio
import Observation
import SwiftUI
import UIKit

/// Live keyboard setup state, read from the system and the App Group.
@MainActor
@Observable
final class KeyboardSetupMonitor {
    nonisolated static let keyboardBundleID = "app.usetell.Tell.keyboard"

    private let bridge: KeyboardBridge
    private let clipboard: KeyboardClipboardTracker
    private let observers = NotificationObservers()
    @ObservationIgnored private var fullAccessSignal: KeyboardSignalObserver?

    /// nil when iOS doesn't say which keyboards are enabled.
    private(set) var keyboardAdded: Bool?
    private(set) var fullAccess = KeyboardFullAccess.unconfirmed
    private(set) var microphone = AVAudioApplication.shared.recordPermission
    /// True once the keyboard has seen iOS ask Allow Paste (or refuse a read), and false
    /// again once a cross-app paste succeeds silently or the user dismisses the card.
    private(set) var needsAllowPasteSetting = false
    /// When Hex last came to the foreground (KeyboardFullAccess.resolve).
    private(set) var activeSince: TimeInterval
    /// Build 42: set when the Allow Paste banner sent the user to iOS Settings, so their return
    /// clears the banner at once. The keyboard brings it back if iOS still asks on a paste.
    @ObservationIgnored private(set) var awaitingAllowPasteReturn = false

    var fullAccessOn: Bool { fullAccess == .on }

    init(
        bridge: KeyboardBridge = KeyboardBridge(),
        clipboard: KeyboardClipboardTracker = KeyboardClipboardTracker(),
        activeSince: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.bridge = bridge
        self.clipboard = clipboard
        self.activeSince = activeSince
        refresh()
        // The keyboard says when it reports, so the sheet changes as soon as it opens.
        fullAccessSignal = KeyboardSignalObserver(.fullAccess) { [weak self] in self?.refresh() }
        observers.observe(UIApplication.willEnterForegroundNotification) { [weak self] in
            self?.cameToForeground()
        }
    }

    /// Back from Settings, or anywhere else Full Access might have changed.
    func cameToForeground(at now: TimeInterval = Date().timeIntervalSince1970) {
        activeSince = now
        refresh()
        if awaitingAllowPasteReturn {
            awaitingAllowPasteReturn = false
            dismissAllowPasteSetting()
        }
    }

    /// The Allow Paste banner opens iOS Settings: the banner goes once the user comes back.
    func markOpenedAllowPasteSettings() {
        awaitingAllowPasteReturn = true
    }

    var keyboardReady: Bool {
        keyboardAdded == true && fullAccessOn
    }

    func refresh() {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count {
            switch args[idx + 1] {
            case "setup", "setup-sheet", "onboarding-try", "onboarding-try-empty", "onboarding-keyboard-added":
                keyboardAdded = true
                fullAccess = .unconfirmed
                microphone = .granted
            case "onboarding-speak", "onboarding-setup", "onboarding-incomplete", "onboarding-incomplete-start":
                keyboardAdded = false
                fullAccess = .unconfirmed
                microphone = .undetermined
            case "onboarding-keyboard-reduced", "onboarding-keyboard-third", "onboarding-keyboard-open-settings", "setup-sheet-keyboard", "onboarding-permissions", "onboarding-keyboard", "onboarding-keyboard-returned":
                keyboardAdded = false
                fullAccess = .unconfirmed
                microphone = .granted
            case "onboarding-try-off", "onboarding-keyboard-access":
                keyboardAdded = true
                fullAccess = .off
                microphone = .granted
            case "setup-sheet-microphone":
                keyboardAdded = true
                fullAccess = .on
                microphone = .undetermined
            case "setup-sheet-denied", "onboarding-denied":
                keyboardAdded = true
                fullAccess = .on
                microphone = .denied
            case _ where args[idx + 1].contains("-noaccess"):
                keyboardAdded = true
                fullAccess = .off
                microphone = .granted
            case "onboarding-tour":
                let elapsed = OnboardingFixture.Tour.elapsed
                keyboardAdded = elapsed >= OnboardingFixture.Tour.keyboardAdded
                fullAccess = elapsed >= OnboardingFixture.Tour.fullAccess ? .on : .unconfirmed
                microphone = elapsed >= OnboardingFixture.Tour.microphoneAllowed ? .granted : .undetermined
            case "keyboard-missing":
                keyboardAdded = false
                fullAccess = .on
                microphone = .granted
            case "paste-setting":
                keyboardAdded = true
                fullAccess = .on
                microphone = .granted
                needsAllowPasteSetting = true
            default:
                keyboardAdded = true
                fullAccess = .on
                microphone = .granted
                needsAllowPasteSetting = false
            }
            return
        }

        let latest = bridge.fullAccess(activeSince: activeSince)
        if fullAccess != latest { fullAccess = latest }
        let added = Self.isAdded(
            keyboards: UserDefaults.standard.stringArray(forKey: "AppleKeyboards"),
            fullAccessOn: fullAccessOn
        )
        if keyboardAdded != added { keyboardAdded = added }
        microphone = AVAudioApplication.shared.recordPermission
        bridge.appMicrophoneAllowed = microphone == .granted
        let needsPaste = clipboard.needsAllowPasteSetting
        if needsAllowPasteSetting != needsPaste { needsAllowPasteSetting = needsPaste }
    }

    /// The list decides. Full Access stays on when iOS drops a keyboard from it, which app
    /// updates can cause (`docs/ios-tastatur-liste.md`), so it only counts without the list.
    nonisolated static func isAdded(keyboards: [String]?, fullAccessOn: Bool) -> Bool? {
        keyboards.map { $0.contains(keyboardBundleID) } ?? (fullAccessOn ? true : nil)
    }

    /// The keyboard worked here before and is gone from the list. Someone who never added it
    /// has "Einrichten" in the status instead.
    var keyboardWentMissing: Bool { keyboardAdded == false && fullAccessOn }

    func dismissAllowPasteSetting() {
        clipboard.dismissAllowPasteSetting()
        needsAllowPasteSetting = false
    }

    func requestMicrophone(then done: (@MainActor () -> Void)? = nil) {
        Task { [weak self] in
            _ = await AVAudioApplication.requestRecordPermission()
            self?.refresh()
            done?()
        }
    }
}

/// Block observers on NotificationCenter, removed with their owner.
private final class NotificationObservers {
    private var tokens: [NSObjectProtocol] = []

    func observe(_ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        })
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }
}

/// The four setup steps and how many are left. Full Access only counts as done once the
/// keyboard has run with it, so "not confirmed yet" is an ordinary step, not a failure.
extension KeyboardSetupMonitor {
    func stepsLeft(modelReady: Bool) -> Int {
        [keyboardAdded == true, fullAccessOn, microphone == .granted, modelReady]
            .filter { !$0 }
            .count
    }
}

extension DictationController {
    /// Setup's model step: Tell's model and the Tell key's own (`KeyboardSpeechPreparation`).
    /// A cold start re-checks and loads models that are already on this iPhone; that keeps the
    /// step done instead of flashing "Finish setup".
    func setupModelReady(keyboard: KeyboardSpeechPreparation) -> Bool {
        let keyboardReady = keyboard.isReady || (keyboard.state == .checking && speechModelOnDevice)
        return isModelSetUp && keyboardReady
    }
}

/// Home's top-bar status indicator: "Ready", or "Finish setup" opening the sheet.
struct SetupStatusRow: View {
    let stepsLeft: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if stepsLeft == 0 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.success)
                    Text("Ready")
                        .foregroundStyle(HexTheme.textMuted)
                } else {
                    Image(systemName: "circle.dotted")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                    Text("Finish setup")
                        .foregroundStyle(HexTheme.textBase)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stepsLeft == 0 ? Text("Tell is ready") : Text("Finish setup, \(stepsLeft) left"))
    }
}

struct SetupSheet: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let dictation: DictationController
    let monitor: KeyboardSetupMonitor
    let keyboardSpeech: KeyboardSpeechPreparation
    @State private var sheetHeight: CGFloat = 340
    @State private var checkText = ""
    @State private var visitedSettings = false
    @State private var returnedWithoutKeyboard = false
    @FocusState private var checkFocused: Bool

    private var next: SetupNextStep {
        .resolve(added: monitor.keyboardAdded, access: monitor.fullAccess,
                 microphone: monitor.microphone == .granted, model: dictation.setupModelReady(keyboard: keyboardSpeech))
    }

    private var completed: String {
        var labels = [String]()
        if monitor.keyboardAdded == true {
            labels.append(monitor.fullAccessOn ? OnboardingCopy.keyboardReadyKey : OnboardingCopy.keyboardAddedKey)
        }
        if monitor.microphone == .granted { labels.append(OnboardingCopy.micReadyKey) }
        return labels.map { String(localized: String.LocalizationValue($0)) }.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    if next != .ready, !completed.isEmpty {
                        Label(completed, systemImage: "checkmark")
                            .font(.subheadline).foregroundStyle(HexTheme.textMuted)
                    }
                    guidance
                }
                .multilineTextAlignment(.center)
                .padding(HexTheme.pageMargin)
                .frame(maxWidth: 540)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                    sheetHeight = height + 62
                }
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center, for: .alignment)
            .scrollBounceBehavior(.basedOnSize)
            .background(HexTheme.bgDeep)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .presentationDetents([.height(sheetHeight)])
        .presentationDragIndicator(.visible)
        .task(id: next) {
            guard next == .verify else {
                checkFocused = false
                return
            }
            try? await Task.sleep(for: OnboardingStateMachine.practiceFocusDelay)
            if !Task.isCancelled { checkFocused = true }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            monitor.refresh()
            returnedWithoutKeyboard = visitedSettings && next == .keyboard
            checkFocused = next == .verify
        }
    }

    @ViewBuilder private var guidance: some View {
        switch next {
        case .keyboard, .access:
            OnboardingTitle(LocalizedStringKey(next == .keyboard ? OnboardingCopy.keyboardHeadlineKey : OnboardingCopy.enableFullAccessKey))
            KeyboardSettingsPreview(guide: next == .keyboard ? .add : .allow, missingHint: returnedWithoutKeyboard)
                .multilineTextAlignment(.leading)
            settingsButton
        case .verify:
            OnboardingTitle(LocalizedStringKey(OnboardingCopy.setupTitleKey))
            TextField(
                LocalizedStringKey(OnboardingCopy.checkFieldKey), text: $checkText,
                prompt: Text(LocalizedStringKey(OnboardingCopy.checkFieldKey)).foregroundStyle(HexTheme.textMuted),
                axis: .vertical
            )
                .focused($checkFocused)
                .multilineTextAlignment(.leading)
                .padding(16)
                .background(HexTheme.bgBase, in: .rect(cornerRadius: HexTheme.cardRadius))
                .accessibilityIdentifier("setup-keyboard-field")
            GlobeGuidance().multilineTextAlignment(.leading)
        case .microphone:
            Image(systemName: "mic.fill").font(.largeTitle).foregroundStyle(HexTheme.warmMic)
            OnboardingTitle(LocalizedStringKey(OnboardingCopy.incompleteMicRowKey))
            Text(LocalizedStringKey(OnboardingCopy.speakSubcopyKey)).foregroundStyle(HexTheme.textMuted)
            if monitor.microphone == .denied {
                settingsButton
            } else {
                OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.continueKey)) {
                    monitor.requestMicrophone()
                }
                .accessibilityIdentifier("setup-microphone-continue")
            }
        case .model:
            if modelFailed {
                OnboardingTitle(LocalizedStringKey(OnboardingCopy.modelFailureKey))
                OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.retryKey)) {
                    keyboardSpeech.start(retry: true) { dictation.engine }
                    if !dictation.isModelReady { dictation.prepareModel() }
                }
            } else {
                OnboardingTitle(LocalizedStringKey(OnboardingCopy.preparingKey))
                if case .downloading(let fraction) = keyboardSpeech.state {
                    SetupModelProgress(fraction: fraction, detail: String(localized: "Downloading the speech model"))
                } else if dictation.phase == .preparingModel {
                    SetupModelProgress(fraction: dictation.modelPreparation.fractionCompleted,
                                       detail: dictation.modelPreparation.detail)
                } else {
                    SetupModelProgress(fraction: nil, detail: "")
                }
            }
        case .ready:
            TellHit(size: 58)
            OnboardingTitle(LocalizedStringKey(OnboardingCopy.setupDoneKey))
            OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.doneKey)) { dismiss() }
        }
    }

    private var modelFailed: Bool {
        if case .failed = keyboardSpeech.state { return true }
        if case .failed = dictation.phase { return !dictation.isModelReady }
        return dictation.phase == .modelRequired && dictation.engine != .undecided
    }

    private var settingsButton: some View {
        OnboardingGlassPrimaryButton(title: LocalizedStringKey(OnboardingCopy.openSettingsKey)) {
            visitedSettings = true
            openSettings(openURL)
        }
        .accessibilityIdentifier("setup-open-settings")
    }
}

/// The model step's progress, shaped like the bar in Settings: Tell's ink instead of system
/// blue, one short status line, and air below so it never sits on the sheet's edge.
private struct SetupModelProgress: View {
    let fraction: Double?
    let detail: String

    private var title: String { String(localized: String.LocalizationValue(OnboardingCopy.preparingKey)) }

    var body: some View {
        VStack(spacing: 8) {
            if let fraction {
                ProgressView(value: fraction).tint(HexTheme.textBase)
                HStack {
                    // The title above already says "preparing"; only a different step earns a word.
                    if detail != title, !detail.isEmpty { Text(detail) }
                    Spacer(minLength: 8)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                }
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .monospacedDigit()
                .multilineTextAlignment(.leading)
            } else {
                ProgressView().tint(HexTheme.textMuted)
            }
        }
        .padding(.bottom, 16)
        .accessibilityElement(children: .combine)
    }
}

struct AllowPasteBanner: View {
    let openSettings: () -> Void
    let dismiss: () -> Void

    var body: some View {
        SettingsBanner(
            icon: "doc.on.clipboard",
            title: "Paste without asking",
            detail: "In Settings, choose Paste from Other Apps › Allow.",
            identifier: "allow-paste",
            openSettings: openSettings,
            dismiss: dismiss
        )
    }
}

extension EnvironmentValues {
    @Entry var keyboardSetupPresented: Binding<Bool>?
}

struct KeyboardMissingBanner: View {
    @Environment(\.keyboardSetupPresented) private var setup
    let openSettings: () -> Void

    var body: some View {
        SettingsBanner(
            icon: "keyboard",
            title: LocalizedStringKey(OnboardingCopy.missingTitleKey),
            detail: LocalizedStringKey(OnboardingCopy.missingBodyKey),
            identifier: "keyboard-missing",
            openSettings: {
                if let setup { setup.wrappedValue = true }
                else { openSettings() }
            },
            actionTitle: LocalizedStringKey(OnboardingCopy.setupActionKey)
        )
    }
}

/// One thing to change in Settings, with the button that goes there.
private struct SettingsBanner: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let identifier: String
    let openSettings: () -> Void
    var actionTitle: LocalizedStringKey?
    var dismiss: (() -> Void)?

    var body: some View {
        TellNotice(
            icon: icon, title: Text(title), detail: Text(detail),
            action: .init(title: Text(actionTitle ?? "Open Settings"),
                          symbol: actionTitle == nil ? "arrow.up.right" : "chevron.right",
                          identifier: "\(identifier)-open-settings", run: openSettings),
            dismiss: dismiss
        )
        .accessibilityIdentifier("\(identifier)-banner")
    }
}

/// The one shape every hint in the Verlauf takes: a symbol, a title or a sentence, at most
/// one action as a capsule, the same quiet surface. Red marks the symbol of a real error only.
struct TellNotice: View {
    struct Action {
        let title: Text
        var symbol: String?
        var identifier: String?
        let run: () -> Void
    }

    let icon: String
    var error = false
    var title: Text?
    let detail: Text
    var action: Action?
    var dismiss: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // The largest text sizes need the icon's width for the text.
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(error ? HexTheme.danger : HexTheme.textMuted)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    title
                        .font(.callout.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .fixedSize(horizontal: false, vertical: true)
                    detail
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    detail
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textBase)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let action {
                    Button(action: action.run) {
                        HStack(spacing: 5) {
                            action.title
                            if let symbol = action.symbol {
                                Image(systemName: symbol)
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .frame(minHeight: 44)
                        .background(TellTheme.surfaceMuted, in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .padding(.top, 7)
                    .accessibilityIdentifier(action.identifier ?? "")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .padding(.vertical, -10)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            TellTheme.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }
}
