import CoreGraphics
import Foundation
import Testing
@testable import TellClips

@Suite("Clip-Geometrie: Bereich, Kamera-Box, Auto-Zoom, Cursor, Mixer")
struct ClipGeometryTests {
    let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let second = CGRect(x: 1512, y: -200, width: 2560, height: 1440)

    @Test("Bereich: Ziehen in jede Richtung ergibt dasselbe Rechteck, geklemmt aufs Display, Klick ist keine Auswahl")
    func regionFromDrag() {
        let a = CGPoint(x: 100.4, y: 120.6), b = CGPoint(x: 900.2, y: 600.1)
        let r1 = ClipGeometry.region(from: a, to: b, within: display)
        let r2 = ClipGeometry.region(from: b, to: a, within: display)
        #expect(r1 == r2)
        #expect(r1 == CGRect(x: 100, y: 120, width: 801, height: 481))
        let out = ClipGeometry.region(from: CGPoint(x: 1400, y: 900), to: CGPoint(x: 3000, y: 2000), within: display)
        #expect(out == CGRect(x: 1400, y: 900, width: 112, height: 82))
        #expect(ClipGeometry.region(from: a, to: CGPoint(x: a.x + 3, y: a.y + 2), within: display) == nil)
        // zweites Display mit negativem Ursprung
        let r3 = ClipGeometry.region(from: CGPoint(x: 1600, y: -150), to: CGPoint(x: 2400, y: 300), within: second)
        #expect(r3 == CGRect(x: 1600, y: -150, width: 800, height: 450))
        #expect(ClipGeometry.displayLocal(r3!, displayFrame: second) == CGRect(x: 88, y: 50, width: 800, height: 450))
        #expect(ClipGeometry.global(CGRect(x: 88, y: 50, width: 800, height: 450), displayFrame: second) == r3)
    }

    @Test("Bereich: Griffe ändern exakt eine Kante, Verschieben behält die Größe, nie kleiner als 64 pt, nie aus dem Display")
    func regionHandles() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        #expect(ClipGeometry.resize(r, handle: .right, by: CGSize(width: 50, height: 99), within: display) == CGRect(x: 200, y: 200, width: 450, height: 300))
        #expect(ClipGeometry.resize(r, handle: .topLeft, by: CGSize(width: -20, height: -30), within: display) == CGRect(x: 180, y: 170, width: 420, height: 330))
        #expect(ClipGeometry.resize(r, handle: .bottom, by: CGSize(width: 0, height: -1000), within: display).height == ClipGeometry.minRegionSide)
        #expect(ClipGeometry.resize(r, handle: .left, by: CGSize(width: -1000, height: 0), within: display).minX == 0)
        let moved = ClipGeometry.resize(r, handle: .move, by: CGSize(width: 5000, height: 5000), within: display)
        #expect(moved.size == r.size && moved.maxX == display.maxX && moved.maxY == display.maxY)
        #expect(ClipGeometry.handle(at: CGPoint(x: 201, y: 199), of: r) == .topLeft)
        #expect(ClipGeometry.handle(at: CGPoint(x: 400, y: 503), of: r) == .bottom)
        #expect(ClipGeometry.handle(at: CGPoint(x: 400, y: 350), of: r) == .move)
        #expect(ClipGeometry.handle(at: CGPoint(x: 50, y: 50), of: r) == nil)
    }

    @Test("Ausgabegröße: Retina, höchstens 1080p, Seitenverhältnis bleibt, gerade Pixel für H.264")
    func outputSize() {
        let full = ClipGeometry.outputSize(points: CGSize(width: 1512, height: 982), scale: 2)
        #expect(full.width <= 1920 && full.height <= 1080)
        #expect(full.width % 2 == 0 && full.height % 2 == 0)
        #expect(abs(Double(full.width) / Double(full.height) - 1512.0 / 982.0) < 0.01)
        let small = ClipGeometry.outputSize(points: CGSize(width: 401, height: 301), scale: 2)
        #expect(small == (802, 602))
        let odd = ClipGeometry.outputSize(points: CGSize(width: 333, height: 211), scale: 1)
        #expect(odd == (332, 210))
        let tall = ClipGeometry.outputSize(points: CGSize(width: 600, height: 1600), scale: 2)
        #expect(tall.width <= 1080 && tall.height <= 1920)
        #expect(ClipGeometry.outputSize(points: .zero, scale: 2) == (2, 2))
        #expect(ClipGeometry.normalize(CGPoint(x: 300, y: 250), in: CGRect(x: 200, y: 200, width: 400, height: 100)) == CGPoint(x: 0.25, y: 0.5))
    }

    @Test("Kamera-Box: drei Größen, Bubble bleibt in der Fläche, Ziehen klemmt am Rand")
    func cameraBox() {
        let canvas = CGSize(width: 1920, height: 1080)
        var l = CameraBoxLayout.cornered(size: .small, shape: .circle, canvas: canvas)
        let f = l.frame(in: canvas)
        #expect(f.width == f.height && f.width == (1080 * 0.20).rounded())
        #expect(f.minX == l.margin(in: canvas) && f.maxY == canvas.height - l.margin(in: canvas))
        #expect(l.cornerRadius(in: canvas) == f.height / 2)
        let sizes = CameraBoxLayout.Size.allCases.map { s -> CGFloat in var x = l; x.size = s; return x.frame(in: canvas).height }
        #expect(sizes == sizes.sorted() && Set(sizes).count == 3)
        #expect(l.size.next == .medium && CameraBoxLayout.Size.large.next == .small)
        l.shape = .roundedRect
        let rect = l.frame(in: canvas)
        #expect(abs(rect.width / rect.height - CameraBoxLayout.rectAspect) < 0.02)
        #expect(l.cornerRadius(in: canvas) < rect.height / 2)
        let dragged = l.dragged(by: CGSize(width: 99_999, height: -99_999), in: canvas)
        let df = dragged.frame(in: canvas)
        #expect(df.maxX == canvas.width - l.margin(in: canvas) && df.minY == l.margin(in: canvas))
        let back = dragged.dragged(by: CGSize(width: -300, height: 200), in: canvas)
        #expect(abs(back.frame(in: canvas).minX - (df.minX - 300)) <= 1)
        var full = l
        full.fullscreen = true
        #expect(full.frame(in: canvas) == CGRect(origin: .zero, size: canvas))
        #expect(full.cornerRadius(in: canvas) == 0)
    }

    @Test("Kamera: mitten in der Aufnahme auf Vollbild und glatt zurück, ohne Sprung")
    func cameraFullscreenTransition() {
        let canvas = CGSize(width: 1280, height: 720)
        let bubble = CameraBoxLayout.cornered(size: .medium, canvas: canvas)
        var full = bubble
        full.fullscreen = true
        var track = ClipCameraTrack(initial: bubble)
        track.set(full, at: 2.0, animated: true)
        track.set(bubble, at: 2.2, animated: true)   // zurück, bevor die Fahrt fertig ist
        track.set(bubble, at: 2.3, animated: true)   // gleiches Layout: ignoriert
        #expect(track.changes.count == 3)
        let a = track.state(at: 1.9, canvas: canvas)
        #expect(a.frame == bubble.frame(in: canvas) && a.fullscreenAmount == 0)
        let mid = track.state(at: 2.1, canvas: canvas)
        #expect(mid.frame.width > a.frame.width && mid.frame.width < canvas.width)
        #expect(mid.fullscreenAmount > 0 && mid.fullscreenAmount < 1)
        // zurück startet dort, wo die Kamera gerade war (kein Rücksprung)
        let justBefore = track.state(at: 2.2 - 1e-4, canvas: canvas), justAfter = track.state(at: 2.2 + 1e-4, canvas: canvas)
        #expect(abs(justBefore.frame.width - justAfter.frame.width) < 2)
        let end = track.state(at: 2.2 + ClipCameraTrack.transitionDuration + 0.01, canvas: canvas)
        #expect(end.frame == bubble.frame(in: canvas) && end.cornerRadius == bubble.cornerRadius(in: canvas))
        // ganze Fahrt hin: monoton und stetig (max. Schritt je 1/60 s klein)
        var t2 = ClipCameraTrack(initial: bubble)
        t2.set(full, at: 1, animated: true)
        var last = t2.state(at: 1, canvas: canvas).frame.width
        var maxStep: CGFloat = 0
        for i in 1...40 {
            let w = t2.state(at: 1 + Double(i) / 60, canvas: canvas).frame.width
            #expect(w >= last - 0.001)
            maxStep = max(maxStep, w - last)
            last = w
        }
        #expect(last == canvas.width)
        #expect(maxStep < canvas.width * 0.12)
        // Ziehen folgt sofort
        var t3 = ClipCameraTrack(initial: bubble)
        t3.set(bubble.dragged(by: CGSize(width: 200, height: -100), in: canvas), at: 1, animated: false)
        #expect(t3.state(at: 1.0001, canvas: canvas).frame == bubble.dragged(by: CGSize(width: 200, height: -100), in: canvas).frame(in: canvas))
        // Trim: Layout am neuen Start gilt ab 0
        let trimmed = track.trimmed(to: ClipTrim(start: 2.05, end: 5, duration: 6))
        #expect(trimmed.initial == full && trimmed.changes.count == 2)
    }

    @Test("Auto-Zoom: ohne Klick nie Zoom, mit Klick weich bis 1,8× und zurück, Ausschnitt immer im Bild")
    func autoZoom() {
        let canvas = CGSize(width: 1920, height: 1080)
        let none = ClipAutoZoomPlan(clicks: [], duration: 10)
        #expect(none.isEmpty && none.cropRect(at: 3, canvas: canvas) == CGRect(origin: .zero, size: canvas))
        let clicks = [ClickEvent(time: 2, point: CGPoint(x: 0.95, y: 0.05)), ClickEvent(time: 2.9, point: CGPoint(x: 0.5, y: 0.5)),
                      ClickEvent(time: 8, point: CGPoint(x: 0.2, y: 0.8)), ClickEvent(time: 9, point: CGPoint(x: 2, y: 2)),
                      ClickEvent(time: 6, point: CGPoint(x: 0.5, y: 0.5), button: .right)]
        let plan = ClipAutoZoomPlan(clicks: clicks, duration: 10)
        #expect(plan.segments.count == 2)   // 2 + 2,9 verschmelzen, außerhalb und Rechtsklick zählen nicht
        #expect(plan.scale(at: 0) == 1)
        var prev = plan.scale(at: 0)
        var maxScale: CGFloat = 1
        var maxJump: CGFloat = 0
        for i in 0...600 {
            let t = Double(i) / 60
            let s = plan.scale(at: t)
            #expect(s >= 1 && s <= ClipAutoZoomPlan.zoomFactor + 1e-6)
            maxScale = max(maxScale, s)
            maxJump = max(maxJump, abs(s - prev))
            prev = s
            let crop = plan.cropRect(at: t, canvas: canvas)
            #expect(crop.minX >= -1e-6 && crop.minY >= -1e-6 && crop.maxX <= canvas.width + 1e-6 && crop.maxY <= canvas.height + 1e-6)
            #expect(abs(crop.width / crop.height - canvas.width / canvas.height) < 1e-6)
        }
        #expect(maxScale > 1.75)
        #expect(maxJump < 0.06)   // kein Ruck zwischen zwei Bildern
        // am Klick sitzt der Fokus an der Klickstelle (rechts oben, geklemmt)
        let atClick = plan.cropRect(at: 2.3, canvas: canvas)
        #expect(atClick.maxX > canvas.width - 2 && atClick.minY < 2)
        // lange nach dem letzten Klick wieder ganz
        #expect(ClipAutoZoomPlan(clicks: [clicks[0]], duration: 20).scale(at: 15) < 1.001)
    }

    @Test("Geglätteter Cursor: folgt ohne Überschwingen und kommt an")
    func smoothCursor() {
        let samples = [CursorSample(time: 0, point: CGPoint(x: 0.1, y: 0.1)), CursorSample(time: 0.5, point: CGPoint(x: 0.9, y: 0.1))]
        let times = (0...120).map { Double($0) / 60 }
        let pts = ClipSmoothCursor.smoothed(samples, at: times)
        #expect(pts.allSatisfy { $0.x <= 0.9 + 1e-3 && $0.x >= 0.1 - 1e-9 })
        #expect(pts[29].x == 0.1)                     // bis zum Sprung ruhig
        #expect(pts[33].x < 0.4)                      // 50 ms danach noch nicht einmal auf halbem Weg (kein Ruck)
        #expect(abs(pts.last!.x - 0.9) < 0.002)      // nach 1,5 s angekommen
        for i in 1..<pts.count { #expect(pts[i].x >= pts[i - 1].x - 1e-9) }
    }

    @Test("Mixer: nach Zeitstempel einsortiert, Doppel-Lieferung addiert sich nicht, Verspätetes fällt weg, Lücke = Stille")
    func mixer() {
        var m = ClipAudioMixer(latency: 0)
        m.gains = [.microphone: 1, .system: 1]
        let sr = Double(ClipAudioMixer.sampleRate)
        let block = [Float](repeating: 0.25, count: 480 * 2)
        m.push(.system, samples: block, at: 0.01)                 // 480 Frames ab Frame 480
        m.push(.microphone, samples: block, at: 0.01)
        m.push(.microphone, samples: block, at: 0.01)             // gleicher Bereich noch mal
        let a = m.pull(upTo: 0.03)
        #expect(a.startFrame == 0 && a.samples.count == 1440 * 2)
        #expect(a.samples[0] == 0 && a.samples[479 * 2] == 0)     // vor dem Ton: Stille
        #expect(abs(a.samples[480 * 2] - 0.5) < 1e-6)             // Mic + System, nicht 0,75
        #expect(a.samples[960 * 2] == 0)                          // Lücke
        m.push(.microphone, samples: block, at: 0.0)              // kommt zu spät
        #expect(m.lateFramesDropped == 480)
        let b = m.pull(upTo: 0.03)
        #expect(b.samples.isEmpty)
        // ganz laut: weich begrenzt, nie über 1
        var loud = ClipAudioMixer(latency: 0)
        loud.gains = [.microphone: 1, .system: 1]
        loud.push(.microphone, samples: [Float](repeating: 0.9, count: 200), at: 0)
        loud.push(.system, samples: [Float](repeating: 0.9, count: 200), at: 0)
        let l = loud.flush(upTo: 100 / sr)
        #expect(l.samples.allSatisfy { $0 <= 1 && $0 > 0.95 })
        let voice = ClipAudioMixer.voice16k(fromStereo48k: [Float](repeating: 0.5, count: 4800 * 2))
        #expect(voice.count == 1600 && voice[0] == Int16(0.5 * 32_767))
    }
}
