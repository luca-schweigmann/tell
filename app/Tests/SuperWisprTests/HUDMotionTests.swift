import AppKit
import SwiftUI
import XCTest
@testable import SuperWispr

/// Zeichnet die ausgelieferte `HUDView` Bild für Bild, ohne Fenster auf dem Bildschirm. Breiten gelten für Glas (macOS 26).
@MainActor
final class HUDMotionTests: XCTestCase {
    /// Sichtbarer Bereich der Pille (pt) und größte Deckkraft eines Bilds.
    private struct Frame { var left: CGFloat = 0, right: CGFloat = 0, ink: CGFloat = 0; var width: CGFloat { right - left } }

    @MainActor private final class Stage {
        let model = HUDModel()
        let host: NSView
        let window: NSWindow
        init(reduced: Bool, anchor: HUDAnchor = .topCenter) {
            model.anchor = anchor
            model.audio = .waiting
            host = NSHostingView(rootView: HUDView(model: model, reduced: reduced))
            host.frame = NSRect(origin: .zero, size: HUDController.panelSize)
            window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            wait(0.05)
        }
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func frame() -> Frame {
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            var out: Frame?
            for x in 0..<rep.pixelsWide {
                var ink: CGFloat = 0
                for y in stride(from: 0, to: rep.pixelsHigh, by: 2) { ink = max(ink, rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) }
                guard ink > 0.04 else { continue }
                let left = out?.left ?? CGFloat(x) / scale
                out = Frame(left: left, right: CGFloat(x + 1) / scale, ink: max(ink, out?.ink ?? 0))
            }
            return out ?? Frame()
        }
        /// Bilder mit sichtbarer Pille ab der Änderung, das letzte zeigt den Ruhezustand.
        func film(_ duration: Double = 0.2, _ act: () -> Void) -> [Frame] {
            let end = CACurrentMediaTime() + duration; act()
            var out: [Frame] = []
            while CACurrentMediaTime() < end { wait(0.008); out.append(frame()) }
            wait(0.2)
            return (out + [frame()]).filter { $0.ink > 0 }
        }
        /// Wie `HUDController.hide()`: ausblenden, nach 0,3 s abräumen. Eine kürzere Pause unterbricht das.
        func hide(pause: Double) {
            model.phase = .hidden
            wait(pause)
            guard pause >= 0.3 else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { model.orderedOut = true }
            wait(0.05)
        }
        /// Wie `present()` + `apply()`: `orderFront` zeichnet schon, bevor der neue Zustand gesetzt ist.
        func show(_ phase: HUDPhase) {
            wait(0.02)
            model.phase = phase
        }
    }

    private let waiting = HUDPhase.recording(mode: .default, locked: false)

    /// 23.12.2026, Tell: Beim Einblenden schien „Ziehen zum Andocken“ (221 pt breit) durch die 36 pt breite Pille.
    /// Alle Wege ins Auftauchen: vorheriger Zustand × Pause (mitten im Ausblenden, unsichtbar, abgeräumt) × Anker × Bewegung.
    /// Referenz: Jedes sichtbare Bild liegt dort, wo die Pille zur Ruhe kommt.
    func testAppearingPillStandsAtItsPlaceFromTheFirstFrame() throws {
        for reduced in [false, true] {
            for anchor in [HUDAnchor.topCenter, .topRight] {
                let s = Stage(reduced: reduced, anchor: anchor)
                for (before, pause) in [(nil, 0.3), (HUDPhase.preview, 0.03), (.preview, 0.21), (.preview, 0.3),
                                        (.processing(mode: .default), 0.03), (.processing(mode: .default), 0.21),
                                        (.done(ms: 74), 0.3)] as [(HUDPhase?, Double)] {
                    if let before { s.show(before); s.wait(0.25) }
                    s.hide(pause: pause)
                    let note = "\(before.map { "\($0)" } ?? "Start"), Pause \(pause), \(anchor), reduziert \(reduced)"
                    let film = s.film { s.show(waiting) }
                    let rest = try XCTUnwrap(film.last, note)
                    XCTAssertEqual(rest.width, 36, accuracy: 2, note)
                    XCTAssertGreaterThan(film.map(\.left).min() ?? 0, rest.left - 4, note)
                    XCTAssertLessThan(film.map(\.right).max() ?? 0, rest.right + 4, note)
                }
            }
        }
    }

    /// 23.12.2026, Tell: Text → fertig schrumpfte trotz „Bewegung reduzieren“ sichtbar (`DESIGN.md`, Reduced Motion).
    func testReducedMotionNeverAnimatesTheWidth() {
        for reduced in [true, false] {
            let s = Stage(reduced: reduced)
            var morphed = false
            for _ in 0..<3 where !morphed {
                s.show(.processing(mode: .default))
                s.wait(0.4)
                XCTAssertGreaterThan(s.frame().width, 100)
                let film = s.film { s.show(.done(ms: 74)) }
                XCTAssertEqual(film.last?.width ?? 0, 36, accuracy: 2)
                if reduced { XCTAssertLessThan(film.map(\.width).max() ?? 0, 40) }
                morphed = film.contains { $0.width > 100 && $0.ink < 0.9 }   // beide Zustände halb überblendet
            }
            XCTAssertEqual(morphed, !reduced, "Nur normal wird übergeblendet")
        }
    }

    /// `AppController.abort` setzt den Mikrofonzustand auf „live“ und blendet aus. Der Inhalt geht dabei weich mit,
    /// statt sofort auf die Breite der Welle (146 pt) zu springen.
    func testAbortDoesNotJumpToAnotherWidth() {
        let states: [(String, (HUDModel) -> Void)] = [
            ("vor dem ersten Signal", { $0.audio = .waiting }), ("kein Signal", { $0.audio = .noSignal }),
            ("zweites Esc", { $0.audio = .live; $0.cancelHintUntil = ProcessInfo.processInfo.systemUptime + 9 })]
        for (name, set) in states {
            let s = Stage(reduced: false)
            var soft = false
            for _ in 0..<3 where !soft {
                s.show(waiting)
                set(s.model)
                s.wait(0.4)
                let before = s.frame().width
                let film = s.film { s.model.audio = .live; s.model.phase = .hidden }
                soft = abs((film.first?.width ?? 0) - before) < 20
            }
            XCTAssertTrue(soft, name)
        }
    }

    /// Ein- und Ausblenden bleiben in beiden Modi weich: mindestens ein halb deckendes Bild (drei Versuche gegen Last).
    func testAppearingAndHidingStillFade() {
        for reduced in [false, true] {
            let s = Stage(reduced: reduced)
            var fadedIn = false, fadedOut = false
            for _ in 0..<3 where !(fadedIn && fadedOut) {
                let up = s.film { s.show(waiting) }
                let full = up.last?.ink ?? 0
                let soft = (full * 0.15)...(full * 0.85)
                fadedIn = fadedIn || up.contains { soft.contains($0.ink) }
                fadedOut = s.film { s.model.phase = .hidden }.contains { soft.contains($0.ink) } || fadedOut
                XCTAssertEqual(s.frame().ink, 0)
            }
            XCTAssertTrue(fadedIn, "Einblenden, reduziert \(reduced)")
            XCTAssertTrue(fadedOut, "Ausblenden, reduziert \(reduced)")
        }
    }
}
