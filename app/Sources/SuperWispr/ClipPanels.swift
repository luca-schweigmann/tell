import AppKit
import AVFoundation
import SwiftUI
import TellClips

/// Globale CG-Koordinaten (oben links am Hauptdisplay) ↔ AppKit (unten links am Hauptdisplay)
enum ClipScreenSpace {
    static var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func appKit(_ cg: CGRect) -> NSRect { NSRect(x: cg.minX, y: mainHeight - cg.maxY, width: cg.width, height: cg.height) }
    static func cg(_ ns: NSRect) -> CGRect { CGRect(x: ns.minX, y: mainHeight - ns.maxY, width: ns.width, height: ns.height) }
    static func cgPoint(_ ns: NSPoint) -> CGPoint { CGPoint(x: ns.x, y: mainHeight - ns.y) }
    static func screen(containing cg: CGRect) -> NSScreen? {
        let ns = appKit(cg)
        return NSScreen.screens.max { $0.frame.intersection(ns).area < $1.frame.intersection(ns).area }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// Schwebendes Tell-Panel: aktiviert die App nicht, bleibt über Vollbild-Apps, ist für jede Bildschirmaufnahme unsichtbar
/// (`sharingType = .none`), damit nie ein Tell-Bedienelement im Clip landet.
class ClipFloatingPanel: NSPanel {
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    init(size: NSSize, level: NSWindow.Level = .statusBar) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        sharingType = .none
    }
}

/// SwiftUI-Inhalt in einem schwebenden Panel, Größe folgt dem Inhalt
@MainActor
final class ClipHostedPanel<Content: View> {
    let panel: ClipFloatingPanel
    let host: NSHostingView<Content>

    init(_ content: Content, acceptsKey: Bool = false, movable: Bool = false) {
        host = NSHostingView(rootView: content)
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        panel = ClipFloatingPanel(size: size)
        panel.acceptsKey = acceptsKey
        panel.isMovableByWindowBackground = movable
        panel.contentView = host
        panel.setContentSize(size)
    }

    func update(_ content: Content) {
        host.rootView = content
        panel.setContentSize(host.fittingSize)
    }

    /// Mitte oben bzw. unten auf einem Display (AppKit-Rahmen des Displays)
    func place(on screen: NSScreen?, top: Bool, margin: CGFloat = 64) {
        guard let screen = screen ?? NSScreen.main else { return }
        let size = host.fittingSize
        let f = screen.visibleFrame
        let y = top ? f.maxY - size.height - margin : f.minY + margin
        panel.setFrame(NSRect(x: (f.midX - size.width / 2).rounded(), y: y.rounded(), width: size.width, height: size.height), display: true)
    }

    func show(key: Bool = false) {
        if key { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
    }

    func close() { panel.orderOut(nil) }
}

// MARK: - Kamera-Bubble (Vorschau, frei verschiebbar)

/// Live-Vorschau der Kamera über `AVCaptureVideoPreviewLayer`, rund oder abgerundet, gespiegelt wie ein Spiegel.
/// Ziehen verschiebt sie; die neue Lage geht als normiertes Layout an die Aufnahme (Compositor setzt dort das echte Bild).
final class ClipBubbleView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    var shape: CameraBoxLayout.Shape = .circle { didSet { updateMask() } }
    var fullscreenBadge = false { didSet { badge.isHidden = !fullscreenBadge } }
    var onDragged: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    private var dragStart: NSPoint?
    private var frameStart: NSRect?
    private let rim = CAShapeLayer()
    private let badge = CATextLayer()

    init(session: AVCaptureSession?) {
        preview = AVCaptureVideoPreviewLayer()
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        preview.session = session
        preview.videoGravity = .resizeAspectFill
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        layer?.addSublayer(preview)
        rim.fillColor = nil
        rim.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
        rim.lineWidth = 2
        layer?.addSublayer(rim)
        badge.string = "Vollbild im Video"
        badge.fontSize = 11
        badge.alignmentMode = .center
        badge.foregroundColor = NSColor.white.cgColor
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        badge.cornerRadius = 9
        badge.isHidden = true
        badge.contentsScale = 2
        layer?.addSublayer(badge)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        updateMask()
        badge.frame = CGRect(x: bounds.midX - 62, y: 12, width: 124, height: 18)
        CATransaction.commit()
    }

    private func updateMask() {
        let radius = shape == .circle ? min(bounds.width, bounds.height) / 2 : bounds.height * CameraBoxLayout.rectCornerFraction
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
        rim.path = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: max(0, radius - 1), cornerHeight: max(0, radius - 1), transform: nil)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        frameStart = window?.frame
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let s = dragStart, let f = frameStart else { return }
        let p = NSEvent.mouseLocation
        onDragged?(NSPoint(x: f.minX + p.x - s.x, y: f.minY + p.y - s.y))
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil { NSCursor.pop() }
        dragStart = nil
        frameStart = nil
        onDragEnded?()
    }
}

// MARK: - Bereichswahl

/// Bildschirm abdunkeln, Bereich aufziehen, an acht Griffen nachjustieren oder verschieben. ⏎ übernimmt, Esc bricht ab.
/// Maße in Punkten am Rahmen, Ausgabe in globalen CG-Koordinaten.
@MainActor
final class ClipRegionPicker {
    private var panels: [ClipFloatingPanel] = []
    private var completion: ((CGRect?) -> Void)?
    private(set) var region: CGRect?
    private var monitor: Any?

    func begin(initial: CGRect?, completion: @escaping (CGRect?) -> Void) {
        end()
        self.completion = completion
        region = initial
        for screen in NSScreen.screens {
            let p = ClipFloatingPanel(size: screen.frame.size, level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
            p.acceptsKey = true
            p.ignoresMouseEvents = false
            let view = ClipRegionView(frame: NSRect(origin: .zero, size: screen.frame.size), screenFrame: screen.frame, owner: self)
            p.contentView = view
            p.setFrame(screen.frame, display: false)
            p.orderFrontRegardless()
            panels.append(p)
        }
        panels.first?.makeKey()
        NSCursor.crosshair.push()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            switch e.keyCode {
            case 53: self.finish(nil); return nil
            case 36, 76: if let r = self.region { self.finish(r) }; return nil
            default: return e
            }
        }
    }

    fileprivate func update(_ r: CGRect?) {
        region = r
        for p in panels { p.contentView?.needsDisplay = true }
    }

    fileprivate func finish(_ r: CGRect?) {
        let c = completion
        completion = nil
        end()
        c?(r)
    }

    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if !panels.isEmpty { NSCursor.pop() }
        for p in panels { p.orderOut(nil); p.close() }
        panels.removeAll()
    }

    /// Display, auf dem der Bereich liegt (für ScreenCaptureKit)
    static func display(for region: CGRect) -> (id: CGDirectDisplayID, frame: CGRect)? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return nil }
        let best = ids.prefix(Int(count)).max { a, b in
            CGDisplayBounds(a).intersection(region).width * CGDisplayBounds(a).intersection(region).height
                < CGDisplayBounds(b).intersection(region).width * CGDisplayBounds(b).intersection(region).height
        }
        return best.map { ($0, CGDisplayBounds($0)) }
    }

    /// Rahmen, Abdunklung und Maße zeichnen (auch für den Offscreen-Render)
    static func draw(region: CGRect?, in ctx: CGContext, bounds: CGRect, toLocal: (CGRect) -> CGRect) {
        // Abdunkeln mit Loch (even-odd): klar auch dort, wo die Ebene schon Inhalt trägt
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addRect(bounds)
        if let region { ctx.addRect(toLocal(region)) }
        ctx.fillPath(using: .evenOdd)
        guard let region else { return }
        let r = toLocal(region)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(r.insetBy(dx: -0.75, dy: -0.75))
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.5)
        ctx.stroke(r.insetBy(dx: -1.75, dy: -1.75))
        // Griffe
        let pts = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
                   CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
        for p in pts {
            let h = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: h)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.3).cgColor)
            ctx.setLineWidth(0.5)
            ctx.strokeEllipse(in: h)
        }
        // Maße unter dem Rahmen
        let label = "\(Int(region.width)) × \(Int(region.height))   ⏎ übernehmen   Esc abbrechen" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let size = label.size(withAttributes: attrs)
        var box = CGRect(x: r.midX - size.width / 2 - 10, y: r.minY - size.height - 18, width: size.width + 20, height: size.height + 8)
        if box.minY < bounds.minY + 6 { box.origin.y = r.minY + 10 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        label.draw(at: NSPoint(x: box.minX + 10, y: box.minY + 4), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }
}

private final class ClipRegionView: NSView {
    let screenFrame: NSRect
    weak var owner: ClipRegionPicker?
    private var anchor: CGPoint?
    private var handle: ClipGeometry.Handle?
    private var last: CGPoint?

    init(frame: NSRect, screenFrame: NSRect, owner: ClipRegionPicker) {
        self.screenFrame = screenFrame
        self.owner = owner
        super.init(frame: frame)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var displayBounds: CGRect { ClipScreenSpace.cg(screenFrame) }

    override func mouseDown(with event: NSEvent) {
        let p = ClipScreenSpace.cgPoint(NSEvent.mouseLocation)
        if event.clickCount == 2, let r = owner?.region, r.contains(p) { owner?.finish(r); return }
        if let r = owner?.region, let h = ClipGeometry.handle(at: p, of: r, tolerance: 9) {
            handle = h
            last = p
        } else {
            handle = nil
            anchor = p
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = ClipScreenSpace.cgPoint(NSEvent.mouseLocation)
        if let handle, let last, let r = owner?.region {
            owner?.update(ClipGeometry.resize(r, handle: handle, by: CGSize(width: p.x - last.x, height: p.y - last.y), within: displayBounds))
            self.last = p
        } else if let anchor {
            owner?.update(ClipGeometry.region(from: anchor, to: p, within: displayBounds) ?? owner?.region)
        }
    }

    override func mouseUp(with event: NSEvent) {
        anchor = nil
        handle = nil
        last = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let frame = screenFrame
        let mine = owner?.region.flatMap { $0.intersects(ClipScreenSpace.cg(frame)) ? $0 : nil }
        ClipRegionPicker.draw(region: mine, in: ctx, bounds: bounds) { cg in
            let ns = ClipScreenSpace.appKit(cg)
            return ns.offsetBy(dx: -frame.minX, dy: -frame.minY)
        }
    }
}
