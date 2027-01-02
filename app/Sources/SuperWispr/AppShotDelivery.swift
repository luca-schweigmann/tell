import AppKit

/// Bringt einen fertigen App-Shot ans Ziel. Regel: der Text wartet nie auf die Bilder. Was nicht ankommt, liegt
/// vollständig in der Zwischenablage und die Pille sagt es.
@MainActor
final class AppShotDelivery {
    /// Dateien eines App-Shots, sobald sie geschrieben sind
    struct Files: Sendable { var urls: [URL] = []; var folder: URL?; var dropped: [String] = [] }

    private(set) var package: AppShotPackage
    let files: Task<Files, Never>
    private let board: any Clipboard
    private let clipboardPolicy: ClipboardPolicy
    /// Nach dem Einfügen im Eingabefeld gesehen. nil = das Feld lässt sich nicht lesen
    private(set) var seen: Bool?

    enum ClipboardPolicy { case keep, restore, privateShot }

    static func wire(_ pipeline: inout DictationPipeline, keepInClipboard: Bool,
                     deliver: @escaping @MainActor (String, ClipboardPolicy) async -> PasteResult) {
        // Das Ziel ist der gewählte Chat, nicht das fokussierte Eingabefeld.
        let safety = pipeline.fieldSafetyNow
        pipeline.fieldSafetyNow = { safety() == .sensitive ? .sensitive : .safe }
        pipeline.paste = { await deliver($0, keepInClipboard ? .keep : .restore) }
        pipeline.pastePrivately = { await deliver($0, .privateShot) }
    }

    init(_ package: AppShotPackage, files: Task<Files, Never>, board: any Clipboard = NSPasteboard.general,
         clipboardPolicy: ClipboardPolicy = .keep) {
        self.clipboardPolicy = clipboardPolicy
        self.package = package; self.files = files; self.board = board
    }

    /// T3 Code nimmt 100 Dateien und 80 MiB Bilder je Nachricht, Claude 20 Dateien je Chat
    nonisolated static let maxFiles = 99
    nonisolated static let maxBytes = 78_000_000
    nonisolated static func fileLimit(_ bundleID: String?) -> Int { bundleID?.lowercased() == "com.anthropic.claudefordesktop" ? 20 : maxFiles }

    /// Ein privater App-Shot liegt nur so lange auf der Platte, wie ein Agent ihn lesen muss (Inkognito: keine Spur).
    nonisolated static func write(_ result: AppShotResult, policy: ClipboardPolicy, home: URL = SuperWisprHome.url,
                                  privateLifetime: TimeInterval = RescueBuffer.privateLifetime,
                                  document: @escaping @Sendable ([Int: [String]], [String]) -> String?) -> Task<Files, Never> {
        let files = write(result, root: AppShotFolder.root(policy, home: home), document: document)
        if policy == .privateShot {
            Task.detached(priority: .utility) {
                guard let folder = await files.value.folder else { return }
                try? await Task.sleep(for: .seconds(privateLifetime))
                AppShotFolder.remove(folder)
            }
        }
        return files
    }

    /// Bilder und Kontext in einen eigenen Ordner schreiben. `document` bekommt die wirklichen Dateinamen.
    nonisolated static func write(_ result: AppShotResult, root: URL,
                                  document: @escaping @Sendable ([Int: [String]], [String]) -> String?) -> Task<Files, Never> {
        Task.detached(priority: .userInitiated) {
            var groups: [(number: Int, files: [AppShotRender.File])] = []
            for i in result.images { groups.append((i.number, await i.files.value)) }
            var notes: [String] = []
            var all = groups.flatMap(\.files)
            func size() -> Int { all.reduce(0) { $0 + $1.data.count } }
            if all.count >= maxFiles || size() > maxBytes {
                all.removeAll { $0.name.contains("Ausschnitte") }
                notes.append("Vergrößerte Ausschnitte weggelassen, sonst wären es zu viele oder zu große Dateien.")
            }
            if size() > maxBytes {   // sehr viele große Fotos: kleiner kodieren statt eins wegzulassen
                all = all.map { f in
                    guard let img = NSBitmapImageRep(data: f.data), let jpg = img.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return f }
                    return .init(name: (f.name as NSString).deletingPathExtension + ".jpg", data: jpg)
                }
                notes.append("Bilder als JPEG gespeichert, damit alle in eine Nachricht passen.")
            }
            for g in groups where g.files.isEmpty { notes.append("Bild \(g.number) ließ sich nicht sicher fertigstellen und fehlt.") }
            let names = Set(all.map { ($0.name as NSString).deletingPathExtension })
            var byNumber: [Int: [String]] = [:]
            for g in groups {
                let bases = g.files.map { ($0.name as NSString).deletingPathExtension }.filter(names.contains)
                byNumber[g.number] = bases.compactMap { b in all.first { ($0.name as NSString).deletingPathExtension == b }?.name }
            }
            guard let folder = AppShotFolder.create(in: root) else { return Files(dropped: ["Ordner nicht anlegbar"]) }
            var urls = all.compactMap { AppShotFolder.write($0, to: folder) }
            if let text = document(byNumber, notes), let u = AppShotFolder.write(.init(name: AppShotFolder.packetName, data: Data(text.utf8)), to: folder) { urls.append(u) }
            return Files(urls: urls, folder: folder, dropped: notes)
        }
    }

    /// Claude nimmt 20 Dateien: dann je vier Bilder lesbar auf ein Blatt, in einem Unterordner
    nonisolated static func fitted(_ f: Files, limit: Int) async -> [URL] {
        guard f.urls.count > limit, let folder = f.folder else { return f.urls }
        let images = f.urls.filter { $0.pathExtension != "md" && !$0.lastPathComponent.contains("Ausschnitte") }
        let rest = f.urls.filter { $0.pathExtension == "md" }
        if images.count + rest.count <= limit { return images + rest }
        return await Task.detached(priority: .userInitiated) {
            var out: [URL] = []
            for start in stride(from: 0, to: images.count, by: 4) {
                let part = images[start..<min(start + 4, images.count)]
                let loaded = part.enumerated().compactMap { k, u in
                    NSImage(contentsOf: u)?.cgImage(forProposedRect: nil, context: nil, hints: nil).map { (number: start + k + 1, label: "", image: $0) }
                }
                if loaded.count == 1 { out.append(part.first!); continue }
                guard let sheet = AppShotComposer.composeMultiFrame(loaded),
                      let file = AppShotRender.encode(sheet, name: "Bilder-\(start + 1)-bis-\(start + loaded.count)"),
                      let url = AppShotFolder.write(file, to: folder) else { return f.urls }
                out.append(url)
            }
            return out + rest
        }.value
    }

    // MARK: Zwischenablage

    /// Text und Dateien so in die Zwischenablage, dass jedes Ziel das Beste daraus nimmt
    @discardableResult
    func writeAll(_ urls: [URL]) -> Int {
        Paster.writeFiles(text: package.message, files: urls, to: board, transient: clipboardPolicy == .privateShot)
    }

    /// Ohne Agent: Text sofort, Bilder nachreichen, solange die Zwischenablage noch uns gehört.
    func copy(graceMs: Double = 300) async {
        var ours = -1
        if case .done(let f) = await LocalSTT.withBudget(ms: graceMs, { [files] in await files.value }) {
            ours = writeAll(f.urls)
        } else {
            ours = writeAll([])
            let f = await files.value
            guard board.changeCount == ours else { return }
            ours = writeAll(f.urls)
        }
        AppShotPaste.shared.arm(self, count: ours)
    }

    /// In den Composer eines Agenten: Text, dann Dateien. Danach liegt alles in der Zwischenablage.
    func send(to bundleID: String?) async -> CodingAgentDelivery.Outcome {
        guard let bundleID, let app = CodingAgentDelivery.runningApp(bundleID), !CodingAgentDelivery.isTerminal(bundleID) else {
            await copy()
            return bundleID.flatMap(CodingAgentTracker.name).map { .clipboardOnly($0) } ?? .noAgent
        }
        return await run(app, name: bundleID)
    }

    /// `name`: Bundle-ID für `CodingAgentTracker`; von Hand eingefügt gilt jede Chromium-App
    private func run(_ app: NSRunningApplication, name bundleID: String) async -> CodingAgentDelivery.Outcome {
        var urls: [URL]?
        var last = -1
        let first = Paster.write(package.message, to: board, transient: true)
        last = first
        var fx = CodingAgentDelivery.effects(app) { [self] clip in
            switch clip {
            case .text: last = Paster.write(package.message, to: board, transient: true)
            case .files: last = writeAll(urls ?? [])
            case .appShot: break   // liegt nach `.files` schon richtig
            }
            return last
        }
        fx.filesReady = { [files] in
            let f = await files.value
            let fit = await Self.fitted(f, limit: Self.fileLimit(bundleID))
            urls = fit
            return !fit.isEmpty
        }
        let out = await CodingAgentDelivery.deliver(to: bundleID, hasImage: true, clipboardCount: first, effects: fx)
        if case .pasted = out {
            func letters(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.filter(CharacterSet.alphanumerics.contains))) }
            seen = fx.composerText().map { letters($0).contains(letters(String(package.message.prefix(60)))) }
        }
        // Nicht (ganz) angekommen: das Vollständige liegt bereit, außer Luca hat inzwischen selbst kopiert
        if board.changeCount == last, out != .clipboardChanged {
            if urls == nil { urls = await files.value.urls }
            if board.changeCount == last { last = writeAll(urls ?? []) }
        }
        // Nach „nur Text“ fehlen genau die Dateien: ein gewöhnliches ⌘V liefert sie, der Text käme sonst doppelt
        if case .textOnly = out { AppShotPaste.shared.disarm() } else if out != .clipboardChanged { AppShotPaste.shared.arm(self, count: last) }
        return out
    }

    /// Von Hand gedrücktes ⌘V in einer Chromium-App: gleicher Weg, am aktuellen Fokus
    fileprivate func pasteByHand(_ app: NSRunningApplication) async {
        let urls = await files.value.urls
        guard let id = app.bundleIdentifier else { Paster.sendCommandV(); return }
        let fit = await Self.fitted(Files(urls: urls, folder: await files.value.folder), limit: Self.fileLimit(id))
        let pb = board, first = Paster.write(package.message, to: pb, transient: true)
        guard first >= 0, pb.changeCount == first else { return }
        let fx = CodingAgentDelivery.effects(app) { _ in -1 }
        let before = fx.composerText()
        Paster.sendCommandV()
        var waited = 0.0
        while waited < CodingAgentDelivery.textTimeout, before == nil || fx.composerText() == before {
            await fx.sleep(CodingAgentDelivery.poll); waited += CodingAgentDelivery.poll
        }
        guard pb.changeCount == first else { return }
        let count = writeAll(fit)
        AppShotPaste.shared.arm(self, count: count)
        guard !fit.isEmpty, fx.isFrontmost() else { return }
        Paster.sendCommandV()
    }

    /// Composer-Modus: T3 Code hat den Text über den Link schon, es fehlen nur die Dateien
    func attachInT3(restoreDelayMs: Int) async -> Bool {
        let f = await files.value
        guard !f.urls.isEmpty, Paster.accessibilityTrusted else { return false }
        let probe = String(package.message.prefix(40)), end = Date().addingTimeInterval(1.5)
        var pid: pid_t?
        while Date() < end {
            if let front = NSWorkspace.shared.frontmostApplication, T3Bridge.isT3App(front.bundleIdentifier),
               let focus = ComposerAX.focusedComposer(pid: front.processIdentifier),
               ContextCapture.value(of: focus.element)?.contains(probe) == true { pid = front.processIdentifier; break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        guard pid != nil else { _ = writeAll(f.urls); return false }
        let initial = board.changeCount, snap = Paster.originalSnapshot(board, count: initial)
        let ours = writeAll(f.urls)
        guard ours >= 0, board.changeCount == ours, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        Paster.sendCommandV()
        if clipboardPolicy == .keep { AppShotPaste.shared.arm(self, count: ours) }
        else { Paster.scheduleRestore(snap, to: board, ours: ours, delayMs: restoreDelayMs) }
        return true
    }
}

/// Liegt ein App-Shot in der Zwischenablage, braucht ein von Hand gedrücktes ⌘V in Chromium-Apps zwei Schritte:
/// dort verdrängen Dateien den Text. Der Tasten-Monitor fragt `wants`, alles andere entscheidet der Main-Thread.
@MainActor
final class AppShotPaste {
    static let shared = AppShotPaste()
    private var delivery: AppShotDelivery?
    private var count = -1
    private var busy = false
    private let flag = Flag()

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var value: Bool { get { lock.withLock { on } } set { lock.withLock { on = newValue } } }
    }
    /// aus dem Tap-Thread lesbar
    nonisolated var wants: @Sendable () -> Bool { { [flag] in flag.value } }

    func arm(_ d: AppShotDelivery, count: Int) {
        delivery = d; self.count = count
        refresh(NSWorkspace.shared.frontmostApplication)
    }
    func disarm() { delivery = nil; flag.value = false }

    /// nach jedem App-Wechsel
    func refresh(_ app: NSRunningApplication?) {
        guard delivery != nil, NSPasteboard.general.changeCount == count else { disarm(); return }
        guard let app, let id = app.bundleIdentifier, !CodingAgentDelivery.isTerminal(id) else { flag.value = false; return }
        flag.value = ContextCapture.isChromiumBased(FrontApp(pid: app.processIdentifier, bundleID: id, name: app.localizedName, bundleURL: app.bundleURL))
    }

    func take() {
        guard !busy else { return }
        guard let delivery, NSPasteboard.general.changeCount == count, let app = NSWorkspace.shared.frontmostApplication else {
            disarm()
            Paster.sendCommandV()   // die verschluckte Taste nachreichen
            return
        }
        busy = true
        Task { await delivery.pasteByHand(app); busy = false }
    }
}
