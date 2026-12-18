import SwiftUI
import UIKit

// Shared building blocks for Tell's 3-step iOS 27 Liquid Glass onboarding.

/// Critically damped zero-bounce springs for onboarding transitions.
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

/// Keep the optional trailing action clear of the flight path.
struct OnboardingTopBar: View {
    let activeSegment: Int?
    let trailingTitle: LocalizedStringKey?
    let trailingAction: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            if let activeSegment {
                TellFlightProgress(step: activeSegment)
            }
            HStack {
                Spacer(minLength: 0)
                if let trailingTitle, let trailingAction {
                    Button(action: trailingAction) {
                        Text(trailingTitle)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .font(.body.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

// MARK: - Typography & Buttons

struct OnboardingTitle: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.title.weight(.semibold))
            .tracking(-0.4)
            .foregroundStyle(HexTheme.textBase)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Full-width primary action using iOS 26/27 `.glassProminent` with a clean iOS 18 fallback.
/// Never applies `scaleEffect(0.9x)` so Liquid Glass buttons grow and glow natively on press.
struct OnboardingGlassPrimaryButton: View {
    let title: LocalizedStringKey
    var tint: Color = HexTheme.bgContrast
    var foreground: Color = HexTheme.textContrast
    var enabled = true
    let action: () -> Void

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                Button(action: action) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.center)
                        .font(.headline)
                        .foregroundStyle(enabled ? foreground : HexTheme.textFaint)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(enabled ? tint : TellTheme.surfaceMuted)
                .disabled(!enabled)
            } else {
                Button(action: action) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.center)
                        .font(.headline)
                        .foregroundStyle(enabled ? foreground : HexTheme.textFaint)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(enabled ? tint : TellTheme.surfaceMuted, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(OnboardingPressStyle())
                .disabled(!enabled)
            }
        }
        .animation(HexMotion.reducedFade, value: enabled)
    }
}

struct OnboardingQuietButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
            .font(.body.weight(.medium))
            .foregroundStyle(HexTheme.textMuted)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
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
