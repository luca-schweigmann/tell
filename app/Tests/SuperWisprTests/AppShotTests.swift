import AppKit
import XCTest
@testable import SuperWispr

/// Nachgebautes System für App-Shots: synthetische Fotos, kein Fenster, keine Taste, kein echtes Bild.
@MainActor
enum AppShotFixture {
    static let bounds = CGRect(x: 0, y: 0, width: 900, height: 600)

    static func item(_ f: AppShotFacts, number: Int = 1, drawing: AppShotDrawing = .init(numbersAll: true), targets: [Int: MouseTarget] = [:]) -> AppShotMessage.Item {
        .init(number: number, fileNames: ["Bild-\(number).png"], facts: f, drawing: drawing, bounds: bounds, scale: 2,
              visits: [(0, nil)], targets: targets, isWindow: true, automatic: false)
    }

    /// Nachricht und Dokument zu einem Bild. Passwortfeld: nur der Text, wie im echten Ablauf.
    static func handover(_ text: String, _ f: AppShotFacts) -> (message: String, document: String) {
        let items = f.ctx.secure ? [] : [item(f)], only = f.ctx.secure ? f : nil
        let p = AppShotMessage.package(text: text, words: [], items: items, only: only, result: .init(duration: 3))
        return (p.message, AppShotMessage.document(p.annotated, words: [], items: items, only: only, date: Date(timeIntervalSince1970: 0)))
    }

    /// Weißes Fenster mit Textzeilen (pt, oben links), zweifach aufgelöst
    static func photo(_ lines: [(String, CGPoint)], tint: CGFloat = 1, dark: Bool = false) -> AppShotPhoto {
        let c = CGContext(data: nil, width: 1800, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(gray: dark ? 0.1 : tint, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 1800, height: 1200))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        for (s, p) in lines {
            (s as NSString).draw(at: NSPoint(x: p.x * 2, y: 1200 - p.y * 2 - 44), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: dark ? NSColor.white : .black])
        }
        NSGraphicsContext.restoreGraphicsState()
        return AppShotPhoto(image: c.makeImage()!, bounds: bounds, isWindow: true)
    }

    /// Pixel im Inneren eines Bereichs (pt), in einheitlichem Format
    static func pixels(_ image: CGImage?, _ r: CGRect) -> [UInt8] {
        guard let cut = image?.cropping(to: CGRect(x: r.minX * 2, y: r.minY * 2, width: r.width * 2, height: r.height * 2).insetBy(dx: 10, dy: 10)) else { return [] }
        var out = [UInt8](repeating: 0, count: cut.width * cut.height * 4)
        out.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: cut.width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
        }
        return out
    }
    /// Ausschnitt mit voll aufgezogenem Kontrast: holt durchscheinenden Text hervor
    static func stretched(_ image: CGImage, _ r: CGRect) -> CGImage {
        var px = pixels(image, r)
        let w = Int(r.width * 2) - 20, h = Int(r.height * 2) - 20
        for c in 0..<3 {
            let v = stride(from: c, to: px.count, by: 4).map { Int(px[$0]) }, lo = v.min() ?? 0, hi = max(lo + 1, v.max() ?? 1)
            for i in stride(from: c, to: px.count, by: 4) { px[i] = UInt8((Int(px[i]) - lo) * 255 / (hi - lo)) }
        }
        return px.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        }
    }

    static func world() -> World { World(photo([("Hallo", CGPoint(x: 40, y: 40))])) }
    final class World: @unchecked Sendable {
        var t = 0.0
        var app = FrontApp(pid: 1, bundleID: "app.eins", name: "Eins", bundleURL: nil)
        var photo: AppShotPhoto
        init(_ p: AppShotPhoto) { photo = p }
        var secure: Set<String> = []
        var denied = false
        var photos = 0
        var under: [String] = []
        var text: [String: [String]] = [:]
    }

    static func session(_ w: World, _ options: AppShotSession.Options = .init(), locked: String? = nil) -> (AppShotSession, AppShotDrawOverlay) {
        let o = AppShotDrawOverlay(); o.headless = true
        let s = AppShotSession(options: options, overlay: o, locked: locked, system: .init(
            now: { w.t }, front: { w.app }, target: { _, _ in .init(window: nil, display: bounds, windowBounds: bounds) },
            mouse: { nil }, isDark: { false },
            photo: { _, _ in w.photos += 1; return w.denied ? .failure(.denied) : .success(w.photo) },
            secure: { w.secure.contains($0?.bundleID ?? "") },
            facts: { f, _, _, dark in
                var c = DictationContext(bundleID: f?.bundleID, appName: f?.name); c.windowTitle = "Fenster \(f?.name ?? "")"
                return AppShotFacts(ctx: c, dark: dark, text: w.text[f?.bundleID ?? ""] ?? [])
            },
            element: { p, _, _ in MouseTarget(cgPoint: p, role: "AXButton", label: "Knopf \(Int(p.x))") },
            textUnder: { _, _ in w.under }))
        return (s, o)
    }

    static func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
    static func mark(_ x: CGFloat, _ y: CGFloat) -> AppShotDrawing { .init(marks: [.pin(.init(number: 1, point: CGPoint(x: x, y: y)))]) }
}

@MainActor
final class AppShotTests: XCTestCase {
    private typealias F = AppShotFixture
    private func words(_ list: [(String, Double)]) -> [AppShotReferences.Word] { list.map { .init(text: $0.0, start: $0.1, end: $0.1 + 0.2) } }

    // MARK: Verweise

    func testEveryHerePointsToItsMark() {
        let w = words([("Mach", 0.2), ("das", 0.5), ("hier", 0.8), ("größer", 1.2), ("und", 3.0), ("das", 3.2), ("hier", 3.5), ("weg", 3.9)])
        let shots: [AppShotReferences.Shot] = [.init(number: 1, from: 0, to: 2.5, marks: [.init(number: 1, start: 0.7, end: 1.0)]),
                                               .init(number: 2, from: 2.6, to: nil, marks: [.init(number: 1, start: 3.4, end: 3.7)])]
        let text = "Mach das hier größer, und das hier weg."
        let r = AppShotReferences.annotate(text: text, words: w, shots: shots, duration: 4.5)
        XCTAssertEqual(r.text, "Mach das hier (Bild 1, ①) größer, und das hier (Bild 2, ①) weg.")
        XCTAssertEqual(AppShotReferences.stripped(r.text), text)
    }

    func testUnsureNamesOnlyTheImage() {
        let w = words([("Das", 0.6), ("hier", 1.0), ("stimmt", 1.4), ("nicht", 1.7)])
        let near: [AppShotReferences.Mark] = [.init(number: 1, start: 0.5, end: 0.9), .init(number: 2, start: 1.3, end: 1.6)]
        let shots: [AppShotReferences.Shot] = [.init(number: 1, from: 0, to: 3, marks: near), .init(number: 2, from: 3, to: nil)]
        let r = AppShotReferences.annotate(text: "Das hier stimmt nicht.", words: w, shots: shots, duration: 4).text
        XCTAssertTrue(r.contains("hier (Bild 1)"), r)
        let guessed = AppShotReferences.annotate(text: "Das hier stimmt nicht.", words: [], shots: shots, duration: 4)
        XCTAssertTrue(guessed.estimated && !guessed.text.contains("①"), guessed.text)
    }

    func testSingleImageReadsLikeAnnounced() {
        let w = words([("Schieb", 0.2), ("das", 0.6), ("hier", 0.9), ("hinter", 1.8), ("das", 2.2), ("hier", 2.5)])
        let one: [AppShotReferences.Shot] = [.init(number: 1, from: 0, to: nil, marks: [.init(number: 1, start: 0.9, end: 0.9), .init(number: 2, start: 2.6, end: 2.6)])]
        let r = AppShotReferences.annotate(text: "Schieb das hier hinter das hier.", words: w, shots: one, duration: 3)
        XCTAssertEqual(r.text, "Schieb das hier (①) hinter das hier (②).")
        XCTAssertEqual(AppShotReferences.stripped(r.text), "Schieb das hier hinter das hier.")
    }

    func testImageWithoutMarkBelongsToTheNextSentence() {
        let w = words([("Das", 0.2), ("kann", 0.5), ("weg", 0.8), ("Hier", 2.4), ("fehlt", 2.7), ("was", 3.0)])
        let shots: [AppShotReferences.Shot] = [.init(number: 1, from: 0, to: 1.2, marks: [.init(number: 1, start: 0.3, end: 0.4)]), .init(number: 2, from: 1.5, to: nil)]
        for (text, next) in [("Das kann weg. Hier fehlt was.", "Hier (Bild 2) fehlt"), ("Das kann weg. Bei der Szene fehlt was.", "(Bild 2) Bei der Szene")] {
            let r = AppShotReferences.annotate(text: text, words: w, shots: shots, duration: 4).text
            XCTAssertTrue(r.contains("weg (Bild 1, ①). " + next), r)
            XCTAssertEqual(AppShotReferences.stripped(r), text)
        }
    }

    func testOnePhraseGetsOneReference() {
        let w = words([("Dieses", 1.0), ("Feld", 1.3), ("hier", 1.6), ("muss", 1.9), ("weg", 2.2)])
        let shots: [AppShotReferences.Shot] = [.init(number: 1, from: 0, to: nil, marks: [.init(number: 1, start: 1.4, end: 1.8)])]
        XCTAssertEqual(AppShotReferences.annotate(text: "Dieses Feld hier muss weg.", words: w, shots: shots, duration: 3).text, "Dieses Feld hier (①) muss weg.")
    }

    // MARK: Exakter Wortlaut

    private func snapped(_ ocr: String, text: [String] = [], file: String? = nil) -> AppShotOCR.Line {
        var f = AppShotFacts(ctx: .init(), text: text)
        f.ocr = [.init(text: ocr, box: CGRect(x: 0, y: 0, width: 1, height: 0.1))]
        f.ctx.deepContext = DeepAppSnapshot(kind: "Editor")
        f.ctx.deepContext?.fileSnippet = file
        AppShotSnap.snap(&f, rows: [0])
        return f.ocr[0]
    }

    func testMisreadCodeBecomesExactButNeverAnotherLine() {
        let file = "14:   const coupon = COUPONS[code];\n15:   return total;\n16:   return total;"
        let a = snapped("14 const coupon = COUPONS[codel;", file: file)
        XCTAssertEqual(a.text, "const coupon = COUPONS[code];"); XCTAssertEqual(a.fileLine, 14)
        XCTAssertNil(snapped("return total;", file: file).fileLine, "zweimal dieselbe Zeile: keine geratene Nummer")
        XCTAssertEqual(snapped("Stichpunkt A 2", text: ["Stichpunkt A 3"]).text, "Stichpunkt A 2", "andere Ziffer, andere Zeile")
        XCTAssertEqual(snapped("Ganz etwas anderes", text: ["const coupon = 1"]).text, "Ganz etwas anderes")
    }

    func testErrorNamesItsSourceAndCodePlace() {
        var f = AppShotFacts(ctx: .init())
        f.ctx.deepContext = DeepAppSnapshot(kind: "Terminal")
        f.ctx.deepContext?.terminalTail = "TypeError: kaputt\n  at x (/a/node_modules/b.js:1:2)\n ❯ rabatt src/kasse.ts:15:27\n Tests  1 failed | 8 passed"
        XCTAssertEqual(f.issues.first, .init(text: "TypeError: kaputt in src/kasse.ts:15:27", place: .screen))
        f.ctx.deepContext = nil
        f.ctx.asideDiag = AsideDiagnostics(consoleErrors: ["TypeError: kaputt"], networkErrors: ["500 POST /api"], alertBanners: ["Fehler 500"])
        XCTAssertEqual(f.issues.map(\.place), [.console, .screen, .network])
        f.ocr = [.init(text: "0:31 / 1:20", box: .zero)]
        XCTAssertEqual(f.playhead, "0:31 von 1:20")
    }

    // MARK: Ablauf

    private func run(_ count: Int) async -> AppShotMessage.Collected {
        let w = F.world(), (s, o) = F.session(w)
        for k in 0..<count {
            w.t = Double(k) * 2
            w.photo = F.photo([("Seite \(k + 1)", CGPoint(x: 40, y: 40))])
            if k == 0 { s.start(withPhoto: true) } else { s.nextPhoto() }
            await F.settle()
            w.t += 0.5
            o.testCommit(F.mark(CGFloat(100 + k), 60))
        }
        w.t = Double(count) * 2
        return await AppShotMessage.collect(await s.finish().value, graceMs: 8_000)
    }

    func testOneFourAndTenImagesStaySeparate() async {
        for n in [1, 4, 10] {
            let c = await run(n)
            XCTAssertEqual(c.items.map(\.number), Array(1...n))
            XCTAssertEqual(c.items.map { $0.targets[1]?.label }, (0..<n).map { "Knopf \(100 + $0)" }, "Element beim Setzen gelesen")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-shots-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let f = await AppShotDelivery.write(c.result, root: root) { _, _ in "doc" }.value
            let main = f.urls.filter { !$0.lastPathComponent.contains("Ausschnitte") && $0.pathExtension == "png" }
            XCTAssertEqual(main.map(\.lastPathComponent), (1...n).map { "Bild-\($0).png" })
            XCTAssertTrue(main.allSatisfy { (NSBitmapImageRep(data: (try? Data(contentsOf: $0)) ?? Data())?.pixelsWide ?? 0) == 1_800 }, "volle Auflösung")
            XCTAssertEqual(f.urls.last?.lastPathComponent, AppShotFolder.packetName)
            for limit in [20, 99] {
                let fit = await AppShotDelivery.fitted(f, limit: limit)
                XCTAssertLessThanOrEqual(fit.count, limit)
                XCTAssertTrue(fit.contains { $0.pathExtension == "md" })
            }
        }
    }

    func testContextBelongsToEachImage() async {
        let w = F.world(), (s, _) = F.session(w)
        s.start(withPhoto: true); await F.settle()
        w.t = 2; s.tapCommand()
        XCTAssertEqual(s.mode, .free)
        w.app = FrontApp(pid: 2, bundleID: "app.zwei", name: "Zwei", bundleURL: nil)
        w.t = 3; s.tapCommand(); await F.settle()
        w.t = 4
        let c = await AppShotMessage.collect(await s.finish().value, graceMs: 8_000)
        let p = AppShotMessage.package(text: "Erst das, dann das.", words: [], items: c.items, only: nil, result: c.result)
        XCTAssertTrue(p.message.contains("Bild 1: Eins, „Fenster Eins“") && p.message.contains("Bild 2: Zwei, „Fenster Zwei“"), p.message)
    }

    func testPasswordOrExcludedAppFromSecondImageOn() async {
        let w = F.world()
        w.secure = ["app.geheim"]
        let (s, _) = F.session(w, .init(excluded: ["app.zu"]))
        var hints: [String] = []
        s.onHint = { hints.append($0) }
        s.start(withPhoto: true); await F.settle()
        w.app = FrontApp(pid: 2, bundleID: "app.geheim", name: "Geheim", bundleURL: nil)
        w.t = 2; s.nextPhoto(); await F.settle()
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.mode, .free)
        let taken = w.photos
        w.app = FrontApp(pid: 3, bundleID: "app.zu", name: "Zu", bundleURL: nil)
        w.t = 3; s.nextPhoto(); await F.settle()
        XCTAssertEqual(w.photos, taken, "ausgeschlossene App wird nie fotografiert")
        w.t = 9   // länger frei: auch das automatische Endbild darf hier nicht entstehen
        let c = await AppShotMessage.collect(await s.finish().value, graceMs: 8_000)
        XCTAssertEqual(c.items.map(\.facts.ctx.bundleID), ["app.eins"])
        let p = AppShotMessage.package(text: "Das hier", words: [], items: c.items, only: nil, result: c.result)
        XCTAssertTrue(p.message.contains("Nicht fotografiert: Passwortfeld (bei 0:02), ausgeschlossene App (bei 0:03)."), p.message)
        XCTAssertFalse(p.message.contains("Geheim") || p.message.contains("app.zu"), "welche App, bleibt hier")
        XCTAssertEqual(hints, ["Passwortfeld, kein Bild", "Ausgeschlossene App, kein Bild"])
    }

    func testLockedSessionNeverTakesAnything() async {
        let w = F.world(), (s, _) = F.session(w, locked: "Passwortfeld")
        s.start(withPhoto: true); s.nextPhoto(); s.tapCommand(); s.toggleShots(); await F.settle()
        w.t = 5
        let c = await AppShotMessage.collect(await s.finish().value)
        XCTAssertEqual(w.photos, 0)
        XCTAssertTrue(c.items.isEmpty && c.only == nil)
        XCTAssertEqual(c.result.missingImage, "Passwortfeld")
    }

    func testDeleteReopenAndCancel() async {
        let w = F.world(), (s, o) = F.session(w)
        s.start(withPhoto: true); await F.settle()
        o.testCommit(F.mark(100, 60))
        w.t = 2; s.nextPhoto(); await F.settle()
        o.testCommit(F.mark(200, 60))
        s.delete(); XCTAssertEqual(s.count, 2, "erst die Markierung")
        s.delete(); XCTAssertEqual(s.count, 1, "dann das Bild")
        w.t = 4; s.reopen(s.frames[0].id)
        XCTAssertEqual(o.drawing.count, 1, "Markierungen sind wieder da")
        o.testCommit(F.mark(300, 90))
        w.t = 5
        let c = await AppShotMessage.collect(await s.finish().value, graceMs: 8_000)
        XCTAssertEqual(c.items.map(\.number), [1])
        XCTAssertEqual(c.items[0].drawing.spots.count, 2)
        XCTAssertEqual(c.items[0].visits.count, 2)
        XCTAssertEqual(c.items[0].targets.keys.sorted(), [1], "im alten Bild nie das Element, das jetzt auf dem Bildschirm steht")

        let (gone, _) = F.session(w)
        gone.start(withPhoto: true); await F.settle(); gone.cancel()
        XCTAssertEqual(gone.count, 0)
    }

    func testMissingPermissionIsNamed() async {
        let w = F.world(); w.denied = true
        let (s, _) = F.session(w)
        s.start(withPhoto: true); await F.settle(); w.t = 2
        let c = await AppShotMessage.collect(await s.finish().value)
        XCTAssertEqual(c.result.missingImage, "Freigabe fehlt")
    }

    // MARK: Verpixeltes taucht nirgends auf

    private let person = "Erika Musterfrau"
    private let blur = AppShotDrawing(marks: [.blur(CGRect(x: 30, y: 30, width: 420, height: 50))])
    private func leaks(_ s: String) -> Bool { s.lowercased().contains("musterfrau") || s.lowercased().contains("erika") }

    private func blurred(under: [String], then: (AppShotSession, F.World) async -> Void = { _, _ in }) async -> AppShotMessage.Collected {
        let w = F.world()
        w.photo = F.photo([(person, CGPoint(x: 40, y: 40)), ("Speichern", CGPoint(x: 40, y: 300))])
        w.under = under
        w.text = ["app.eins": ["Akte \(person)", "Speichern", String(repeating: "Lorem ipsum ", count: 30)]]
        let (s, o) = F.session(w)
        s.start(withPhoto: true); await F.settle()
        o.testCommit(blur)
        o.testCommit(F.mark(60, 310))
        await then(s, w)
        w.t = 3
        return await AppShotMessage.collect(await s.finish().value, graceMs: 8_000)
    }

    func testBlurredTextIsNowhere() async throws {
        // lesbar über Bedienungshilfen, nur über Texterkennung
        for under in [[person], []] {
            let c = await blurred(under: under)
            let item = try XCTUnwrap(c.items.first)
            XCTAssertTrue(item.facts.ocr.contains { $0.text.contains("Speichern") }, "Texterkennung sieht den Rest")
            let p = AppShotMessage.package(text: "Schau hier", words: [], items: c.items, only: nil, result: c.result)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-blur-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let f = await AppShotDelivery.write(c.result, root: root) { [items = c.items] _, _ in
                AppShotMessage.document(p.annotated, words: [], items: items, only: nil, date: Date())
            }.value
            XCTAssertFalse(leaks(p.message) || leaks("\(c.items)"))
            XCTAssertGreaterThanOrEqual(f.urls.count, 2)
            for u in f.urls {
                if u.pathExtension == "md" { XCTAssertFalse(leaks(try String(contentsOf: u, encoding: .utf8)), u.lastPathComponent) }
                else {
                    let img = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: u))?.cgImage)
                    XCTAssertFalse(leaks(AppShotOCR.lines(img).map(\.text).joined(separator: " ")), u.lastPathComponent)
                }
            }
        }
    }

    /// Rich-Text-Ziele bekommen denselben Text und dieselben Bilder wie aus AppKits eigenem Schreiber, ohne dass ein Bild entpackt wird
    func testRichTextPackageMatchesAppKit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try (1...3).map { n in
            let url = dir.appendingPathComponent("Bild-\(n).png")
            try XCTUnwrap(AppShotRender.encode(F.photo([("Bild \(n)", CGPoint(x: 40, y: 40))]).image, name: "x")).data.write(to: url)
            return url
        }
        let text = "Schieb das hier (①) {weg} \\ größer 👍\nBild 1: „Kasse“"
        let rich = NSMutableAttributedString(string: text + "\n")
        for u in urls { rich.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: try FileWrapper(url: u)))); rich.append(NSAttributedString(string: "\n")) }
        func parts(_ d: Data?) throws -> (String, [Data], [CGSize]) {
            let s = try XCTUnwrap(NSAttributedString(rtfd: XCTUnwrap(d), documentAttributes: nil))
            var files: [Data] = [], sizes: [CGSize] = []
            s.enumerateAttribute(.attachment, in: NSRange(location: 0, length: s.length)) { v, _, _ in
                guard let a = v as? NSTextAttachment, let f = a.fileWrapper?.regularFileContents else { return }
                files.append(f); sizes.append((a.attachmentCell as? NSCell)?.cellSize ?? a.bounds.size)
            }
            return (s.string, files, sizes)
        }
        let ours = try parts(AppShotRTFD.package(text: text, images: urls)), theirs = try parts(rich.rtfd(from: NSRange(location: 0, length: rich.length)))
        XCTAssertEqual(ours.0, theirs.0)
        XCTAssertEqual(ours.1, try urls.map { try Data(contentsOf: $0) })
        XCTAssertEqual(ours.1, theirs.1)
        XCTAssertEqual(ours.2, theirs.2)
    }

    /// Auf der Zeichenfläche selbst ist Verpixeltes nie lesbar: beim Ziehen, gleich nach dem Loslassen, fertig, wieder geöffnet.
    /// Hell und dunkel, dazu schwache Reste hochgezogen, wie es ein Betrachter mit einer Bildschirmaufnahme könnte.
    func testBlurIsUnreadableOnTheCanvas() async throws {
        for dark in [false, true] {
            let secret = CGRect(x: 90, y: 96, width: 330, height: 48)
            let page = F.photo([("Kundennummer 4711-0815", CGPoint(x: 100, y: 100)), ("Lieferung morgen", CGPoint(x: 100, y: 300))], dark: dark)
            let empty = F.photo([("Lieferung morgen", CGPoint(x: 100, y: 300))], dark: dark)
            func read(_ i: CGImage?) -> String { i.map { AppShotOCR.lines($0).map(\.text).joined(separator: " ") } ?? "" }
            func safe(_ o: AppShotDrawOverlay, _ when: String, drag: (tool: AppShotDrawing.Tool, from: CGPoint, to: CGPoint)? = nil) throws {
                let canvas = try XCTUnwrap(o.debugCanvas(F.bounds, scale: 2, drag: drag))
                let seen = read(canvas), hard = read(F.stretched(canvas, secret))
                XCTAssertTrue(seen.contains("Lieferung"), "\(when), dunkel \(dark): Rest muss lesbar bleiben, sah \(seen)")
                for t in [seen, hard] { XCTAssertFalse(t.contains("4711") || t.contains("0815") || t.lowercased().contains("kunden"), "\(when), dunkel \(dark): \(t)") }
            }
            let w = F.World(page), (s, o) = F.session(w)
            s.start(withPhoto: true); await F.settle()
            XCTAssertTrue(read(o.debugCanvas(F.bounds, scale: 2)).contains("4711"), "Gegenprobe: ohne Schwärzung lesbar, dunkel \(dark)")
            let end = CGPoint(x: secret.maxX, y: secret.maxY)
            try safe(o, "beim Ziehen", drag: (.blur, secret.origin, end))
            o.testCommit(.init(marks: [.blur(secret)]))
            XCTAssertTrue(o.patches.isEmpty)
            try safe(o, "gleich nach dem Loslassen")
            // Platte: kein einziger Pixel darunter hängt noch vom Inhalt ab
            let (s2, o2) = F.session(F.World(empty))
            s2.start(withPhoto: true); await F.settle()
            let drag = (tool: AppShotDrawing.Tool.blur, from: secret.origin, to: end)
            o.undo()
            XCTAssertEqual(F.pixels(o.debugCanvas(F.bounds, scale: 2, drag: drag), secret), F.pixels(o2.debugCanvas(F.bounds, scale: 2, drag: drag), secret))
            o.redo()
            for _ in 0..<100 where o.patches.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(o.patches.count, 1)
            try safe(o, "verpixelt")
            // dasselbe wie im fertigen Bild
            XCTAssertEqual(F.pixels(o.debugCanvas(F.bounds, scale: 2), secret), F.pixels(AppShotRender.base(page, blurs: [secret]), secret))
            let id = try XCTUnwrap(s.current?.id)
            XCTAssertFalse(read(s.current?.thumbnail).contains("4711"))
            s.tapCommand(); await F.settle()
            s.reopen(id)
            try safe(o, "wieder geöffnet")
            for _ in 0..<100 where o.patches.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            try safe(o, "wieder geöffnet, verpixelt")
            s.cancel(); s2.cancel()
        }
    }

    func testBlurSurvivesDiscardedImage() async {
        let c = await blurred(under: [person]) { s, _ in s.discard(s.frames[0].id) }
        XCTAssertTrue(c.items.isEmpty)
        XCTAssertNotNil(c.only)
        XCTAssertFalse(leaks("\(c.only!)"))
    }

    func testUnreadableBlurDropsWindowText() {
        var ctx = DictationContext(bundleID: "a", appName: "A"); ctx.windowTitle = person
        let f = AppShotMessage.protect(AppShotFacts(ctx: ctx, text: [person]), .init(unsure: true))
        XCTAssertFalse(leaks("\(f)"))
        XCTAssertTrue(f.missing.contains { $0.contains("Verpixelung") })
    }
}
