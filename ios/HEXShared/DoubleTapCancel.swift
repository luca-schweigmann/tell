import SwiftUI

struct DoubleTapCancel {
    static let threshold: TimeInterval = 30.0
    static let window: TimeInterval = 2.5

    enum Action { case confirm, cancel }
    private var firstTap: TimeInterval?
    var isArmed: Bool { firstTap != nil }

    mutating func tap(startedAt: TimeInterval, now: TimeInterval) -> Action {
        if now >= startedAt + Self.threshold {
            if let firstTap, now >= firstTap, now <= firstTap + Self.window {
                reset()
                return .cancel
            }
            firstTap = now
            return .confirm
        }
        reset()
        return .cancel
    }

    mutating func reset() { firstTap = nil }
}

@MainActor @Observable
final class CancelConfirmation {
    private var state = DoubleTapCancel()
    @ObservationIgnored private var timeout: Task<Void, Never>?
    var isArmed: Bool { state.isArmed }

    static let promptWidth: CGFloat = 74
    static var announcement: String { String(localized: "Tap again to cancel dictation") }
    var accessibilityLabel: String {
        isArmed ? Self.announcement : String(localized: "Cancel dictation")
    }

    func shouldCancel(startedAt: TimeInterval, now: TimeInterval) -> Bool {
        timeout?.cancel()
        switch state.tap(startedAt: startedAt, now: now) {
        case .cancel:
            timeout = nil
            return true
        case .confirm:
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(DoubleTapCancel.window)) } catch { return }
                self?.reset()
            }
            UIAccessibility.post(notification: .announcement, argument: Self.announcement)
            return false
        }
    }

    func reset() {
        guard isArmed else { return }
        timeout?.cancel()
        timeout = nil
        state.reset()
    }
}

/// Keep the original target tappable. Only the space towards the wave grows.
struct CancelDictationButton<Icon: View>: View {
    let confirmation: CancelConfirmation
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Button(action: action) {
            if confirmation.isArmed {
                Text("Tap again")
                    .font(.system(size: 13, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                    .frame(width: CancelConfirmation.promptWidth, height: 40)
                    .background(.primary.opacity(0.09), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            } else {
                icon()
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(confirmation.accessibilityLabel)
    }
}
