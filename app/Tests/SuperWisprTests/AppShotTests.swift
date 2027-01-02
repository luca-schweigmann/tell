import AppKit
import SwiftUI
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
        var safety: [String: FieldSafety] = [:]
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
            fieldSafety: { w.safety[$0?.bundleID ?? ""] ?? .safe },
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

    private var tell: FrontApp { FrontApp(pid: getpid(), bundleID: "app.tell", name: "Tell") }

    private func settingsWindow(_ state: AppState) throws -> SettingsWindowController {
        _ = NSApplication.shared
        state.persistsSettingsTab = false
        state.settingsTab = .general
        let controller = SettingsWindowController(state: state)
        let window = try XCTUnwrap(controller.window)
        controller.windowFrameAutosaveName = ""
        window.alphaValue = 0
        window.animationBehavior = .none
        window.setFrame(NSRect(origin: offscreen.origin, size: SettingsWindowController.size), display: false)
        window.orderFrontRegardless()
        window.setFrameOrigin(offscreen.origin)
        window.layoutIfNeeded()
        return controller
    }

    private func closeSettingsWindow(_ controller: SettingsWindowController) {
        controller.window?.makeFirstResponder(nil)
        controller.window?.orderOut(nil)
        controller.close()
    }

    private func cgBounds(_ window: NSWindow) -> CGRect {
        CGRect(x: window.frame.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - window.frame.maxY,
               width: window.frame.width, height: window.frame.height)
    }

    func testSettingsSelfShot() async throws {
        let state = AppState()
        let controller = try settingsWindow(state)
        let window = try XCTUnwrap(controller.window)
        defer { closeSettingsWindow(controller) }
        let app = tell, bounds = cgBounds(window), id = CGWindowID(window.windowNumber)
        XCTAssertNil(ContextCapture.externalApplication(getpid()))
        let expected: [SettingsTab: String] = [.general: "Töne abspielen", .dictation: "Diktierprofile",
                                                .capture: "App-Shots", .agents: "KI-Agents", .advanced: "Spracherkennung"]
        for tab in SettingsTab.allCases {
            state.settingsTab = tab
            await F.settle()
            window.layoutIfNeeded()
            let facts = await Task.detached(priority: .userInitiated) {
                await AppShotContext.read(app: app, mouse: nil, bounds: bounds, isDark: false, windowID: id)
            }.value
            XCTAssertFalse(facts.ctx.secure, tab.title)
            XCTAssertNil(facts.ctx.deepContext)
            XCTAssertEqual(facts.ctx.windowTitle, tab.title)
            XCTAssertTrue(facts.text.joined().contains(try XCTUnwrap(expected[tab])), tab.title)
        }
    }

    func testRemoteViewFocusAllowsExternalOwnerButNeverTell() {
        let host: pid_t = getpid() + 1
        let remote = host + 1
        XCTAssertTrue(ContextCapture.acceptsFocusedOwner(host, hostPID: host))
        XCTAssertTrue(ContextCapture.acceptsFocusedOwner(remote, hostPID: host))
        XCTAssertFalse(ContextCapture.acceptsFocusedOwner(getpid(), hostPID: host))
        XCTAssertFalse(ContextCapture.acceptsFocusedOwner(0, hostPID: host))
        XCTAssertFalse(ContextCapture.acceptsFocusedOwner(-1, hostPID: host))
        XCTAssertFalse(ContextCapture.acceptsFocusedOwner(remote, hostPID: getpid()))
    }

    private func ownWindow(_ content: NSView) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: offscreen, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = content
        showOffscreen(window)
        return window
    }

    func testOwnShotScrubsBearerInWalkAndFacts() async throws {
        let field = NSTextField(string: "Hinweis Bearer dummyToken42")
        let window = ownWindow(field)
        defer { window.close() }
        window.title = "API_KEY=dummyKey42"
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        let bounds = cgBounds(window), id = CGWindowID(window.windowNumber)
        let walk = await AppShotAX.walk(pid: getpid(), visible: bounds, wantsText: true, windowID: id)
        let facts = await AppShotContext.read(app: tell, mouse: nil, bounds: bounds, isDark: false, windowID: id)
        XCTAssertEqual(walk.pageTitle, "API_KEY=[REDACTED]")
        XCTAssertEqual(facts.ctx.windowTitle, "API_KEY=[REDACTED]")
        XCTAssertEqual(facts.ctx.before, "Hinweis Bearer [REDACTED]")
        for lines in [walk.text, facts.text] {
            XCTAssertTrue(lines.contains("Hinweis Bearer [REDACTED]"))
            XCTAssertFalse(lines.joined().contains("dummyToken42"))
        }
    }

    func testOwnShotChecksWholeDisplayOrExactWindow() async {
        let back = ownWindow(NSHostingView(rootView: SecureField("Passwort", text: .constant("Beispiel"))))
        let front = ownWindow(NSTextField(string: "Normales Fenster"))
        defer { front.close(); back.close() }
        back.setFrameOrigin(NSPoint(x: offscreen.maxX + 20, y: offscreen.minY))
        back.layoutIfNeeded()
        let area = cgBounds(front).union(cgBounds(back))
        func walk(_ id: CGWindowID?) async -> AppShotAX.Walk {
            await AppShotAX.walk(pid: getpid(), visible: area, wantsText: true, windowID: id)
        }
        let display = await walk(nil)
        XCTAssertTrue(display.secure)
        XCTAssertTrue(display.text.isEmpty)
        let id = CGWindowID(front.windowNumber)
        let normal = await walk(id)
        XCTAssertFalse(normal.secure)
        XCTAssertTrue(normal.text.contains("Normales Fenster"))
        let secret = await walk(CGWindowID(back.windowNumber))
        XCTAssertTrue(secret.secure)
        let outside = await AppShotAX.walk(pid: getpid(), visible: cgBounds(front), wantsText: true)
        XCTAssertFalse(outside.secure)
        back.contentView = NSTextField(string: "Zweites Fenster")
        let both = await walk(nil)
        XCTAssertFalse(both.secure)
        XCTAssertTrue(both.text.contains("Normales Fenster"))
        XCTAssertTrue(both.text.contains("Zweites Fenster"))
        front.sharingType = .none
        let missing = await walk(id)
        XCTAssertTrue(missing.secure)
        XCTAssertTrue(missing.text.isEmpty)
    }

    func testOwnShotSessionKeepsOnlyExactSafeWindowWithOrWithoutText() async throws {
        let safe = ownWindow(NSTextField(string: "Ausgewählt"))
        let secret = ownWindow(NSSecureTextField())
        defer { secret.close(); safe.close() }
        // Beide Fenster liegen übereinander, die Geometrie allein reicht nicht aus.
        let id = CGWindowID(safe.windowNumber), area = cgBounds(safe), app = tell
        let photo = F.photo([])
        for rich in [true, false] {
            for display in [false, true] {
                let overlay = AppShotDrawOverlay()
                overlay.headless = true
                let session = AppShotSession(options: .init(wholeDisplay: display, rich: rich), overlay: overlay, system: .init(
                    now: { 0 }, front: { app }, target: { _, whole in
                        whole ? .init(window: nil, display: area) : .init(window: id, display: nil, windowBounds: area)
                    },
                    mouse: { nil }, isDark: { false }, photo: { _, _ in .success(photo) }))
                session.start(withPhoto: true)
                let frame = try XCTUnwrap(session.current)
                let result = await session.finish().value
                let facts = await frame.facts?.value
                XCTAssertEqual(facts?.ctx.secure, display)
                XCTAssertEqual(result.images.count, display ? 0 : 1)
                XCTAssertEqual(facts?.text.contains("Ausgewählt"), rich && !display)
            }
        }
    }

    func testOwnShotLargeWindowClipsTextAndChecksEntireViewTree() async {
        let root = NSView(frame: NSRect(origin: .zero, size: offscreen.size))
        let window = ownWindow(root)
        defer { window.close() }
        func addRows(_ indices: Range<Int>) {
            for i in indices {
                let row = NSTextField(labelWithString: "Zeile \(i)")
                row.frame = NSRect(x: 0, y: i % 5 * 18, width: 150, height: 18)
                root.addSubview(row)
            }
        }
        func walk() async -> AppShotAX.Walk {
            window.layoutIfNeeded()
            return await AppShotAX.walk(pid: getpid(), visible: cgBounds(window), wantsText: true,
                                        windowID: CGWindowID(window.windowNumber))
        }
        addRows(0..<650)
        XCTAssertGreaterThan(root.accessibilityChildren()?.count ?? 0, 600)
        let normal = await walk()
        XCTAssertFalse(normal.secure)
        XCTAssertTrue(normal.text.contains("Zeile 0"))
        addRows(650..<2600)
        let large = await walk()
        XCTAssertFalse(large.secure)
        XCTAssertTrue(large.clipped)
        XCTAssertFalse(large.text.isEmpty)
        let host = NSHostingView(rootView: SecureField("Passwort", text: .constant("Beispiel")))
        host.frame = root.bounds
        root.addSubview(host)
        let secret = await walk()
        XCTAssertTrue(secret.secure)
        XCTAssertTrue(secret.text.isEmpty)
    }

    func testOwnShotRejectsUnsharedWindowsAndSecureSubtrees() async throws {
        let window = ownWindow(NSTextField(string: "Nur freigegeben"))
        defer { window.close() }
        func walk(_ window: NSWindow) async -> AppShotAX.Walk {
            let bounds = cgBounds(window), id = CGWindowID(window.windowNumber)
            return await Task.detached { await AppShotAX.walk(pid: getpid(), visible: bounds, wantsText: true, windowID: id) }.value
        }
        let normal = await walk(window)
        XCTAssertTrue(normal.text.contains("Nur freigegeben"))
        window.sharingType = .none
        let locked = await walk(window)
        XCTAssertTrue(locked.secure)
        XCTAssertTrue(locked.text.isEmpty)
        // Eigenes Fenster: Eine einmal entzogene Freigabe kommt in macOS 26.6.2 nicht verlässlich zurück (#258). Im selben
        // Fenster bliebe `secure` auch ohne Passwortfeld wahr, die Prüfung bewiese nichts.
        let secretWindow = ownWindow(NSHostingView(rootView: SecureField("Passwort", text: .constant("NichtWeitergeben"))))
        defer { secretWindow.close() }
        secretWindow.layoutIfNeeded()
        XCTAssertNotEqual(secretWindow.sharingType, NSWindow.SharingType.none)
        let secret = await walk(secretWindow)
        XCTAssertTrue(secret.secure)
        XCTAssertTrue(secret.text.isEmpty)
    }

    func testSettingsFieldFocus() async throws {
        let controller = try settingsWindow(AppState())
        let window = try XCTUnwrap(controller.window)
        defer { closeSettingsWindow(controller) }
        let app = tell, id = CGWindowID(window.windowNumber)
        func read() async -> DictationContext {
            await Task.detached {
                let secure = await ContextCapture.secureNow(pid: app.pid, bundleID: app.bundleID, windowID: id)
                let (ctx, ref) = await ContextCapture.captureWithElement(app: app, windowID: id)
                XCTAssertNil(ref)
                XCTAssertEqual(secure, ctx.secure)
                return ctx
            }.value
        }
        await F.settle()
        controller.search.query = "Hallo Welt!"
        controller.focusSearch()
        window.contentView?.layoutSubtreeIfNeeded()
        controller.focusSearch()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 6, length: 4))
        let normal = await read()
        XCTAssertFalse(normal.secure)
        XCTAssertEqual(normal.selectedText, "Welt")
        XCTAssertEqual(normal.before, "Hallo ")
        XCTAssertEqual(normal.after, "!")
        XCTAssertTrue(normal.hasSelection)
        // SettingsRootView selbst hat kein Passwortfeld. Ein echtes SwiftUI-SecureField
        // im selben Fenster benutzt den gemeinsamen AppKit-Feldeditor der Suche.
        window.makeFirstResponder(nil)
        window.contentViewController = NSHostingController(rootView: SecureField("Zugangsschlüssel", text: .constant("NichtWeitergeben")))
        window.layoutIfNeeded()
        let host = try XCTUnwrap(window.contentView)
        func secureField(in view: NSView) -> NSSecureTextField? {
            if let field = view as? NSSecureTextField { return field }
            for child in view.subviews {
                if let field = secureField(in: child) { return field }
            }
            return nil
        }
        let password = try XCTUnwrap(secureField(in: host))
        XCTAssertTrue(window.makeFirstResponder(password))
        let blocked = await read()
        XCTAssertTrue(blocked.secure)
        XCTAssertNil(blocked.before)
        XCTAssertNil(blocked.after)
        XCTAssertNil(blocked.selectedText)
        XCTAssertNil(blocked.windowTitle)
        let bounds = cgBounds(window)
        let shot = await Task.detached {
            await AppShotContext.read(app: app, mouse: nil, bounds: bounds, isDark: false, windowID: id)
        }.value
        XCTAssertTrue(shot.ctx.secure)
        XCTAssertTrue(shot.text.isEmpty)
        let overlay = AppShotDrawOverlay()
        overlay.headless = true
        let session = AppShotSession(options: .init(), overlay: overlay, system: .init(
            now: { 0 }, front: { app }, target: { _, _ in .init(window: id, display: nil, windowBounds: bounds) },
            mouse: { nil }, photo: { _, _ in
                XCTFail("Bei Passwortfokus darf kein Foto entstehen")
                return .failure(.failed("unerwartetes Foto"))
            }))
        session.start(withPhoto: true)
        let collected = await AppShotMessage.collect(await session.finish().value)
        XCTAssertTrue(collected.items.isEmpty)
        XCTAssertTrue(collected.result.images.isEmpty)
        XCTAssertNil(collected.only)
    }

    func testExternalProcessStaysExternal() async throws {
        let pid = getppid()
        let root = try XCTUnwrap(ContextCapture.externalApplication(pid))
        var owner: pid_t = 0
        XCTAssertEqual(AXUIElementGetPid(root, &owner), .success)
        XCTAssertEqual(owner, pid)
        let app = FrontApp(pid: pid, bundleID: nil, name: "Test runner")
        let context = await Task.detached { await ContextCapture.captureWithElement(app: app, deep: false).0 }.value
        XCTAssertEqual(context.appName, app.name)
    }

    // Nur Fensterwahl und Bildschirmfoto sind offscreen ersetzt. Die Pixel stammen vom
    // echten SettingsRootView. Pin und Schwärzung gehen durch die AppKit-Treffersuche.
    func testSettingsShotDelivery() async throws {
        let controller = try settingsWindow(AppState())
        let window = try XCTUnwrap(controller.window)
        defer { closeSettingsWindow(controller) }
        await F.settle()
        let app = tell, bounds = cgBounds(window), id = CGWindowID(window.windowNumber)
        let overlay = AppShotDrawOverlay()
        overlay.headless = true
        let session = AppShotSession(options: .init(), overlay: overlay, system: .init(
            now: { 0 }, front: { app }, target: { _, _ in .init(window: id, display: nil, windowBounds: bounds) },
            mouse: { nil },
            photo: { target, _ in
                await MainActor.run {
                    guard target.window == id, ContextCapture.ownWindowIDs.contains(id),
                          let view = NSApp.window(withWindowNumber: Int(id))?.contentView?.superview,
                          let image = SettingsRenderer.bitmap(of: view)?.cgImage else { return .failure(.excluded) }
                    return .success(AppShotPhoto(image: image, bounds: bounds, isWindow: true))
                }
            },
            element: { point, area, _ in
                await ContextCapture.captureMouseTarget(cgPoint: point, referenceBounds: area, pid: app.pid)
            },
            textUnder: { rect, _ in await ContextCapture.captureTextsInRects([rect], pid: app.pid) }))
        session.start(withPhoto: true)
        let frame = try XCTUnwrap(session.current)
        let facts = await frame.facts?.value
        XCTAssertTrue(facts?.text.contains("Töne abspielen") == true)
        XCTAssertTrue(facts?.text.contains("Verlauf speichern") == true)
        let photo = try await frame.photoTask.value.get()
        XCTAssertEqual(photo.image.width, Int(bounds.width * 2))
        func checkbox(_ label: String) throws -> CGPoint {
            let points = stride(from: 60, to: Int(bounds.height), by: 8).map {
                CGPoint(x: bounds.minX + 320, y: bounds.minY + CGFloat($0))
            }
            let hits = points.filter { point in
                let target = ContextCapture.OwnWindows.captureMouseTarget(MouseTarget(cgPoint: point))
                return target?.role == "AXCheckBox" && target?.label == label
            }
            return try XCTUnwrap(hits.dropFirst(hits.count / 2).first, label)
        }
        let pin = try checkbox("Töne abspielen"), hidden = try checkbox("Verlauf speichern")
        let rect = CGRect(x: hidden.x - 100, y: hidden.y - 20, width: 260, height: 40)
        overlay.testCommit(F.mark(pin.x, pin.y))
        overlay.testCommit(.init(marks: [.blur(rect)]))
        session.tapCommand()
        XCTAssertEqual(session.mode, .free)
        let result = await session.finish().value
        XCTAssertTrue(result.hasBlur)
        let redactions = await result.hidden?.value
        XCTAssertTrue(redactions?.texts.contains("Verlauf speichern") == true)
        XCTAssertEqual(redactions?.unsure, false)
        let collected = await AppShotMessage.collect(result, graceMs: 8_000)
        let item = try XCTUnwrap(collected.items.first)
        XCTAssertEqual(item.targets[1]?.label, "Töne abspielen")
        XCTAssertEqual(item.drawing.blurRects, [rect])
        XCTAssertFalse(item.facts.text.joined().contains("Verlauf speichern"))
        let package = AppShotMessage.package(text: "Schau hier", words: [], items: collected.items, only: nil, result: collected.result)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = await AppShotDelivery.write(collected.result, root: root) { [items = collected.items] names, _ in
            var named = items
            for i in named.indices { named[i].fileNames = names[named[i].number] ?? [] }
            return AppShotMessage.document(package.annotated, words: [], items: named, only: nil, date: Date())
        }.value
        XCTAssertTrue(files.dropped.isEmpty)
        let document = try XCTUnwrap(files.urls.first { $0.pathExtension == "md" })
        let markdown = try String(contentsOf: document, encoding: .utf8)
        XCTAssertTrue(markdown.contains("Töne abspielen"))
        XCTAssertFalse(markdown.contains("Verlauf speichern"))
        XCTAssertGreaterThan(files.urls.count, 1)
        for url in files.urls where url != document {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url))?.cgImage)
            XCTAssertGreaterThan(image.width, 0)
            XCTAssertTrue(markdown.contains(url.lastPathComponent))
            XCTAssertFalse(AppShotOCR.lines(image).map(\.text).joined(separator: " ").contains("Verlauf speichern"))
        }
    }

    /// „Keine Spur“ gilt auch für Bild und Kontext: weg nach der privaten Frist, nie im Ordner der normalen App-Shots.
    func testPrivateAppShotLeavesNoFilesBehind() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ policy: AppShotDelivery.ClipboardPolicy) async throws -> AppShotDelivery.Files {
            let files = await AppShotDelivery.write(AppShotResult(), policy: policy, home: home, privateLifetime: 0.3) { _, _ in "Diktierter Satz" }.value
            XCTAssertEqual(files.urls.map(\.lastPathComponent), [AppShotFolder.packetName])
            // Der Agent liest die Dateien erst nach dem Einfügen.
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(files.urls.first).path))
            return files
        }
        let normal = try await write(.keep), hidden = try await write(.privateShot)
        XCTAssertNotEqual(normal.folder?.deletingLastPathComponent(), hidden.folder?.deletingLastPathComponent())
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(normal.folder).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(hidden.folder).path))

        // Beendet vor Ablauf der Frist
        _ = try await write(.privateShot)
        AppShotFolder.closePrivate(home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AppShotFolder.root(.privateShot, home: home).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(normal.folder).path))
    }

    /// Das Aufräumen beim Start läuft nebenher und darf einen App-Shot nicht treffen, der schneller war.
    func testStartupCleanupRemovesLeftoversButNotANewPrivateShot() async throws {
        let fm = FileManager.default
        for shotFirst in [true, false] {
            let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: home) }
            let leftover = AppShotFolder.root(.privateShot, home: home).appendingPathComponent("appshot-20260101-120000-AAAA")
            try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
            if !shotFirst { AppShotFolder.removePrivateLeftovers(home: home) }
            let shot = await AppShotDelivery.write(AppShotResult(), policy: .privateShot, home: home) { _, _ in "Diktierter Satz" }.value
            if shotFirst { AppShotFolder.removePrivateLeftovers(home: home) }
            XCTAssertFalse(fm.fileExists(atPath: leftover.path), "shotFirst: \(shotFirst)")
            XCTAssertTrue(fm.fileExists(atPath: try XCTUnwrap(shot.urls.first).path), "shotFirst: \(shotFirst)")
        }
    }

    func testNothingPrivateIsWrittenAfterQuitting() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = AppShotFolder.root(.privateShot, home: home)
        func shot(_ files: Task<[AppShotRender.File], Never>) -> AppShotResult {
            AppShotResult(images: [.init(number: 1, drawing: .init(), bounds: .zero, scale: 1, visits: [], isWindow: false, automatic: false,
                                         targets: [:], files: files, ocr: Task { .init() }, facts: Task { .init(ctx: DictationContext(bundleID: nil)) })])
        }
        let images = (1...6).map { AppShotRender.File(name: "Bild-\($0).png", data: Data(count: 400_000)) }
        // Einer wartet beim Beenden noch auf sein Bild, die anderen schreiben gerade.
        let (rendered, finish) = AsyncStream<Void>.makeStream()
        let waiting = AppShotDelivery.write(shot(Task.detached { for await _ in rendered {}; return images }), policy: .privateShot, home: home) { _, _ in "Diktierter Satz" }
        let writing = (0..<8).map { _ in
            AppShotDelivery.write(shot(Task.detached { images }), policy: .privateShot, home: home) { _, _ in "Diktierter Satz" }
        }
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: root.path), Date() < deadline { try await Task.sleep(for: .microseconds(200)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))

        AppShotFolder.closePrivate(home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        finish.finish()
        for task in writing { _ = await task.value }
        let late = await waiting.value
        XCTAssertTrue(late.urls.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "verspätetes Schreiben legt den Ordner neu an")
    }

    private func words(_ list: [(String, Double)]) -> [AppShotReferences.Word] { list.map { .init(text: $0.0, start: $0.1, end: $0.1 + 0.2) } }

    func testTellSettingsAreAWindowTargetUnlessDisplayRequested() {
        let tell = FrontApp(pid: getpid(), bundleID: "app.tell", name: "Tell")
        let target = AppShotSession.target(tell, false) { pid in pid == tell.pid ? (42, F.bounds) : nil }
        XCTAssertEqual(target.window, 42)
        XCTAssertEqual(target.windowBounds, F.bounds)
        XCTAssertNil(AppShotSession.target(tell, true) { _ in (42, F.bounds) }.window)
    }

    func testTellDisplayExceptionsNeverOverridePrivacy() {
        let filter = AppShotPhoto.Filter(ownPID: 100, excluded: ["APP.PRIVATE"], ownWindows: [42, 43])
        XCTAssertTrue(filter.excludesApp(pid: 101, bundleID: "app.private"))
        XCTAssertFalse(filter.includesOwnWindow(pid: 101, bundleID: "app.private", id: 42, layer: 0))
        XCTAssertFalse(filter.excludesApp(pid: 102, bundleID: "app.other"))
        XCTAssertTrue(filter.excludesApp(pid: 100, bundleID: "app.tell"))
        XCTAssertFalse(filter.includesOwnWindow(pid: 100, bundleID: "app.private", id: 42, layer: 0))
        XCTAssertFalse(filter.includesOwnWindow(pid: 100, bundleID: "app.tell", id: 42, layer: 24))
        XCTAssertFalse(filter.includesOwnWindow(pid: 100, bundleID: "app.tell", id: 44, layer: 0))
        for id: CGWindowID in [42, 43] {
            XCTAssertTrue(filter.includesOwnWindow(pid: 100, bundleID: "app.tell", id: id, layer: 0))
        }
    }

    func testTellHitSkipsPanelsButStopsAtSettings() {
        func row(_ id: CGWindowID, _ layer: Int, _ pid: pid_t) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: F.bounds.dictionaryRepresentation]
        }
        let list = [row(40, 24, getpid()), row(41, 0, getpid()), row(42, 0, getpid()), row(43, 0, 101)]
        let point = CGPoint(x: 50, y: 80)
        XCTAssertEqual(ContextCapture.windowOwnerPID(at: point, in: list, ownWindows: [40, 42]), getpid())
        XCTAssertEqual(ContextCapture.windowOwnerPID(at: point, in: list, ownWindows: [40]), 101)
    }

    private let offscreen = NSRect(x: -30_000, y: -30_000, width: 320, height: 100)

    private func showOffscreen(_ window: NSWindow) {
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.setFrame(offscreen, display: false)
        window.orderFrontRegardless()
        window.layoutIfNeeded()
    }

    func testOwnWindowIDsFollowAppKitVisibilityAndSharing() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: offscreen, styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: offscreen, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .normal
        let arrow = ArrowShot.makePanel()
        let windows = [window, panel, arrow]
        defer { for w in windows { w.close() } }
        for w in windows {
            showOffscreen(w)
            XCTAssertTrue(w.isVisible)
        }
        XCTAssertEqual(arrow.level, .statusBar)
        XCTAssertTrue(arrow.ignoresMouseEvents)
        XCTAssertTrue(arrow.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(CGWindowID(arrow.windowNumber)))
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(CGWindowID(panel.windowNumber)))
        let id = CGWindowID(window.windowNumber)
        XCTAssertTrue(ContextCapture.ownWindowIDs.contains(id))
        // 26.12.2026, macOS 26.6.2: sharingType = .none ist einseitig, deshalb ein eigenes Fenster.
        let unshared = NSWindow(contentRect: offscreen, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { unshared.close() }
        showOffscreen(unshared)
        let unsharedID = CGWindowID(unshared.windowNumber)
        XCTAssertTrue(ContextCapture.ownWindowIDs.contains(unsharedID))
        unshared.sharingType = .none
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(unsharedID))
        window.level = .floating
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(id))
        window.level = .normal
        XCTAssertTrue(ContextCapture.ownWindowIDs.contains(id))
        window.orderOut(nil)
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(id))
        showOffscreen(window)
        XCTAssertTrue(ContextCapture.ownWindowIDs.contains(id))
        window.miniaturize(nil)
        for _ in 0..<100 where !window.isMiniaturized { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(window.isMiniaturized)
        XCTAssertFalse(ContextCapture.ownWindowIDs.contains(id))
    }

    private final class ProtectedCell: NSTextFieldCell {
        override func accessibilityAttributeNames() -> [NSAccessibility.Attribute] {
            super.accessibilityAttributeNames() + [.init(rawValue: "AXSecure")]
        }
        override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
            attribute.rawValue == "AXSecure" ? true : nil
        }
    }

    func testOwnShotProtectedCellBlocksFocusAndWalk() async {
        let field = NSTextField()
        field.cell = ProtectedCell(textCell: "Nur über AXSecure geschützt")
        field.isEditable = true
        let window = ownWindow(field)
        defer { window.close() }
        let id = CGWindowID(window.windowNumber)
        let walk = await AppShotAX.walk(pid: getpid(), visible: cgBounds(window), wantsText: true, windowID: id)
        XCTAssertTrue(walk.secure)
        XCTAssertTrue(walk.text.isEmpty)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(ContextCapture.OwnWindows.secureFocus(windowID: id))
    }

    func testOwnWindowHitsUnderCanvasRespectOrderAndSecureFields() throws {
        _ = NSApplication.shared
        let back = NSWindow(contentRect: offscreen, styleMask: .borderless, backing: .buffered, defer: false)
        let front = NSWindow(contentRect: offscreen, styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = DrawCanvasPanel(frame: offscreen)
        back.contentView = NSTextField(string: "Hintergrund")
        front.contentView = NSTextField(string: "Clipadresse")
        canvas.contentView = NSTextField(string: "Leinwand")
        defer { canvas.close(); front.close(); back.close() }
        for w in [back, front, canvas] { showOffscreen(w) }
        XCTAssertTrue(canvas.isVisible)
        XCTAssertFalse(canvas.ignoresMouseEvents)
        let point = CGPoint(x: offscreen.midX, y: (NSScreen.screens.first?.frame.height ?? 0) - offscreen.midY)
        let rect = CGRect(x: point.x - 20, y: point.y - 6, width: 40, height: 12)
        func target() -> MouseTarget? { ContextCapture.OwnWindows.captureMouseTarget(MouseTarget(cgPoint: point)) }
        func texts() -> [String] { ContextCapture.OwnWindows.captureTextsInRects([rect], maxPerRect: 9) }
        XCTAssertEqual(target()?.role, "AXTextField")
        XCTAssertEqual(target()?.label, "Clipadresse")
        XCTAssertEqual(texts(), ["Clipadresse"])
        back.orderFrontRegardless()
        XCTAssertEqual(target()?.label, "Hintergrund")
        XCTAssertEqual(texts(), ["Hintergrund"])
        front.orderFrontRegardless()
        let protected = NSTextField()
        protected.cell = ProtectedCell(textCell: "Nur über AXSecure geschützt")
        front.contentView = protected
        front.layoutIfNeeded()
        XCTAssertTrue(front.accessibilityHitTest(NSPoint(x: offscreen.midX, y: offscreen.midY)) is ProtectedCell)
        XCTAssertNil(target())
        XCTAssertEqual(texts(), [])

        let secure = NSHostingView(rootView: SecureField("Zugangsschlüssel", text: .constant("Beispiel")))
        secure.sizingOptions = []
        front.contentView = secure
        front.layoutIfNeeded()
        let hit = try XCTUnwrap(front.accessibilityHitTest(NSPoint(x: offscreen.midX, y: offscreen.midY)) as? NSAccessibilityProtocol)
        XCTAssertEqual(hit.accessibilitySubrole(), .secureTextField)
        XCTAssertNil(target())
        XCTAssertEqual(texts(), [])
    }

    func testTellShotPanelsCannotTakeFocus() {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let overlay = AppShotDrawOverlay()
        overlay.begin(initiallyHidden: true)
        defer { overlay.finish() }
        let canvases = app.windows.filter { !existing.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(canvases.count, NSScreen.screens.count)
        // Die produktive Konfiguration auch ohne angeschlossenen Bildschirm prüfen.
        let size = NSSize(width: 180, height: 60)
        let canvas = DrawCanvasPanel(frame: offscreen)
        XCTAssertEqual(canvas.level.rawValue, NSWindow.Level.statusBar.rawValue - 1)
        XCTAssertFalse(canvas.ignoresMouseEvents)
        let panels = canvases + [canvas, HUDPanel(size: size), ClipFloatingPanel(size: size), SnapGuidePanel(), ArrowShot.makePanel()]
        for panel in panels {
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertNotEqual(panel.level, .normal)
            XCTAssertNotEqual(panel.accessibilitySubrole(), .standardWindow)
        }
    }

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

    func testUnreadableFieldDropsPhotoWithoutCallingItAPassword() async {
        let w = F.world()
        w.safety = ["app.eins": .unreadable]
        let (s, _) = F.session(w)
        var hints: [String] = []
        s.onHint = { hints.append($0) }
        s.start(withPhoto: true)
        await F.settle()
        XCTAssertEqual(s.count, 0)
        XCTAssertEqual(hints, ["Feld nicht lesbar, kein Bild"])
        let result = await s.finish().value
        XCTAssertTrue(result.images.isEmpty)
        XCTAssertEqual(result.dropped.first?.why, "Feld nicht lesbar")
    }

    func testPasswordOrExcludedAppFromSecondImageOn() async {
        let w = F.world()
        w.safety = ["app.geheim": .sensitive]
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

    func testBlurOCRAloneCannotAuthorizeWindowText() async throws {
        for axTexts in [[], [person]] {
            let w = F.world()
            w.photo = F.photo([("Clipadresse gekürzt", CGPoint(x: 40, y: 40))])
            w.under = axTexts
            w.text = ["app.eins": ["https://example.org/clips/123456789"]]
            let (session, overlay) = F.session(w)
            session.start(withPhoto: true)
            await F.settle()
            overlay.testCommit(blur)
            let result = await session.finish().value
            let read = try XCTUnwrap(result.hidden)
            let hidden = await read.value
            XCTAssertFalse(DeepAppContext.redactionNeedles(from: hidden.texts.filter { $0 != person }).isEmpty)
            XCTAssertEqual(hidden.unsure, axTexts.isEmpty)
            let collected = await AppShotMessage.collect(result, graceMs: 8_000)
            let item = try XCTUnwrap(collected.items.first)
            XCTAssertEqual(item.facts.text.isEmpty, axTexts.isEmpty)
        }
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
