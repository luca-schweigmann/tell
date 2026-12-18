import SwiftUI

/// A listed keyboard can't confirm access until it has opened in a real text field.
enum KeyboardGuide: Equatable {
    case add, verify, allow, ready

    static func resolve(added: Bool?, access: KeyboardFullAccess) -> Self {
        guard added == true else { return .add }
        switch access {
        case .unconfirmed: return .verify
        case .off: return .allow
        case .on: return .ready
        }
    }

    var completed: Int {
        switch self {
        case .add: 0
        case .verify, .allow: 2
        case .ready: 3
        }
    }

    /// What the drawn „Allow Full Access“ row may claim. iOS only reports full access once the
    /// keyboard has opened in a text field, so before that the row says it is checked there.
    enum AccessRow: Equatable { case off, on, checkedWhenTrying }

    var accessRow: AccessRow {
        switch self {
        case .add, .allow: .off
        case .verify: .checkedWhenTrying
        case .ready: .on
        }
    }

    /// The main action matches the drawing: a switch shown off is a step still to do in Settings.
    var opensSettings: Bool { accessRow == .off }

    /// Every step iOS hasn't confirmed yet is a row that opens Settings, Full Access included.
    func rowOpensSettings(_ index: Int) -> Bool { index >= completed }
}

/// The keyboard step's buttons. „Open Settings“ stays reachable until iOS confirms Full Access:
/// an unconfirmed state can be Tell without Full Access, which iOS never reports to the app.
struct OnboardingKeyboardActions: Equatable {
    enum Action: Equatable { case openSettings, continueToTry }

    let primary: Action
    let secondary: Action?

    static func resolve(guide: KeyboardGuide, openedSettings: Bool) -> Self {
        switch guide {
        case .ready:
            Self(primary: .continueToTry, secondary: nil)
        case .verify:
            openedSettings
                ? Self(primary: .continueToTry, secondary: .openSettings)
                : Self(primary: .openSettings, secondary: .continueToTry)
        case .add, .allow:
            Self(primary: .openSettings, secondary: nil)
        }
    }
}

enum SetupNextStep: Equatable {
    case keyboard, access, verify, microphone, model, ready

    static func resolve(added: Bool?, access: KeyboardFullAccess, microphone: Bool, model: Bool) -> Self {
        switch KeyboardGuide.resolve(added: added, access: access) {
        case .add: return .keyboard
        case .allow: return .access
        case .verify: return .verify
        case .ready: break
        }
        if !microphone { return .microphone }
        return model ? .ready : .model
    }
}

struct KeyboardSettingsPreview: View {
    let guide: KeyboardGuide
    var onlyAccess = false
    var missingHint = false

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    // At accessibility sizes a cycling sentence would reserve several blank
    // lines and could change before the reader has scrolled to the instruction.
    private var staticGuide: Bool {
        systemReduceMotion || typeSize.isAccessibilitySize || TellMomentFixture.name == "onboarding-keyboard-reduced"
    }
    @State private var demonstration = 0
    @State private var pressed = false

    private var active: Int {
        guard guide == .add, !staticGuide, !missingHint else { return guide.completed }
        if TellMomentFixture.name == "onboarding-keyboard-third" { return 2 }
        if OnboardingFixture.current == .keyboard { return 0 }
        if OnboardingFixture.current == .permissions { return 1 }
        return demonstration
    }

    private var instructions: [String] {
        let access = String(localized: "Turn on Allow Full Access, tap Allow, then return to Tell at the top left.")
        if onlyAccess || guide == .allow { return [access] }
        return [String(localized: "Tap Keyboards."), String(localized: "Turn on Tell."), access]
    }

    @ViewBuilder private var stepCaption: some View {
        if staticGuide && instructions.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(instructions.indices, id: \.self) { index in
                    Text(verbatim: "\(index + 1). \(instructions[index])")
                }
            }
        } else {
            // Reserve the tallest caption so the switches and the next action stay put.
            ZStack(alignment: .topLeading) {
                ForEach(instructions.indices, id: \.self) { index in
                    Text(verbatim: instructions[index])
                        .opacity(index == min(active, instructions.count - 1) ? 1 : 0)
                }
            }
        }
    }

    private var spokenGuide: String {
        switch guide {
        case .verify: return String(localized: String.LocalizationValue(OnboardingCopy.keyboardAddedKey))
        case .ready: return String(localized: String.LocalizationValue(OnboardingCopy.guideReadyKey))
        case .add, .allow:
            var lines = instructions + [String(localized: String.LocalizationValue(OnboardingCopy.fullAccessTrustKey))]
            if missingHint && guide == .add {
                lines.append(String(localized: String.LocalizationValue(OnboardingCopy.keyboardsMissingBodyKey)))
            }
            return lines.joined(separator: " ")
        }
    }

    private var animates: Bool {
        guide == .add && !staticGuide && !missingHint &&
        OnboardingFixture.current != .keyboard && OnboardingFixture.current != .permissions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // A drawing of iOS Settings, not switches inside Tell: say where it is.
            Text("Settings › Tell")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(HexTheme.textMuted)
                .padding(.leading, 16)
                .padding(.bottom, -8)
            if !onlyAccess {
                row(0, OnboardingCopy.keyboardsKey, corners: .all)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
            }
            VStack(spacing: 0) {
                if !onlyAccess {
                    row(1, "Tell", corners: .top)
                    Divider().padding(.leading, 16)
                }
                row(2, OnboardingCopy.allowFullAccessKey, corners: onlyAccess ? .all : .bottom)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))

            if guide == .allow || guide == .add {
                stepCaption
                    .font(.callout.weight(.medium))
                Text(LocalizedStringKey(OnboardingCopy.fullAccessTrustKey))
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
            }
            if missingHint && guide == .add {
                Text(LocalizedStringKey(OnboardingCopy.keyboardsMissingBodyKey))
                    .font(.callout.weight(.medium))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spokenGuide))
        .accessibilityAddTraits(.isImage)
        .task(id: animates) {
            demonstration = 0
            pressed = false
            guard animates else { return }
            do {
                for index in 0...2 {
                    withAnimation(.easeOut(duration: 0.22)) {
                        demonstration = index
                        pressed = false
                    }
                    try await Task.sleep(for: .milliseconds(1000))
                    withAnimation(.easeOut(duration: 0.2)) { pressed = true }
                    try await Task.sleep(for: .milliseconds(1000))
                }
            } catch { return }
        }
    }

    private enum Corners { case all, top, bottom }

    /// The highlight follows the card's own corners, so a row inside the two-row card has no gaps.
    private func shape(_ corners: Corners) -> UnevenRoundedRectangle {
        let r: CGFloat = 22
        switch corners {
        case .all: return UnevenRoundedRectangle(cornerRadii: .init(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r))
        case .top: return UnevenRoundedRectangle(cornerRadii: .init(topLeading: r, topTrailing: r))
        case .bottom: return UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: r, bottomTrailing: r))
        }
    }

    private func row(_ index: Int, _ key: String, corners: Corners) -> some View {
        let done = index < guide.completed
        let highlighted = active == index && guide != .verify && (!staticGuide || guide == .allow)
        let toggleOn = done || (guide == .add && !missingHint && (staticGuide || index < active || (highlighted && pressed)))
        let checkedLater = index == 2 && guide.accessRow == .checkedWhenTrying
        return HStack(spacing: 10) {
            if !onlyAccess && (staticGuide || done) {
                Group {
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                    } else {
                        Text(verbatim: String(index + 1)).font(.subheadline.bold().monospacedDigit())
                    }
                }
                .foregroundStyle(highlighted ? HexTheme.warmMic : HexTheme.textMuted)
                .frame(width: 24)
            }
            if !staticGuide && !done {
                Group {
                    if index == 1 {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7).fill(HexTheme.warmMic)
                            TellMarkView(size: 16, color: .white, coreColor: .white)
                        }
                    } else {
                        Image(systemName: "keyboard.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color(uiColor: .systemGray), in: .rect(cornerRadius: 7))
                    }
                }
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            }
            Text(LocalizedStringKey(key))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if checkedLater {
                // Tell can't know yet: no switch that claims a state.
                Text("Checked when you try it")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            } else if index == 0 {
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundStyle(HexTheme.textMuted)
                    .overlay {
                        if highlighted && pressed && !staticGuide {
                            Circle().fill(HexTheme.warmMic.opacity(0.22)).frame(width: 34, height: 34)
                        }
                    }
            } else {
                // A drawing has no adjustable switch for VoiceOver or Switch Control to discover.
                Capsule()
                    .fill(Color(uiColor: toggleOn ? .systemGreen : .systemFill))
                    .frame(width: 63, height: 28)
                    .overlay {
                        Capsule()
                            .fill(.white)
                            .frame(width: 37, height: 24)
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                            .offset(x: toggleOn ? 11 : -11)
                    }
            }
        }
        .padding(.horizontal, typeSize.isAccessibilitySize ? 8 : 14)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .background(highlighted ? HexTheme.warmMic.opacity(0.065) : .clear, in: shape(corners))
        .overlay {
            if highlighted {
                shape(corners).strokeBorder(HexTheme.warmMic, lineWidth: 1.5)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(done ? .isSelected : [])
    }
}

struct GlobeGuidance: View {
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "globe")
                .font(.title2)
                .frame(width: 44, height: 44)
                .background(HexTheme.bgBase, in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(LocalizedStringKey(OnboardingCopy.switchWithGlobeKey))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
