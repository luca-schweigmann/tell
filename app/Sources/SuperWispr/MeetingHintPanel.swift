import AppKit
import Combine
import SwiftUI
import TellMeetings

/// Call erkannt oder Termin in einer Minute: kleine Obsidian-Kapsel oben rechts („Call in Zoom“, „Termin: Jour fixe“,
/// „Notizen starten“, ×). Kein Autostart (§ 201 StGB):
/// Mikrofon und Systemaudio öffnen sich erst nach dem Klick. Das Panel stiehlt nie den Fokus.
@MainActor
final class MeetingHintPanelController {
    static let size = NSSize(width: 340, height: 46)
    private let panel: HUDPanel
    private let meetings: MeetingsController
    private var observation: AnyCancellable?

    init(meetings: MeetingsController) {
        self.meetings = meetings
        panel = HUDPanel(size: Self.size)
        panel.ignoresMouseEvents = false
        panel.level = .floating
        panel.alphaValue = 0
        let view = MeetingHintView(meetings: meetings)
        let host = HUDHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentView = host
        observation = meetings.$suggestion.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] s in
            MainActor.assumeIsolated { self?.update(s) }
        }
    }

    private func update(_ s: MeetingSuggestion?) {
        if let s, !meetings.isRecording { show(s) } else { hide() }
    }

    private func show(_ s: MeetingSuggestion) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        let origin = NSPoint(x: vf.maxX - Self.size.width - 16, y: vf.maxY - Self.size.height - 12)
        panel.setFrame(NSRect(origin: origin, size: Self.size), display: false)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = DS.reducedMotion ? 0.12 : 0.2
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: "\(s.headline). Notizen starten?"])
    }

    private func hide() {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = DS.Motion.pillOutDuration
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in MainActor.assumeIsolated { panel.orderOut(nil) } })
    }
}

struct MeetingHintView: View {
    @ObservedObject var meetings: MeetingsController
    /// Offscreen-Render ohne NSVisualEffectView (wie RenderHUD), sonst ragt dessen Kante aus der Kapsel
    var vibrancy = true
    @State private var hoverClose = false

    var body: some View {
        HStack(spacing: 10) {
            TellStateMark(state: .ready, size: 16)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: meetings.startFromSuggestion) {
                Text("Notizen starten")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.pillBottom)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(Capsule().fill(DS.platinum))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Button(action: meetings.dismissSuggestion) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(hoverClose ? 0.9 : 0.5))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoverClose = $0 }
            .accessibilityLabel("Hinweis ausblenden")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(width: MeetingHintPanelController.size.width - 12, height: 38)
        .background(PillChrome(style: .compact, vibrancy: vibrancy))   // gleiches Glas wie die Aufnahme-Pille
        .modifier(PillDepth(style: .compact, glow: 0))
        .frame(width: MeetingHintPanelController.size.width, height: MeetingHintPanelController.size.height)
        .environment(\.colorScheme, .dark)
    }

    private var title: String { meetings.suggestion?.headline ?? "Call erkannt" }
}
