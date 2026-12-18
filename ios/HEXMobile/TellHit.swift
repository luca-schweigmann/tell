import SwiftUI

/// One SVG silhouette at every size. A broad warm key light on the left,
/// a rim on the right and a recessed stem keep the fruit legible at 16 pt.
struct TellHit: View {
    enum Feedback { case none, single, practice }
    let size: CGFloat
    var feedback: Feedback = .none
    var arrow = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @State private var start: Date?
    @State private var settled = false
    private static let impact = 0.19

    var body: some View {
        let resting = feedback == .none || settled ? 1.0 : 0.0
        let night = scheme == .dark
        let ink = night ? Color(red: 1, green: 0.91, blue: 0.78) : Color(red: 0.18, green: 0.102, blue: 0.076)
        TimelineView(.animation(minimumInterval: 1 / 60, paused: reduced || start == nil)) { timeline in
            let t = start.map { timeline.date.timeIntervalSince($0) } ?? resting
            let time = reduced ? 1 : t
            Canvas { context, _ in
                context.translateBy(x: size, y: size * 0.35)
                let u = size / 18
                let fruit = Path(TellMark.apple(unit: u))
                let bounds = fruit.boundingRect
                let flight = min(1, max(0, time / Self.impact))
                let dt = max(0, time - Self.impact)
                let kick = sin(dt * 35) * exp(-12 * dt)
                context.translateBy(x: bounds.midX + size * 0.055 * kick, y: bounds.maxY - size * 0.019 * kick)
                context.rotate(by: .degrees(10 * kick))
                context.translateBy(x: -bounds.midX, y: -bounds.maxY)

                if arrow {
                    var shaft = context
                    shaft.clip(to: Path(TellMark.window(unit: u)))
                    shaft.opacity = min(1, flight * 5)
                    let shift = (1 - flight * flight) * 26 - 1.2 * sin(dt * 58) * exp(-13 * dt)
                    shaft.fill(Path(TellMark.arrow(unit: u, shift: shift)), with: .color(ink), style: .init(eoFill: true))
                }
                let center = CGPoint(x: bounds.minX + bounds.width * 0.33, y: bounds.minY + bounds.height * 0.24)
                context.fill(fruit, with: .radialGradient(Gradient(colors: [
                    Color(red: 1, green: 0.58, blue: 0.29),
                    Color(red: 1, green: 0.32, blue: 0.196),
                    Color(red: 0.86, green: 0.137, blue: 0.044),
                    Color(red: 0.6, green: 0.046, blue: 0.018),
                    Color(red: 1, green: 0.36, blue: 0.15)
                ]), center: center, startRadius: 0, endRadius: bounds.height * 0.87))
                context.fill(Path(TellMark.glint(unit: u)), with: .color(.white.opacity(0.83)))
                context.fill(Path(TellMark.stem(unit: u)), with: .color(ink))
            }
            .frame(width: size * 2.35, height: size * 2.35)
            .offset(x: -size * 0.325, y: size * 0.325)
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            guard feedback != .none, !settled else { return }
            defer {
                start = nil
                settled = true
            }
            do {
                // Wait for the input view to leave before the arrow crosses the header.
                if feedback == .practice { try await Task.sleep(for: .milliseconds(240)) }
                guard TellMomentFeedback.allowed else { return }
                if !reduced { start = Date() }
                if feedback == .practice { TellMomentFeedback.pulse(.light) }
                if !reduced || feedback == .practice { try await Task.sleep(for: .seconds(Self.impact)) }
                TellMomentFeedback.pulse(feedback == .practice ? .rigid : .medium)
                try await Task.sleep(for: .milliseconds(445))
            } catch { return }
        }
    }
}

struct TellFlightProgress: View {
    let step: Int
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<OnboardingStep.progressSegmentCount, id: \.self) { index in
                if index == step {
                    TellShaft().fill(HexTheme.warmMic).frame(width: 30, height: 9)
                } else {
                    Capsule().fill(index < step ? HexTheme.warmMic : HexTheme.textMuted.opacity(0.45))
                        .frame(width: 22, height: 2)
                }
            }
            TellHit(size: 30, arrow: false)
        }
        .accessibilityHidden(true)
    }
}
