#if DEBUG || TELL_DEV
import AppKit

/// `Tell --appshot-demo <drehbuch.json> <ordner>`: ein ganzer App-Shot aus einem synthetischen Drehbuch, ohne Fenster,
/// Tasten oder Mikrofon. Echt sind Sitzung, Verpixeln, Texterkennung, Bildarbeit, Verweise, Nachricht und Dokument.
/// Aus der Datei kommen Fotos, Wörter mit Zeiten und das, was sonst die Bedienungshilfen melden.
@MainActor
enum AppShotDemo {
    struct Script: Decodable {
        struct Step: Decodable {
            var t: Double
            var photo: String?, app: App?, say: String?, mark: String?, at: [CGFloat]?, element: Element?, do_: String?
            enum CodingKeys: String, CodingKey { case t, photo, app, say, mark, at, element, do_ = "do" }
        }
        struct App: Decodable {
            var id: String, name: String, version: String?, title: String?, url: String?, file: String?, repo: String?
            var before: String?, after: String?, text: [String]?, selected: String?, scroll: Int?, media: [String]?, secure: Bool?
            var console: [String]?, network: [String]?, banners: [String]?
            var terminal: String?, directory: String?, command: String?
        }
        struct Element: Decodable { var role: String, label: String?, value: String?, selector: String?, parent: String? }
        var text: String?
        var steps: [Step]
        var excluded: [String]?
    }

    private final class World: @unchecked Sendable {
        var t = 0.0, app: Script.App?, photo: AppShotPhoto?, element: Script.Element?
    }

    private static func facts(_ a: Script.App?, _ dark: Bool) -> AppShotFacts {
        guard let a else { return AppShotFacts(ctx: .init()) }
        var c = DictationContext(bundleID: a.id, appName: a.name)
        c.windowTitle = a.title; c.fullURL = a.url; c.documentPath = a.file; c.repoRoot = a.repo; c.selectedText = a.selected
        c.before = a.before; c.after = a.after; c.secure = a.secure == true
        c.domain = a.url.flatMap { URL(string: $0)?.host }
        guard !c.secure else { return AppShotFacts(ctx: DictationContext(bundleID: a.id, appName: a.name)) }
        if let t = a.terminal {
            var d = DeepAppSnapshot(kind: "Terminal")
            d.terminalTail = DeepAppContext.scrubSecrets(t); d.workingDirectory = a.directory; d.foregroundCommand = a.command
            if let g = a.directory.flatMap({ DeepAppContext.gitInfo(forDirectory: $0) }) { d.gitBranch = g.branch; d.gitHead = g.head }
            c.deepContext = d
        } else if a.file != nil { c.deepContext = DeepAppContext.capture(app: nil, ctx: c) }
        if a.console != nil || a.network != nil || a.banners != nil {
            c.asideDiag = AsideDiagnostics(consoleErrors: a.console ?? [], networkErrors: a.network ?? [], alertBanners: a.banners ?? [])
        }
        if T3Bridge.isT3App(a.id) { c.before = nil; c.after = nil; c.fullURL = nil; c.domain = nil }
        return AppShotFacts(ctx: c, appVersion: a.version, dark: dark, scrollPercent: a.scroll, media: a.media ?? [],
                            text: (a.text ?? []).map(DeepAppContext.scrubSecrets))
    }

    static func run(script path: String, out: String) async -> Int32 {
        _ = NSApplication.shared
        let file = URL(fileURLWithPath: path), root = URL(fileURLWithPath: out, isDirectory: true)
        guard let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Script.self, from: data) else { print("Drehbuch nicht lesbar"); return 2 }
        let w = World(), overlay = AppShotDrawOverlay()
        overlay.headless = true
        func box() -> CGRect { w.photo?.bounds ?? CGRect(x: 0, y: 0, width: 1440, height: 900) }
        let session = AppShotSession(options: .init(excluded: s.excluded ?? []), overlay: overlay, system: .init(
            now: { w.t }, front: { w.app.map { FrontApp(pid: 0, bundleID: $0.id, name: $0.name, bundleURL: nil) } },
            target: { _, _ in .init(window: nil, display: box(), windowBounds: box()) }, mouse: { nil }, isDark: { false },
            photo: { _, _ in w.photo.map { .success($0) } ?? .failure(.failed("kein Foto")) },
            fieldSafety: { _ in w.app?.secure == true ? .sensitive : .safe },
            facts: { [w] _, _, _, dark in await MainActor.run { facts(w.app, dark) } },
            element: { p, _, _ in w.element.map { MouseTarget(cgPoint: p, role: $0.role, label: $0.label, parentLabel: $0.parent, value: $0.value, selector: $0.selector) } },
            textUnder: { _, _ in [] }))
        session.onHint = { print("Pille: \($0)") }
        var words: [AppShotReferences.Word] = [], said: [String] = [], started = false
        let began = ProcessInfo.processInfo.systemUptime
        /// In Echtzeit: sonst hätte die Nebenarbeit weniger Zeit als bei einem gesprochenen App-Shot
        func wait(until t: Double) async {
            let left = t - (ProcessInfo.processInfo.systemUptime - began)
            if left > 0 { try? await Task.sleep(for: .seconds(left)) }
        }
        for step in s.steps.sorted(by: { $0.t < $1.t }) {
            await wait(until: step.t)
            w.t = step.t
            if let a = step.app { w.app = a }
            if let p = step.photo {
                guard let img = NSBitmapImageRep(data: (try? Data(contentsOf: file.deletingLastPathComponent().appendingPathComponent(p))) ?? Data())?.cgImage else { print("Foto fehlt: \(p)"); return 2 }
                w.photo = AppShotPhoto(image: img, bounds: CGRect(x: 0, y: 0, width: img.width / 2, height: img.height / 2), isWindow: true)
                if started { session.nextPhoto() } else { started = true; session.start(withPhoto: true) }
                try? await Task.sleep(for: .milliseconds(120))
            }
            if let m = step.mark, let a = step.at {
                w.element = step.element
                var d = AppShotDrawing()
                switch m {
                case "rect": d.marks = [.rect(CGRect(x: a[0], y: a[1], width: a[2], height: a[3]))]
                case "blur": d.marks = [.blur(CGRect(x: a[0], y: a[1], width: a[2], height: a[3]))]
                case "arrow": d.marks = [.arrow(start: CGPoint(x: a[0], y: a[1]), end: CGPoint(x: a[2], y: a[3]))]
                case "circle":
                    d.marks = [.stroke(.init(points: (0...40).map { k in
                        let g = Double(k) / 40 * 2 * .pi
                        return CGPoint(x: a[0] + a[2] / 2 * (1 + CGFloat(cos(g))), y: a[1] + a[3] / 2 * (1 + CGFloat(sin(g))))
                    }))]
                default: d.marks = [.pin(.init(number: 1, point: CGPoint(x: a[0], y: a[1])))]
                }
                overlay.testCommit(d)
                try? await Task.sleep(for: .milliseconds(60))
            }
            if let say = step.say {
                said.append(say)
                for (k, x) in say.split(separator: " ").enumerated() { words.append(.init(text: String(x), start: step.t + Double(k) * 0.28, end: step.t + Double(k) * 0.28 + 0.24)) }
            }
            switch step.do_ {
            case "frei": session.tapCommand()
            case "verwerfen": session.delete()
            default: break
            }
        }
        w.t = max(w.t, words.last?.end ?? 0) + 0.2
        await wait(until: w.t)
        let t0 = ProcessInfo.processInfo.systemUptime
        let result = await session.finish().value
        let got = await AppShotMessage.collect(result)
        let p = AppShotMessage.package(text: s.text ?? said.joined(separator: " "), words: words, items: got.items, only: got.only, result: got.result)
        let ready = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        let f = await AppShotDelivery.write(got.result, root: root) { [words] names, _ in
            var items = got.items
            for i in items.indices { items[i].fileNames = names[items[i].number] ?? [] }
            return AppShotMessage.document(p.annotated, words: words, items: items, only: got.only, date: Date(timeIntervalSince1970: 1_797_240_000))
        }.value
        if let folder = f.folder { try? p.message.write(to: folder.appendingPathComponent("Nachricht.txt"), atomically: true, encoding: .utf8) }
        print("Text bereit nach \(Int(ready)) ms, \(f.urls.count) Dateien in \(f.folder?.path ?? "-")\n\n\(p.message)")
        return 0
    }
}
#endif
