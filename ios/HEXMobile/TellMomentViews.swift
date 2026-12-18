import SwiftUI
import UIKit

enum TellMomentFixture {
    static let name: String = {
        #if DEBUG && targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--snap-state"), index + 1 < args.count { return args[index + 1] }
        #endif
        return ""
    }()
}

@MainActor
enum TellMomentFeedback {
    static var allowed: Bool {
        let controller = DictationController.shared
        return (controller.phase == .ready || controller.phase == .modelRequired)
            && controller.isMeetingRecording?() != true
            && controller.pendingRecoveries.isEmpty
    }

    static var haptics: Bool {
        allowed && FullKeyboardSettings().haptics && UIApplication.shared.applicationState == .active
    }

    static func pulse(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard haptics else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

/// The hit apple leading a row: a calm mark, nothing hidden behind taps.
struct TellAppleTarget: View {
    var body: some View {
        TellHit(size: 27)
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
    }
}

/// One family for every empty screen: the resting apple, a short title, the plain
/// explanation, and at most one quiet line of Tell beneath it. Clarity first, then the wink.
struct TellQuietState: View {
    let title: String
    let text: String
    var aside: String?
    /// The arrow sits in the apple only where something was already hit (History).
    var arrow = false
    var topPadding: CGFloat = 48
    @ScaledMetric(relativeTo: .title3) private var mark: CGFloat = 42

    var body: some View {
        VStack(spacing: 8) {
            TellHit(size: min(mark, 58), arrow: arrow)
                .frame(height: min(mark, 58))
                .padding(.bottom, 10)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
            Text(text)
                .font(.body)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            if let aside {
                Text(aside)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.top, 6)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity)
        .padding(.top, topPadding)
        .padding(.bottom, 24)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// One light tap when something lands on the clipboard, only with haptics on in Tell's settings.
    func tellCopiedFeedback<Value: Equatable>(_ trigger: Value, copied: @escaping (Value) -> Bool) -> some View {
        sensoryFeedback(trigger: trigger) { _, value in
            copied(value) && FullKeyboardSettings().haptics ? .impact(weight: .light, intensity: 0.7) : nil
        }
    }
}
