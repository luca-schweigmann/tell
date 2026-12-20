import AppKit
import XCTest
@testable import SuperWispr

/// Zwischenablage nur im Speicher: gleiche Zähler und Markierungen, aber unabhängig vom Ablage-Dienst des Macs.
/// Der kann minutenlang auf ein anderes Gerät warten (Universal Clipboard) und hielte sonst jeden Testlauf an.
final class MemoryClipboard: Clipboard {
    let name = NSPasteboard.Name("tell.memory.\(UUID().uuidString)")
    private(set) var changeCount = 1
    private(set) var pasteboardItems: [NSPasteboardItem]? = []
    private(set) var hostOnly = false
    var types: [NSPasteboard.PasteboardType]? {
        Array(Set(pasteboardItems?.flatMap(\.types) ?? []))
    }

    func clearContents() -> Int { prepareForNewContents(with: []) }
    func prepareForNewContents(with options: NSPasteboard.ContentsOptions) -> Int {
        hostOnly = options.contains(.currentHostOnly)
        pasteboardItems = []
        changeCount += 1
        return changeCount
    }
    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool {
        pasteboardItems = objects.compactMap { $0 as? NSPasteboardItem }
        return true
    }
    var text: String? { pasteboardItems?.first?.string(forType: .string) }
    /// Eine Verlaufs-App wie Raycast speichert Verborgenes und Temporäres nicht
    @MainActor var hidden: Bool {
        !Set(pasteboardItems?.flatMap(\.types) ?? []).isDisjoint(with: [Paster.concealedType, Paster.transientType])
    }
}

/// „Diktat in Zwischenablage behalten“ von den Einstellungen bis zum Inhalt der Ablage, durch die echte Pipeline.
/// Eigene Ablage und eigenes Feld: keine Tasten, keine fremde App, nie die Zwischenablage des Nutzers.
@MainActor
final class ClipboardPathTests: XCTestCase {
    /// Ein Ziel mit Textfeld. Nativ liest ⌘V sofort, Electron erst später.
    @MainActor final class Desk {
        enum Target: CaseIterable { case native, electron }
        let board = MemoryClipboard()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-clip-\(UUID().uuidString)", isDirectory: true)
        let suite = "test.clip.\(UUID().uuidString)"
        let rescues = RescueBuffer()
        var target = Target.native
        var field = ""
        /// Das Feld bestätigt den Text nicht (hängende App)
        var silent = false
        /// Was eine Verlaufs-App wie Raycast speichert: alles ohne Verborgen- oder Temporär-Markierung
        var recorded: [String] = []
        var methods: [Paster.InsertMethod] = []
        private var seen = 0

        init() {
            let frameworks = dir.appendingPathComponent("Chat.app/Contents/Frameworks/Electron Framework.framework")
            try? FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
            Paster.write("vorher kopiert", to: board, transient: false)
            seen = board.changeCount
            Paster.testSystem = Paster.System(
                board: board, trusted: { true },
                direct: { [unowned self] text, app in
                    guard !Paster.directAXUnsupported(app) else { return nil }
                    let probe = self.probe(text)
                    return await Paster.attemptDirect(probe: probe) { if !self.silent { self.field += text }; return true }
                },
                probe: { [unowned self] text, app in Paster.directAXUnsupported(app) ? nil : self.probe(text) },
                commandV: { [unowned self] in
                    let wait = self.target == .electron ? 120 : 3
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(wait))
                        if !self.silent { self.field += self.board.text ?? "" }
                    }
                })
        }

        private func probe(_ text: String) -> DeliveryProbe {
            DeliveryProbe(before: field, range: CFRange(location: field.utf16.count, length: 0), text: text) { [unowned self] in self.field }
        }

        var app: FrontApp {
            target == .native
                ? FrontApp(pid: 0, bundleID: "com.apple.Notes", name: "Notizen", bundleURL: nil)
                : FrontApp(pid: 0, bundleID: "com.t3tools.t3code", name: "T3 Code", bundleURL: dir.appendingPathComponent("Chat.app"))
        }

        /// `legacy`: „Direkt einfügen“ war in 5.9.0 an (Schalter gibt es nicht mehr)
        func settings(legacy: Bool = false) -> Settings {
            let d = UserDefaults(suiteName: suite)!
            if legacy { d.set(true, forKey: "directAXInsert") }
            return Settings(defaults: d)
        }

        func watch() {
            guard board.changeCount != seen else { return }
            seen = board.changeCount
            guard !hidden, let text = board.text else { return }
            recorded.append(text)
        }

        /// Ein Diktat wie in der App: Die Einstellungen gelten im Moment der Übergabe.
        @discardableResult
        func dictate(_ text: String, _ settings: Settings, deviceOnly: Bool = false, incognito: Bool = false, secure: Bool = false,
                     excluded: Bool = false, leftFor other: String? = nil, settle: Int = 700) async -> DictationOutcome {
            var delivery = DictationDelivery(settings, deviceOnly: deviceOnly)
            delivery.front = { [unowned self] in self.app }
            var p = DictationPipeline(local: PipelineContracts.text(text), paste: { _ in .pasted }, sendReturn: {})
            delivery.wire(&p, rescues: rescues)
            p.speechGate = false
            p.frontApp = { [unowned self] in other ?? self.app.bundleID }
            p.secureNow = { secure }
            p.excludedApps = excluded ? [app.bundleID!] : []
            let req = DictationRequest(mode: .default, app: app.bundleID, ctx: DictationContext(bundleID: app.bundleID), terms: [], rawMode: true,
                                       rewrite: false, boostTerms: [], sendEnter: false, incognito: incognito, appAtKeyUp: app.bundleID)
            let out = await p.run(samples: [Int16](repeating: 0, count: 16_000), req)
            if let m = Paster.lastInsertMethod { methods.append(m) }
            for _ in 0..<max(1, settle / 20) { watch(); try? await Task.sleep(for: .milliseconds(20)) }
            watch()
            return out
        }

        var content: String? { board.text }
        var hidden: Bool { board.hidden }

        deinit {
            try? FileManager.default.removeItem(at: dir)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    override func tearDown() async throws { Paster.testSystem = nil }

    func testSwitchDecidesAloneWhetherTheDictationStays() async {
        let long = (1...400).map { "Satz \($0) mit etwas Text." }.joined(separator: " ")
        for target in Desk.Target.allCases {
            for direct in [false, true] {
                for silent in [false, true] {
                    for text in ["Kurzer Satz.", long] where !(silent && text == long) {
                        let name = "\(target), Altwert direkt \(direct), Feld stumm \(silent), \(text.count) Zeichen"
                        let d = Desk(); d.target = target; d.silent = silent
                        let s = d.settings(legacy: direct)
                        XCTAssertTrue(s.keepInClipboard, name)
                        await d.dictate(text, s)
                        XCTAssertEqual(d.content, text, name)
                        XCTAssertFalse(d.hidden, name)
                        XCTAssertEqual(d.recorded, [text], "Verlaufs-App, genau ein Eintrag: \(name)")
                        if !silent { XCTAssertEqual(d.field, text, name) }

                        let off = Desk(); off.target = target; off.silent = silent
                        let t = off.settings(legacy: direct)
                        t.keepInClipboard = false
                        await off.dictate(text, t)
                        XCTAssertEqual(off.content, "vorher kopiert", "aus: \(name)")
                        XCTAssertFalse(off.recorded.contains(text), "aus: \(name)")
                        if !silent { XCTAssertEqual(off.field, text, "aus: \(name)") }
                    }
                }
            }
        }
    }

    func testSwitchWorksWhileRunningAndAfterRestart() async {
        for target in Desk.Target.allCases {
            let d = Desk(); d.target = target
            var s = d.settings(legacy: true)
            s.keepInClipboard = false
            await d.dictate("Erstens.", s)
            XCTAssertEqual(d.content, "vorher kopiert")
            s.keepInClipboard = true
            await d.dictate("Zweitens.", s, settle: 0)   // gleich weiterdiktieren
            await d.dictate("Drittens.", s)
            XCTAssertEqual(d.content, "Drittens.")
            XCTAssertTrue(d.recorded.contains("Zweitens."), "\(d.recorded)")
            s = d.settings()
            XCTAssertTrue(s.keepInClipboard, "steht nach Neustart noch")
            s.keepInClipboard = false
            s = d.settings()
            await d.dictate("Viertens.", s)
            XCTAssertEqual(d.content, "Drittens.", "nach Neustart aus: das vorher Kopierte kommt zurück")
            XCTAssertFalse(d.recorded.contains("Viertens."))
        }
    }

    /// Nicht eingefügt heißt erst recht: Der Text muss greifbar sein.
    func testRescuedAndDeviceOnlyDictationsStayToo() async {
        for direct in [false, true] {
            let d = Desk(), s = d.settings(legacy: direct); s.keepInClipboard = true
            let out = await d.dictate("App gewechselt.", s, leftFor: "com.apple.mail")
            XCTAssertEqual(out.kind, .rescued(.appSwitched))
            XCTAssertEqual(d.recorded, ["App gewechselt."], "Rettung")
            XCTAssertEqual(d.rescues.current()?.text, "App gewechselt.")
            for target in Desk.Target.allCases {
                let only = Desk(); only.target = target
                let t = only.settings(legacy: direct); t.keepInClipboard = true
                await only.dictate("Nur hier.", t, deviceOnly: true)
                XCTAssertEqual(only.recorded, ["Nur hier."], "Nur auf diesem Gerät, \(target)")
                XCTAssertEqual(only.field, "Nur hier.")
                XCTAssertTrue(only.board.hostOnly, "nie über Universal Clipboard")
            }
        }
    }

    /// „Kopieren“ im Tell-Menü und auf der Pille: normale Kopie, nur Privates bleibt verborgen.
    func testCopyingARescuedDictationReachesTheHistoryUnlessPrivate() async {
        for isPrivate in [false, true] {
            let d = Desk(), s = d.settings()
            s.keepInClipboard = false
            await d.dictate("Gerettet.", s, incognito: isPrivate, leftFor: "com.apple.mail", settle: 0)
            XCTAssertEqual(d.content, "vorher kopiert")
            guard let id = d.rescues.current()?.id else { return XCTFail("nicht gerettet") }
            XCTAssertEqual(d.rescues.copySaved(id: id, copy: DictationDelivery(s).copy), .copied(isPrivate: isPrivate))
            d.watch()
            XCTAssertEqual(d.content, "Gerettet.")
            XCTAssertEqual(d.recorded, isPrivate ? [] : ["Gerettet."])
            XCTAssertEqual(d.board.hostOnly, isPrivate)
        }
    }

    func testClipboardDefaultsToOnAndKeepsStoredPreference() {
        let suite = "test.clip-default.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let fresh = Settings(defaults: d)
        XCTAssertTrue(fresh.keepInClipboard)
        d.set(true, forKey: "keepInClipboard")
        XCTAssertTrue(Settings(defaults: d).keepInClipboard, "gespeichertes Alt-ja bleibt ja")
        d.set(false, forKey: "keepInClipboard")
        XCTAssertFalse(Settings(defaults: d).keepInClipboard, "gespeichertes Alt-nein bleibt nein")
    }

    func testPrivateDictationsNeverStay() async {
        for target in Desk.Target.allCases {
            for (name, incognito, secure, excluded) in [("Inkognito", true, false, false), ("Passwortfeld", false, true, false), ("ausgeschlossen", false, false, true)] {
                let d = Desk(); d.target = target
                let s = d.settings()
                XCTAssertTrue(s.keepInClipboard)
                await d.dictate("Geheim.", s, incognito: incognito, secure: secure, excluded: excluded)
                XCTAssertEqual(d.content, "vorher kopiert", "\(name) \(target)")
                XCTAssertFalse(d.recorded.contains("Geheim."), "\(name) \(target)")
            }
        }
    }
    /// Universal Clipboard: ein Remote-Schnappschuss wird nicht als lokaler Inhalt zurückgespielt, und eine gerade
    /// eingetroffene Remote-Kopie wird nicht überschrieben.
    func testRemoteClipboardIsNeitherReplayedNorOverwritten() {
        let board = MemoryClipboard()
        let item = NSPasteboardItem()
        item.setData(Data(), forType: PasteboardSnapshot.remoteType)
        item.setString("vom iPhone", forType: .string)
        board.clearContents()
        board.writeObjects([item])
        let remote = PasteboardSnapshot(board)
        XCTAssertTrue(remote.isRemote)
        XCTAssertTrue(remote.items.isEmpty)

        // Unser Diktat liegt lokal; der Remote-Schnappschuss darf nicht als lokaler Inhalt zurückkommen.
        Paster.write("Diktat", to: board, transient: true)
        let before = board.changeCount
        remote.restore(to: board)
        XCTAssertEqual(board.text, "Diktat")
        XCTAssertEqual(board.changeCount, before)
        XCTAssertTrue(PasteboardSnapshot.isRemoteClipboard(board) == false)

        // Eine fremde Remote-Kopie, die während des Restore-Fensters ankommt, bleibt unangetastet.
        let local = PasteboardSnapshot()
        board.clearContents()
        board.writeObjects([item])
        let remoteCount = board.changeCount
        local.restore(to: board)
        XCTAssertEqual(board.changeCount, remoteCount)
        XCTAssertEqual(board.text, "vom iPhone")
        XCTAssertTrue(PasteboardSnapshot.isRemoteClipboard(board))
    }

    /// Ein Remote-Schnappschuss lässt sich nicht zurücklegen; der private Diktat-Text darf nach der Übergabe
    /// trotzdem nicht in der Zwischenablage liegen bleiben. Eine inzwischen fremde Kopie bleibt unangetastet.
    func testRemoteClipboardClearsPrivatePasteAndKeepsForeignCopy() async {
        func remoteBoard() -> MemoryClipboard {
            let board = MemoryClipboard()
            let item = NSPasteboardItem()
            item.setData(Data(), forType: PasteboardSnapshot.remoteType)
            item.setString("vom iPhone", forType: .string)
            board.clearContents()
            board.writeObjects([item])
            return board
        }
        // 1) Vollständiger Übergabe-Pfad: Remote-Zwischenablage, privates Diktat, transient eingefügt.
        let board = remoteBoard()
        var pasted: [String] = []
        Paster.testSystem = Paster.System(
            board: board, trusted: { true }, direct: { _, _ in nil }, probe: { _, _ in nil },
            commandV: { pasted.append(board.text ?? "") })
        let result = await Paster.paste("Geheim.", restoreDelayMs: 0, pasteEnabled: true, keepInClipboard: false,
                                        incognito: true, hostOnly: true, verify: false, app: nil)
        XCTAssertEqual(result, .pasted)
        XCTAssertEqual(pasted, ["Geheim."])
        for _ in 0..<100 where board.text != nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(board.text, "privates Diktat bleibt nicht in der Zwischenablage")
        XCTAssertFalse(board.hidden)
        XCTAssertFalse(PasteboardSnapshot.isRemoteClipboard(board))

        // 2) Fremde Kopie während des Restore-Fensters wird nie durch unser Leeren überschrieben.
        let second = remoteBoard()
        let remote = PasteboardSnapshot(second)
        XCTAssertTrue(remote.isRemote)
        let ours = Paster.write("Geheim.", to: second, transient: true, concealed: true, hostOnly: true)
        XCTAssertGreaterThanOrEqual(ours, 0)
        let restore = Paster.scheduleRestore(remote, to: second, ours: ours, delayMs: 80)
        second.clearContents()
        let foreign = NSPasteboardItem()
        foreign.setString("neu kopiert", forType: .string)
        second.writeObjects([foreign])
        let restored = await restore.value
        XCTAssertFalse(restored)
        XCTAssertEqual(second.text, "neu kopiert")
    }

    func testPrivateAppShotOverridesKeepAndMarksEveryAttachment() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = ["bild.png", "kontext.md"].map { folder.appendingPathComponent($0) }
        for (incognito, keep, expected) in [(false, true, AppShotDelivery.ClipboardPolicy.keep),
                                           (false, false, .restore), (true, true, .privateShot), (true, false, .privateShot)] {
            let board = MemoryClipboard()
            var pipeline = DictationPipeline(local: PipelineContracts.text("Kommentar"), paste: { _ in .notDelivered }, sendReturn: {})
            pipeline.speechGate = false
            AppShotDelivery.wire(&pipeline, keepInClipboard: keep) { text, policy in
                XCTAssertEqual(policy, expected)
                let delivery = AppShotDelivery(.init(message: text), files: Task { .init(urls: files) },
                                               board: board, clipboardPolicy: policy)
                for urls in [[], files] {
                    XCTAssertGreaterThanOrEqual(delivery.writeAll(urls), 0)
                    XCTAssertEqual(board.hostOnly, incognito)
                    XCTAssertEqual(board.text, text)
                    let items = board.pasteboardItems ?? []
                    XCTAssertEqual(items.count, max(1, urls.count))
                    XCTAssertEqual(items.compactMap { $0.string(forType: .fileURL) }, urls.map(\.absoluteString))
                    for item in items {
                        XCTAssertEqual(item.types.contains(Paster.transientType), incognito)
                        XCTAssertEqual(item.types.contains(Paster.concealedType), incognito)
                    }
                }
                return .pasted
            }
            let request = DictationRequest(mode: .chat, app: nil, ctx: .init(), terms: [], rawMode: true,
                                           rewrite: false, boostTerms: [], sendEnter: false, incognito: incognito)
            let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), request)
            XCTAssertEqual(out.privacy != nil, incognito)
            XCTAssertEqual(out.kind, .pasted(.pasted))
            XCTAssertEqual(board.text, "Kommentar")
        }
    }

    /// Bild und App-Shot bleiben auf diesem Mac (kein Universal Clipboard), auch der reine Text-Rückfall.
    func testImageAndAppShotWritesStayOnThisMac() {
        let board = MemoryClipboard()
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        XCTAssertGreaterThanOrEqual(Paster.writeImage(png, to: board, transient: true), 0)
        XCTAssertTrue(board.hostOnly)
        XCTAssertGreaterThanOrEqual(Paster.writeImage(png, to: board, transient: false), 0)
        XCTAssertTrue(board.hostOnly)
        XCTAssertGreaterThanOrEqual(Paster.writeAppShot(text: "Hallo", pngData: png, to: board), 0)
        XCTAssertTrue(board.hostOnly)
        XCTAssertGreaterThanOrEqual(Paster.writeAppShot(text: "Nur Text", pngData: nil, to: board), 0)
        XCTAssertTrue(board.hostOnly)
        XCTAssertEqual(board.text, "Nur Text")
    }
}
