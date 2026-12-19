import SwiftUI
import UIKit

enum OnboardingMotion {
    static let enter = Animation.spring(duration: 0.26, bounce: 0)
}

@MainActor
func openSettings(_ openURL: OpenURLAction) {
    if let url = URL(string: UIApplication.openSettingsURLString) {
        openURL(url)
    }
}

// MARK: - Top Bar & Progress

struct OnboardingBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    let step: OnboardingStep

    var body: some View {
        ZStack {
            scheme == .dark ? HexTheme.bgDeep : Color(red: 0.99, green: 0.978, blue: 0.962)
            RadialGradient(
                colors: [HexTheme.signalVermilion.opacity(strength), .clear],
                center: UnitPoint(x: 0.50, y: step == .speak ? 0.37 : 0.22),
                startRadius: 0, endRadius: step == .speak ? 268 : 225
            )
        }
        .ignoresSafeArea()
    }

    private var strength: Double {
        switch step {
        case .speak: scheme == .dark ? 0.32 : 0.22
        case .keyboard: scheme == .dark ? 0.19 : 0.14
        case .practice: scheme == .dark ? 0.11 : 0.07
        }
    }
}

struct OnboardingTopBar: View {
    let activeSegment: Int?
    let trailingTitle: LocalizedStringKey?
    let trailingAction: (() -> Void)?

    var body: some View {
        HStack(spacing: 16) {
            if let activeSegment {
                let count = OnboardingStep.progressSegmentCount
                HStack(spacing: 6) {
                    ForEach(0..<count, id: \.self) { step in
                        Capsule()
                            .fill(step <= activeSegment ? HexTheme.signalVermilion : HexTheme.textMuted.opacity(0.35))
                            .frame(width: step == activeSegment ? 23 : 7, height: 7)
                    }
                }
                .accessibilityRepresentation {
                    ProgressView(value: Double(activeSegment + 1), total: Double(count))
                }
            }
            Spacer(minLength: 0)
            if let trailingTitle, let trailingAction {
                OnboardingQuietButton(title: trailingTitle, action: trailingAction)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

// MARK: - Typography & Buttons

struct OnboardingTitle: View {
    let title: LocalizedStringKey

    private let compact: Bool

    init(_ title: LocalizedStringKey, compact: Bool = false) {
        self.title = title
        self.compact = compact
    }

    var body: some View {
        Text(title)
            .font(compact ? .title.bold() : .largeTitle.bold())
            .tracking(compact ? -0.6 : -0.9)
            .accessibilityAddTraits(.isHeader)
            .foregroundStyle(HexTheme.textBase)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct OnboardingGlassPrimaryButton: View {
    let title: LocalizedStringKey
    var tint: Color = HexTheme.signalVermilionFill
    var foreground: Color = .white
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(enabled ? foreground : HexTheme.textMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(enabled ? tint : TellTheme.surfaceMuted, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(OnboardingPressStyle())
        .disabled(!enabled)
        .animation(HexMotion.reducedFade, value: enabled)
    }
}

struct OnboardingQuietButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .font(.body.weight(.medium))
        .foregroundStyle(HexTheme.textMuted)
        .buttonStyle(.plain)
    }
}

struct OnboardingPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

/// An onboarding step's scrolling middle above its fixed button: centred when it fits, and
/// when it does not (large text), a soft edge says more waits below instead of a hard cut.
private struct OnboardingScrollEdge: ViewModifier {
    @State private var moreBelow = false
    @ScaledMetric(relativeTo: .body) private var fade: CGFloat = 28

    func body(content: Content) -> some View {
        content
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.bottom
                    - geometry.contentOffset.y - geometry.containerSize.height > 2
            } action: { _, below in
                moreBelow = below
            }
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(moreBelow ? 0 : 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: fade)
                }
            }
    }
}

extension View {
    func onboardingScrollEdge() -> some View { modifier(OnboardingScrollEdge()) }
}
