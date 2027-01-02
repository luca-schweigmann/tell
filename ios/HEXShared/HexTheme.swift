import SwiftUI
import UIKit

/// Light- and dark-adaptive palette for Tell's companion app: native Apple light surfaces
/// in Light Mode, refined Obsidian in Dark Mode, and Signal Vermilion for active voice state.
enum TellTheme {
    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    static let bgDeep = dynamic(
        light: .systemGroupedBackground,
        dark: rgb(0x0A0B0D)
    )
    static let bgBase = dynamic(
        light: .secondarySystemGroupedBackground,
        dark: rgb(0x111316)
    )
    static let layer01 = dynamic(
        light: .tertiarySystemGroupedBackground,
        dark: rgb(0x17191D)
    )
    static let layer02 = dynamic(
        light: rgb(0xE4E6EC),
        dark: rgb(0x202329)
    )

    static let textBase = dynamic(
        light: .label,
        dark: UIColor.white.withAlphaComponent(0.94)
    )
    static let textMuted = dynamic(
        light: rgb(0x565960),
        dark: rgb(0xABADB3)
    )
    static let textFaint = dynamic(
        light: .tertiaryLabel,
        dark: UIColor.white.withAlphaComponent(0.36)
    )

    static let borderWeak = dynamic(
        light: UIColor.black.withAlphaComponent(0.07),
        dark: UIColor.white.withAlphaComponent(0.06)
    )

    /// Adaptive subtle/muted/strong capsule & banner fills (replacing dark-only white opacity fills).
    static let surfaceSubtle = dynamic(
        light: UIColor.black.withAlphaComponent(0.045),
        dark: UIColor.white.withAlphaComponent(0.055)
    )
    static let surfaceMuted = dynamic(
        light: UIColor.black.withAlphaComponent(0.075),
        dark: UIColor.white.withAlphaComponent(0.09)
    )
    static let surfaceStrong = dynamic(
        light: UIColor.black.withAlphaComponent(0.12),
        dark: UIColor.white.withAlphaComponent(0.15)
    )

    static let bgContrast = dynamic(
        light: rgb(0x111316),
        dark: UIColor.white.withAlphaComponent(0.96)
    )
    static let textContrast = dynamic(
        light: .white,
        dark: rgb(0x0A0B0D)
    )

    static let danger = dynamic(
        light: rgb(0xE03E2D),
        dark: rgb(0xFF453A)
    )
    static let dangerSurface = dynamic(
        light: rgb(0xE03E2D, alpha: 0.12),
        dark: rgb(0xE54D42, alpha: 0.14)
    )
    /// Tell Signal Vermilion for warm/active voice state (#D63A24 light, #FF5232 dark).
    static let signalVermilion = dynamic(
        light: rgb(0xD63A24),
        dark: rgb(0xFF5232)
    )
    /// Alias kept for the warm/active voice indicator (D-008).
    static let warmMic = signalVermilion
    /// Vermilion fill under white text (Stop, widget „Aufnehmen“). The bright dark-mode vermilion
    /// gives small white text only 3.4:1; #D63A24 keeps 4.6:1 in both modes (Oracle #5 P2.2).
    static let signalVermilionFill = Color(uiColor: rgb(0xD63A24))
    static let success = dynamic(
        light: rgb(0x28A745),
        dark: rgb(0x34C759)
    )

    static let cardRadius: CGFloat = 18
    static let controlRadius: CGFloat = 8.5
    /// The horizontal inset of every full-screen page and sheet in the app.
    static let pageMargin: CGFloat = 16

    static func formatClock(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    static func formatRemaining(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(ceil(seconds)))
        if clamped >= 3600 {
            let mins = (clamped % 3600) / 60
            return mins == 0
                ? String(format: String(localized: "%lldh"), clamped / 3600)
                : String(format: String(localized: "%lldh %lldm"), clamped / 3600, mins)
        }
        if clamped >= 90 {
            return String(format: String(localized: "%lldm"), (clamped + 59) / 60)
        }
        return formatClock(TimeInterval(clamped))
    }
}

typealias HexTheme = TellTheme

/// Critically damped `(duration, bounce: 0)` springs shared across Tell iPhone surfaces.
enum HexMotion {
    static let stageDuration: Double = 0.28
    static let settleDuration: Double = 0.30
    static let trayDuration: Double = 0.25
    static let reducedDuration: Double = 0.18

    static let stage = Animation.spring(duration: stageDuration, bounce: 0.0)
    static let settle = Animation.spring(duration: settleDuration, bounce: 0.0)
    static let tray = Animation.spring(duration: trayDuration, bounce: 0.0)
    static let reducedFade = Animation.easeInOut(duration: reducedDuration)

    static func stageAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : stage
    }

    static func settleAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : settle
    }

    static func trayAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : tray
    }
}

/// Keeps a control permanently mounted and drives its visibility continuously via
/// opacity, subtle scale (`>= 0.90`), and soft blur (`<= 4 pt`), so interrupted
/// transitions retarget velocity smoothly and never flash in or out in one frame.
struct HexControlReveal: ViewModifier {
    var shown: Bool
    var reduceMotion: Bool
    var scale: CGFloat = 0.92
    var blur: CGFloat = 2.5
    var anchor: UnitPoint = .center

    @ViewBuilder
    func body(content: Content) -> some View {
        let base = content
            .opacity(shown ? 1.0 : 0.0)
            .scaleEffect(shown || reduceMotion ? 1.0 : scale, anchor: anchor)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
        if blur > 0 {
            base.blur(radius: (shown || reduceMotion) ? 0.0 : blur)
        } else {
            base
        }
    }
}

/// Keeps a top-bar tray or status item permanently mounted in a `ZStack` and
/// reveals it smoothly without layout jumps.
struct HexTrayReveal: ViewModifier {
    var shown: Bool
    var reduceMotion: Bool
    var offsetY: CGFloat = 3.5

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1.0 : 0.0)
            .offset(y: (shown || reduceMotion) ? 0.0 : offsetY)
            .blur(radius: (shown || reduceMotion) ? 0.0 : 2.5)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
    }
}

/// One recording surface for the app and the extension. UIKit draws the keyboard
/// directly, without hosting SwiftUI or allocating a second animation surface.
nonisolated enum TellRecordingCapsule {
    static var action: UIColor {
        UIColor { traits in
            traits.accessibilityContrast == .high
                ? UIColor(red: 0.65, green: 0.13, blue: 0.08, alpha: 1)
                : UIColor(red: 214/255, green: 58/255, blue: 36/255, alpha: 1)
        }
    }
    static let height: CGFloat = 52
    static let inset: CGFloat = 6
    static let control: CGFloat = height - 2 * inset
    static let doneWidth: CGFloat = 78
    static let waveGap: CGFloat = 6
    static let edgeFade: CGFloat = 28

    static func well(dark: Bool) -> UIColor {
        dark ? UIColor(white: 1, alpha: 0.05) : UIColor(white: 0, alpha: 0.055)
    }

    static func controlFill(dark: Bool, primary: Bool) -> UIColor {
        let opacity: CGFloat = primary ? (dark ? 0.15 : 0.12) : (dark ? 0.09 : 0.075)
        return UIColor(white: dark ? 1 : 0, alpha: opacity)
    }

    static func rim(dark: Bool) -> [UIColor] {
        [.black.withAlphaComponent(dark ? 0.30 : 0.09), .clear,
         .white.withAlphaComponent(dark ? 0.065 : 0.50)]
    }
}

/// Soft recessed capsule well for `TellVoiceWaveSwiftUI` that adapts naturally to both
/// dark and light host platters without opaque black holes or heavy box strokes.
struct HexRecessedWell: View {
    var isDark: Bool

    var body: some View {
        Capsule()
            .fill(Color(uiColor: TellRecordingCapsule.well(dark: isDark)))
            .overlay(alignment: .top) {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: TellRecordingCapsule.rim(dark: isDark).map { Color(uiColor: $0) },
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            }
    }
}

extension View {
    func hexControlReveal(
        _ shown: Bool,
        reduceMotion: Bool,
        scale: CGFloat = 0.92,
        blur: CGFloat = 2.5,
        anchor: UnitPoint = .center
    ) -> some View {
        modifier(
            HexControlReveal(
                shown: shown,
                reduceMotion: reduceMotion,
                scale: scale,
                blur: blur,
                anchor: anchor
            )
        )
    }

    func hexTrayReveal(_ shown: Bool, reduceMotion: Bool, offsetY: CGFloat = 3.5) -> some View {
        modifier(HexTrayReveal(shown: shown, reduceMotion: reduceMotion, offsetY: offsetY))
    }

    /// Soft horizontal fade mask on scroll strips so chips never crop hard at edges.
    func hexHorizontalEdgeFade(leading: CGFloat = 14, trailing: CGFloat = 18) -> some View {
        mask {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let l = min(0.25, max(0, leading / w))
                let r = max(0.75, min(1, 1 - trailing / w))
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: l),
                        .init(color: .black, location: r),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        }
    }
}

/// Tell's brand mark: whole apple with arrow through it (`TellMark`, D-008).
/// Quiet system ink at rest; Signal Vermilion apple when `coreColor` is provided (warm/recording).
struct HexMarkView: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 20
    var color: Color = TellTheme.textBase
    var coreColor: Color? = nil

    var body: some View {
        Canvas { context, canvasSize in
            let side = min(canvasSize.width, canvasSize.height)
            let unit = side / 18.0
            let ox = (canvasSize.width - side) * 0.5
            let oy = (canvasSize.height - side) * 0.5
            let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
            let inkColor = UIColor(color).resolvedColor(with: traits).cgColor
            let appleColor = coreColor.map { UIColor($0).resolvedColor(with: traits).cgColor } ?? inkColor
            context.withCGContext { cg in
                cg.saveGState()
                cg.translateBy(x: ox, y: oy)
                TellMark.draw(in: cg, unit: unit, ink: inkColor, apple: appleColor, stem: inkColor)
                cg.restoreGState()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

typealias TellMarkView = HexMarkView

/// Static braided dot-matrix glyph for WidgetKit / Live Activity surfaces
/// where SpringBoard renders archived display lists rather than Metal drawables.
struct HexDotMatrixBadge: View {
    var columns: Int = 21
    var rows: Int = 7
    var pitch: CGFloat = 2.6
    var cooling: Bool = false

    var body: some View {
        Canvas { context, size in
            let midX = size.width * 0.5
            let midY = size.height * 0.5
            let halfRows = CGFloat(rows - 1) * 0.5
            let halfCols = CGFloat(columns - 1) * 0.5
            let tint = cooling
                ? SIMD3<Double>(0.76, 0.85, 0.98)
                : SIMD3<Double>(0.96, 0.93, 0.87)

            for i in 0..<columns {
                let xn = Double(i) / Double(max(1, columns - 1))
                let edge = sin(.pi * xn)
                let amp = (0.35 + 0.65 * sin(.pi * xn)) * Double(halfRows * 0.82)
                let yA = Double(halfRows) + amp * sin(2.0 * .pi * 1.45 * xn - 0.5)
                let yB = Double(halfRows) - amp * sin(2.0 * .pi * 1.45 * xn - 0.5)

                for j in 0..<rows {
                    let dA = abs(Double(j) - yA)
                    let dB = abs(Double(j) - yB)
                    let litA = exp(-(dA * dA) / 0.42)
                    let litB = exp(-(dB * dB) / 0.42)
                    let power = min(1.0, (1.0 - (1.0 - litA) * (1.0 - litB)) * (0.25 + 0.75 * edge))
                    let alpha = 0.07 * edge + 0.89 * pow(power, 0.9)
                    let r = (0.26 + 0.16 * pow(power, 0.6)) * Double(pitch)
                    let cx = midX + (CGFloat(i) - halfCols) * pitch
                    let cy = midY + (CGFloat(j) - halfRows) * pitch
                    let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color(red: tint.x, green: tint.y, blue: tint.z, opacity: alpha))
                    )
                }
            }
        }
        .frame(
            width: CGFloat(columns - 1) * pitch + 8,
            height: CGFloat(rows - 1) * pitch + 8
        )
        .accessibilityHidden(true)
    }
}
