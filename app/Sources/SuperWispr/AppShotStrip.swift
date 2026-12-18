import AppKit
import SwiftUI

/// Übersicht der gemachten Bilder neben der Pille: Nummer, Miniatur mit Markierungen, ✕ verwirft, Klick öffnet wieder.
@MainActor
final class AppShotStrip {
    private var panel: ClipHostedPanel<AppShotStripView>?

    func update(_ s: AppShotSession, beside pill: NSRect, on screen: NSScreen?, legend: Bool) {
        guard s.count > 0 else { close(); return }
        let items = s.frames.enumerated().map { i, f in
            AppShotStripView.Item(id: f.id, number: i + 1, image: f.thumbnail, current: f === s.current, marks: f.drawing.spots.count)
        }
        let area = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        guard area.width > 32, area.height > 0 else { close(); return }
        let view = AppShotStripView(items: items, canReopen: s.options.draw, maxWidth: area.width - 32,
                                    open: { [weak s] in s?.reopen($0) }, discard: { [weak s] in s?.discard($0) })
        if let panel { panel.update(view) } else { panel = ClipHostedPanel(view) }
        guard let panel else { return }
        let frame = Self.frame(size: panel.host.fittingSize, beside: pill, in: area, legend: legend)
        panel.panel.hasShadow = true
        panel.panel.setFrame(frame, display: true)
        panel.show()
    }

    /// Die Legende liegt immer zwischen Pille und Streifen, auch am unteren Bildschirmrand.
    static func frame(size: NSSize, beside pill: NSRect, in area: NSRect, legend: Bool) -> NSRect {
        let margin = DS.Shots.gap
        let gap = margin + (legend ? AppShotLegend.height + AppShotLegend.gap : 0)
        let x = pill.midX - size.width / 2
        let y = pill.midY > area.midY ? pill.minY - gap - size.height : pill.maxY + gap
        return NSRect(x: min(max(x.rounded(), area.minX + margin), area.maxX - size.width - margin),
                      y: min(max(y.rounded(), area.minY + margin), area.maxY - size.height - margin),
                      width: size.width, height: size.height)
    }

    func close() { panel?.close(); panel = nil }
}

extension AppShotSession {
    /// Was die Pille während eines App-Shots sagt: zeichnen oder frei bedienen, welches Bild, wie viele
    func pillTarget(_ base: String) -> String {
        func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : (b.isEmpty ? a : "\(a), \(b)") }
        let have = count > 0 ? AppShotChipMode.shots(count) : ""
        if mode == .drawing, let n = currentNumber { return AppShotChipMode.label(.draw, join(base, "Bild \(n)")) }
        if options.draw, locked == nil { return AppShotChipMode.label(.free, join(base.isEmpty ? "Frei bedienen" : base, have)) }
        return join(base.isEmpty ? "App-Shot" : base, have)
    }
}

struct AppShotStripView: View {
    struct Item: Identifiable, Equatable {
        var id: Int
        var number: Int
        var image: CGImage?
        var current: Bool
        var marks: Int
    }
    private static let tile = CGSize(width: 84, height: 54)

    var items: [Item]
    var canReopen: Bool
    var maxWidth: CGFloat
    var open: (Int) -> Void
    var discard: (Int) -> Void

    /// Zehn Bilder passen ab 640 pt. Bei mehr Bildern bleiben Nummer und Schließen
    /// getrennt, der vorhandene horizontale Scrollbereich zeigt das neueste Bild.
    private var availableWidth: CGFloat {
        min(maxWidth, 10 * (Self.tile.width + DS.Shots.gap) + DS.Shots.gap)
    }

    var tileWidth: CGFloat {
        let slot = floor((availableWidth - DS.Shots.gap) / CGFloat(max(items.count, 1)))
        return min(Self.tile.width, max(DS.Shots.minimumWidth, slot - DS.Shots.gap))
    }

    private var width: CGFloat {
        min(availableWidth, CGFloat(items.count) * (tileWidth + DS.Shots.gap) + DS.Shots.gap)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Shots.stripRadius, style: .continuous)
        if #available(macOS 26, *) {
            strip.modifier(GlassControlSurface(shape: shape, vibrancy: true))
        } else {
            strip.background { ZStack { HUDMaterial(); Rectangle().fill(DS.pillGlass) }.clipShape(shape) }
                .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false))
                .environment(\.colorScheme, .dark)
        }
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Shots.gap) { ForEach(items) { tile($0).id($0.id) } }.padding(DS.Shots.gap)
            }
            .onChange(of: items.last?.id, initial: true) { _, id in if let id { proxy.scrollTo(id, anchor: .trailing) } }
        }
        .frame(width: width, height: Self.tile.height + 2 * DS.Shots.gap)
    }

    private func tile(_ i: Item) -> some View {
        Button { open(i.id) } label: {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if let image = i.image { Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit) }
                else { ProgressView().controlSize(.small) }
            }
            .frame(width: tileWidth, height: Self.tile.height)
            // Eine geschwärzte Miniatur ersetzt die alte sofort, auch beim Wechsel der Bildbreite.
            .transaction { $0.animation = nil }
            .clipShape(RoundedRectangle(cornerRadius: DS.Shots.tileRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.Shots.tileRadius, style: .continuous)
                .strokeBorder(i.current ? DS.vermilion : DS.hairline, lineWidth: i.current ? 2 : 0.5))
            .overlay(alignment: .bottomLeading) {
                Text("\(i.number)").font(DS.Typo.pillMicro).foregroundStyle(.white)
                    .padding(.horizontal, DS.Shots.badgeSide).padding(.vertical, DS.Shots.badgeTop).background(DS.pillTop, in: Capsule()).padding(DS.Shots.badgeMargin)
            }
        }
        .buttonStyle(.plain)
        .disabled(!canReopen)
        .accessibilityLabel("Bild \(i.number)\(i.current ? ", offen" : "")\(i.marks > 0 ? ", \(i.marks) Markierungen" : "")")
        .overlay(alignment: .topTrailing) {
            Button { discard(i.id) } label: {
                Image(systemName: "xmark").font(DS.Shots.closeFont).foregroundStyle(.white)
                    .frame(width: 18, height: 18).background(DS.pillTop, in: Circle())
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Bild \(i.number) verwerfen")
        }
    }
}
