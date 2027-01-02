#if DEBUG || TELL_DEV
import AppKit

/// `Tell --appshot-bench <ordner>`: Aufnahme eines eigenen, synthetischen Fensters und die Bildarbeit für 1, 4 und 10
/// Bilder in Retina-Größe. Kein fremdes Fenster, keine Tasten, eigene benannte Zwischenablage.
actor Counter { static let shared = Counter(); private var n = -1; func next() -> Int { n += 1; return n } }

@MainActor
enum AppShotBench {
    /// Synthetische Seite mit viel Text und einem „Videobild“ (Rauschen), damit PNG so schwer ist wie bei einem echten Foto
    static func page(_ w: Int, _ h: Int, seed: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var r = UInt32(truncatingIfNeeded: seed &* 7919 &+ 17)
        for y in h / 8..<h * 5 / 8 {
            for x in w / 8..<w * 5 / 8 {
                r = r &* 1_664_525 &+ 1_013_904_223
                let i = (y * w + x) * 4, n = Int(r >> 29)
                px[i] = UInt8(min(255, 40 + x * 160 / w + n)); px[i + 1] = UInt8(min(255, 60 + y * 120 / h + n)); px[i + 2] = UInt8(90 + n)
            }
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for row in 0..<60 {
            ("Bild \(seed), Zeile \(row), Testtext für Lesbarkeit 0123456789 äöüß" as NSString)
                .draw(at: NSPoint(x: w * 5 / 8 + 40, y: h - 60 - row * 30), withAttributes: [.font: NSFont.systemFont(ofSize: 22)])
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    static func load() -> Double { var l = [0.0, 0, 0]; getloadavg(&l, 3); return (l[0] * 10).rounded() / 10 }
    static func ms(_ t: TimeInterval) -> Double { ((ProcessInfo.processInfo.systemUptime - t) * 10_000).rounded() / 10 }
    static func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func drawing(_ b: CGRect) -> AppShotDrawing {
        var d = AppShotDrawing(numbersAll: true)
        d.addGesture(.rect, points: [CGPoint(x: b.minX + 200, y: b.minY + 200)], end: CGPoint(x: b.minX + 420, y: b.minY + 300))
        d.addStroke([CGPoint(x: b.minX + 700, y: b.minY + 500)])
        return d
    }

    static func run(dir: String) async -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var out: [String: Any] = ["scale": NSScreen.main?.backingScaleFactor ?? 0, "last_vorher": load()]
        let frame = NSRect(x: 60, y: 60, width: 900, height: 600)
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let view = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        view.image = NSImage(cgImage: page(1800, 1200, seed: 1), size: frame.size)
        win.contentView = view
        win.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(500))
        let rect = CGRect(x: frame.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - frame.maxY, width: frame.width, height: frame.height)
        for (name, target) in [("foto_fenster_ms", AppShotPhoto.Target(window: CGWindowID(win.windowNumber), display: rect)),
                               ("foto_bildschirm_ms", AppShotPhoto.Target(window: nil, display: rect))] {
            var runs: [Double] = [], failed = 0
            for _ in 0..<9 {
                let t = now
                let r = await AppShotPhoto.take(target, excluded: [])
                // Ein gescheitertes Foto ist schnell und keine Messung
                if case .failure(let e) = r { print("Foto: \(e)"); failed += 1 } else { runs.append(ms(t)) }
            }
            guard runs.count > 1 else { out[name] = ["fehlgeschlagen": failed]; continue }
            out[name] = ["erster": runs[0], "median": median(Array(runs.dropFirst())), "max": runs.dropFirst().max() ?? 0, "fehlgeschlagen": Double(failed)]
        }
        win.orderOut(nil)
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let pages = (1...10).map { page(3024, 1964, seed: $0) }
        for n in [1, 4, 10] {
            var draw: [Double] = [], work: [Double] = [], ready: [Double] = [], rest: [Double] = [], paste: [Double] = [], blind = 0
            var bytes = 0, files = 0
            for _ in 0..<5 {
                // Ablauf wie bei Luca: Foto, kurz sprechen und markieren, nächstes Foto, am Ende loslassen
                let overlay = AppShotDrawOverlay(); overlay.headless = true   // nie Klicks am Rechner abfangen
                var shot = 0
                let t0 = now
                let s = AppShotSession(options: .init(), overlay: overlay, system: .init(
                    now: { now - t0 }, front: { FrontApp(pid: 0, bundleID: "app.test", name: "Test", bundleURL: nil) },
                    target: { _, _ in .init(window: nil, display: bounds, windowBounds: bounds) }, mouse: { nil }, isDark: { false },
                    photo: { [pages] _, _ in .success(AppShotPhoto(image: pages[await Counter.shared.next() % 10], bounds: bounds, isWindow: true)) },
                    fieldSafety: { _ in .safe },
                    facts: { f, _, _, dark in AppShotFacts(ctx: DictationContext(bundleID: f?.bundleID, appName: f?.name), dark: dark) },
                    element: { _, _, _ in nil }, textUnder: { _, _ in [] }))
                for k in 0..<n {
                    let t = now
                    if k == 0 { s.start(withPhoto: true) } else { s.nextPhoto() }
                    draw.append(ms(t))
                    try? await Task.sleep(for: .milliseconds(120))
                    overlay.testCommit(drawing(bounds))
                    try? await Task.sleep(for: .milliseconds(900))
                    shot += 1
                }
                let t = now
                let ending = s.finish()
                // Wie in der App: eingesammelt wird neben der Spracherkennung, hier mit 100 ms so kurz wie bei kurzen Diktaten
                let collecting = Task { () -> (AppShotMessage.Collected, Double) in (await AppShotMessage.collect(await ending.value, graceMs: 600), ms(t)) }
                try? await Task.sleep(for: .milliseconds(100))
                let recognized = now
                let (got, since) = await collecting.value
                blind += got.items.filter { $0.facts.missing.contains { $0.hasPrefix("Texterkennung") } }.count
                let items = got.items, result = got.result, t1 = now
                let pkg = AppShotMessage.package(text: "Mach das hier größer.", words: [], items: items, only: nil, result: result)
                ready.append(since + ms(t1))
                rest.append(ms(recognized))   // ab hier kann der Text eingefügt werden
                let f = await AppShotDelivery.write(result, root: root.appendingPathComponent("captures")) { _, _ in
                    AppShotMessage.document(pkg.annotated, words: [], items: items, only: nil, date: Date())
                }.value
                work.append(ms(t))
                let t2 = now
                let pb = NSPasteboard(name: .init("tell.bench.\(UUID().uuidString)"))
                _ = Paster.writeFiles(text: pkg.message, files: f.urls, to: pb)
                paste.append(ms(t2))
                pb.releaseGlobally()
                files = f.urls.count
                bytes = f.urls.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            }
            out["bilder_\(n)"] = ["taste_bis_zeichnen_ms": median(draw), "taste_bis_zeichnen_max_ms": draw.max() ?? 0, "text_bereit_ms": median(ready), "text_bereit_max_ms": ready.max() ?? 0,
                                  "warten_nach_erkennung_ms": median(rest), "warten_nach_erkennung_max_ms": rest.max() ?? 0,
                                  "dateien_bereit_ms": median(work), "ablage_ms": median(paste), "ohne_texterkennung": "\(blind) von \(5 * n)", "dateien": files, "mb": Double(bytes) / 1e6]
        }
        out["last_nachher"] = load()
        let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        try? data.write(to: root.appendingPathComponent("bench.json"))
        print(String(decoding: data, as: UTF8.self))
        return 0
    }
}
#endif
