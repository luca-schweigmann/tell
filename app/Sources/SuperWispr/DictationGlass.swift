import SwiftUI

/// The panel keeps handling drag, hover, VoiceOver and the lifetime of each result.
/// This view observes existing samples only. It never schedules a recording event.
@available(macOS 26, *)
struct DictationGlass: View {
    let pill: HUDPill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pillClock) private var sample
    @State private var returned = false
    static let meterWidth: CGFloat = 93
    static let lockWidth: CGFloat = 14

    /// Die Welle behält ihre Breite; das Schloss bekommt eigenen Platz statt die 18 Balken zu quetschen.
    static func slotWidth(locked: Bool) -> CGFloat {
        meterWidth + (locked ? lockWidth + DS.pillSpacing : 0)
    }

    private var waiting: Bool { pill.phase.isRecording && pill.audio == .waiting }
    private var listening: Bool { pill.phase.isRecording && pill.audio == .live }
    private var locked: Bool {
        if case .recording(_, true) = pill.phase { return true }
        return false
    }
    private var success: Bool {
        if case .done = pill.phase { return true }
        return false
    }

    var body: some View {
        let compact = success || (waiting && !locked)
        HStack(spacing: compact ? 0 : 8) {
            ZStack {
                if success && !returned {
                    TellStateMark(state: .hit, size: 18, onDark: false)
                } else {
                    mark.frame(width: 20, height: 20)
                        .scaleEffect(listening && !reduceMotion ? TellStateMark.breath(Float(HUDPill.glow(pill.phase, pill.levels))) : 1)
                }
            }
            .frame(width: 21, height: 21)
            .overlay(alignment: .bottomTrailing) {
                if pill.hovering && pill.phase.isRecording {
                    Button(action: pill.onCancel) {
                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                            .foregroundStyle(.background, .primary).frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Aufnahme abbrechen")
                }
            }
            if listening {
                // Äußere Breite und Zeichen bleiben fest; bei Schloss wächst der Slot um Schloss und Abstand.
                HStack(spacing: DS.pillSpacing) {
                    if locked { lock }
                    meter
                }
                .frame(width: Self.slotWidth(locked: locked))
                .transition(reduceMotion ? .opacity : .scale(scale: 0.95, anchor: .leading).combined(with: .opacity))
            } else if locked {
                lock
            } else if case .processing(_, let duration) = pill.phase {
                Text("Wandle um …")
                if let duration { Text(duration).monospacedDigit() }
            }
        }
        .font(.body.weight(.medium))
        .foregroundStyle(.primary)
        .fixedSize()
        .padding(.horizontal, compact ? 7.5 : 12)
        .frame(height: 36)
        .modifier(DictationSurface(vibrancy: pill.vibrancy))
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: waiting)
        .task(id: success) {
            returned = false
            guard success, sample == nil else { return }
            do { try await Task.sleep(for: .milliseconds(620)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(DS.Motion.confirmationReturn) { returned = true }
        }
    }

    private var mark: some View {
        let live = listening
        let ink = scheme == .dark ? Color.white : DS.pillInk
        return Canvas { context, size in
            context.withCGContext { cg in
                let unit = min(size.width, size.height) / 18
                let color = ink.resolve(in: .init()).cgColor
                TellMark.draw(in: cg, unit: unit, ink: color, apple: live ? DS.vermilionNS.cgColor : color)
            }
        }
    }

    private var lock: some View {
        Image(systemName: "lock.fill").font(.caption.bold()).fixedSize().frame(width: Self.lockWidth)
    }

    private var meter: some View {
        let timed = pill.elapsed >= 5
        let values = pill.levels
        let still = reduceMotion
        return HStack(spacing: DS.meterGap) {
            Canvas { context, size in
                let step = size.width / CGFloat(max(1, values.count))
                for (i, value) in values.enumerated() {
                    let level = still ? 0.35 : CGFloat(min(1, max(0, value)))
                    let h = 3 + (size.height - 3) * level
                    let box = CGRect(x: CGFloat(i) * step + step * 0.20, y: (size.height - h) / 2,
                                     width: step * 0.60, height: h)
                    context.fill(Path(roundedRect: box, cornerRadius: step / 2), with: .foreground)
                }
            }.frame(height: 19)
            if timed {
                Text(HUDPill.timer(pill.elapsed)).monospacedDigit().fixedSize()
            }
        }
    }
}

@available(macOS 26, *)
struct DictationSurface: ViewModifier {
    let vibrancy: Bool

    func body(content: Content) -> some View {
        content.modifier(GlassControlSurface(shape: Capsule(), vibrancy: vibrancy))
    }
}

@available(macOS 26, *)
struct GlassControlSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let vibrancy: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if !vibrancy || solid || contrast == .increased {
            content.background(.background, in: shape)
                .overlay(shape.strokeBorder(.primary, lineWidth: 1).allowsHitTesting(false))
        } else {
            let dark = scheme == .dark
            content.glassEffect(.regular, in: shape)
                .overlay {
                    shape.strokeBorder(.primary.opacity(dark ? 0.30 : 0.19), lineWidth: 0.8)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(dark ? 0.32 : 0.17), radius: 5, y: 2)
        }
    }
}
