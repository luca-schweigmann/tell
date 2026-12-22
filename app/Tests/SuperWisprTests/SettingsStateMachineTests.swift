import AppKit
import SwiftUI
import TellCore
import TellSync
import XCTest
@testable import SuperWispr

@MainActor
final class SettingsStateMachineTests: XCTestCase {
    private enum Action {
        case select(SettingsTab), type(String), find, clear, open, close, prepare(SettingsTab?)
        case scroll(CGFloat), resize(NSSize), drag, sidebar, appearance
        case mic, hotkey, screen, sync, local, incognito, engine, quick, agents
        case newProfile, feedback, sheetFind, dismiss
    }

    // Shuffle paths, not individual steps: even an empty result, a long page and a sheet have successors.
    private func path(seed: UInt64) -> [Action] {
        var value = seed
        func pick(_ count: Int) -> Int {
            value = value &* 6364136223846793005 &+ 1442695040888963407
            return Int(value >> 32) % count
        }
        let tabs = SettingsTab.allCases
        let index = Int(seed) % 6
        let sizes = [SettingsWindowController.minSize, SettingsWindowController.size, NSSize(width: 980, height: 680)]
        let queries = ["zwischenablage", "profil", "sync", "datei", "agent", "pille"]
        let variants: [[Action]] = [
            [.select(.general), .mic, .screen, .quick, .hotkey, .mic],
            [.type("sync"), .sync, .local, .local, .type("Diktate zwischen iPhone und Mac abgleichen"),
             .open, .sheetFind, .dismiss, .sync],
            [.type("agent"), .agents, .clear, .select(.agents), .agents, .incognito],
            [.select(.dictation), .newProfile, .select(.general), .select(.dictation),
             .newProfile, .close, .prepare(nil), .newProfile, .prepare(.dictation),
             .engine, .incognito, .newProfile, .type("Sprache"), .engine, .select(.general),
             .resize(SettingsWindowController.minSize), .type("zwischenablage"), .open, .scroll(0)],
            [.select(.general), .sidebar, .select(.capture), .sidebar, .quick, .screen],
            [.select(.advanced), .feedback, .sheetFind, .dismiss, .find, .type("profil"), .close, .prepare(nil)]
        ]
        // Each nonzero step modulo five visits every tab. Together the cycles cover all 20 edges.
        let scrollStart: Action = seed >= 6 ? .scroll(0) : .select(index.isMultiple(of: 2) ? .dictation : .advanced)
        var blocks: [[Action]] = [
            seed < 4 ? (0...5).map { .select(tabs[($0 * (index + 1)) % 5]) }
                : [.resize(sizes[pick(sizes.count)]), .drag, .resize(sizes[pick(sizes.count)])],
            [.find, .type("unbekannt"), .type(queries[index]), .open,
             seed.isMultiple(of: 2) ? .select(tabs[pick(tabs.count)]) : .prepare(nil)],
            [.resize(sizes[Int(seed) % sizes.count]), .drag, .appearance, .drag],
            [scrollStart, .scroll(1), .scroll(0.5), .scroll(0)],
            [.find, .close, .prepare(seed.isMultiple(of: 2) ? nil : tabs[pick(tabs.count)])],
            variants[index]
        ]
        var result: [Action] = []
        while !blocks.isEmpty { result += blocks.remove(at: pick(blocks.count)) }
        return result
    }

    func testSettingsPaths() throws {
        _ = NSApplication.shared
        var reached = Set<SettingsTarget>()
        for seed in UInt64(0)..<12 {
            let passed = try autoreleasepool {
                let suite = "test.settings.paths.\(UUID().uuidString)"
                let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    try? FileManager.default.removeItem(at: home)
                }
                let settings = Settings(defaults: defaults)
                settings.asrEngine = .cohereNano
                settings.incognitoMode = false
                settings.triggers.t3Quick = TriggerConfig.defaultT3Quick
                settings.t3ScreenshotDefault = true
                let sync = DeviceSync(
                    home: home, folder: .some(nil), relay: .some(nil), device: suite, defaults: defaults,
                    glossary: LocalGlossaryStore(url: home.appendingPathComponent("data/glossary.json")),
                    snippets: SnippetStore(url: home.appendingPathComponent("snippets/snippets.json"), device: suite),
                    settings: settings, scheduleInitialSync: false
                )
                defer { sync.disable() }
                let state = AppState(settings: settings, deviceSync: sync)
                state.persistsSettingsTab = false
                state.settingsTab = .general
                state.micAuthorized = false
                state.accessibility = true
                state.hotkeyActive = true
                state.previewScreenCapture = .allowed
                state.cohereInstalled = true
                state.updater = AppUpdater(previewAvailable: true)
                state.agents = .sample(.open)
                let driver = try Driver(state: state, dark: seed >= 6)
                defer { driver.window.close() }
                let actions = path(seed: seed)
                for (step, action) in actions.enumerated() {
                    do { try driver.step(action) }
                    catch {
                        XCTFail("seed=\(seed) step=\(step) \(action) → \(error)")
                        return false
                    }
                }
                reached.formUnion(driver.reached)
                return true
            }
            if !passed { return }
        }
        XCTAssertEqual(reached, Set(SettingsSearchIndex.entries.map { $0.id.anchor }))
    }

    private final class Sheet: NSWindow {
        weak var owner: NSWindow?
        override var sheetParent: NSWindow? { owner }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    @MainActor
    private final class Driver {
        let state: AppState
        let controller: SettingsWindowController
        let window: NSWindow
        let host: NSHostingController<SettingsRootView>
        var root: SettingsRootView { host.rootView }

        private(set) var reached = Set<SettingsTarget>()
        private var tab = SettingsTab.general
        private var query = ""
        private var presented = false
        private var highlight: SettingsTarget?
        private var creatingProfile = false
        private var feedback = false
        private var syncSheet = false
        private var collapsed = false
        private var dark: Bool
        private var frame: NSRect
        private var previous: Geometry?

        init(state: AppState, dark: Bool) throws {
            self.state = state
            self.dark = dark
            controller = SettingsWindowController(state: state)
            controller.windowFrameAutosaveName = ""
            window = try XCTUnwrap(controller.window)
            host = try XCTUnwrap(window.contentViewController as? NSHostingController<SettingsRootView>)
            host.rootView.measure = true
            host.rootView.highlightDuration = nil
            frame = NSRect(origin: NSPoint(x: 120, y: 80), size: SettingsWindowController.minSize)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setFrame(frame, display: false)
            layout()
            previous = try measure()
        }

        private func layout() {
            for _ in 0..<2 {
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                window.contentView?.superview?.layoutSubtreeIfNeeded()
            }
        }

        private func reset() {
            creatingProfile = false
            query = ""
            highlight = nil
            presented = false
        }

        func step(_ action: Action) throws {
            let search = controller.search
            let settings = state.settings
            let sync = state.deviceSync
            var openedTarget: SettingsTarget?
            var scrollY: CGFloat?
            var checkSplit = true
            switch action {
            case .select(let next):
                tab = next
                reset()
                root.select(next)
            case .type(let text):
                creatingProfile = false
                query = text
                highlight = nil
                search.query = text
            case .clear:
                reset()
                search.clear()
            case .find:
                try check(SettingsWindowController.handleFind("f", in: window), "⌘F")
                presented = true
            case .open:
                guard let hit = root.matches.first else { throw Failure("no match for \(query)") }
                reset()
                tab = hit.id.tab
                highlight = hit.id.anchor
                openedTarget = hit.id.anchor
                syncSheet = hit.id == .dictationSync
                root.open(hit)
            case .close:
                reset()
                try check(!controller.windowShouldClose(window) && !controller.isOpen, "close")
            case .prepare(let next):
                reset()
                tab = next ?? tab
                controller.prepareToShow(tab: next)
            case .drag:
                frame.origin.x += 31
                frame.origin.y += 17
                window.setFrameOrigin(frame.origin)
            case .resize(let size):
                frame.size = size
                window.setFrame(frame, display: false)
                checkSplit = false
            case .sidebar:
                let split = try splitView()
                guard let owner = split.delegate as? NSSplitViewController,
                      let item = owner.splitViewItems.first else { throw Failure("sidebar controller") }
                collapsed.toggle()
                item.isCollapsed = collapsed
                checkSplit = false
            case .scroll(let fraction):
                guard let view = scrollView(), let doc = view.documentView else { throw Failure("scroll view") }
                let y = max(0, doc.bounds.height - view.contentView.bounds.height) * fraction
                view.contentView.scroll(to: NSPoint(x: 0, y: y))
                view.reflectScrolledClipView(view.contentView)
                scrollY = y
            case .appearance:
                dark.toggle()
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            case .mic: state.micAuthorized = state.micAuthorized != true
            case .hotkey: state.hotkeyActive.toggle()
            case .screen: state.previewScreenCapture = state.previewScreenCapture == .allowed ? .missing : .allowed
            case .quick: settings.triggers.t3Quick = settings.triggers.t3Quick == nil ? TriggerConfig.defaultT3Quick : nil
            case .engine: settings.asrEngine = settings.asrEngine == .parakeet ? .cohereNano : .parakeet
            case .incognito: settings.incognitoMode.toggle()
            case .agents: state.agents.setPreviewEnabled(!state.agents.access.enabled)
            case .sync:
                if sync.isEnabled {
                    sync.disable()
                } else {
                    try sync.store.enable(key: .init(rootData: Data(repeating: 1, count: SyncKey.rootBytes)))
                    sync.refreshPairing()
                }
            case .local: try sync.setDeviceOnly(!sync.deviceOnly)
            case .newProfile:
                try check(tab == .dictation && query.isEmpty && window.toolbar?.visibleItems?.contains {
                    $0.itemIdentifier.rawValue == "tell.settings.newProfile" && $0.isEnabled
                } == true, "new profile unavailable")
                root.editing.create()
                creatingProfile = true
            case .feedback:
                feedback = true
                state.feedbackPresented = true
            case .dismiss:
                feedback = false
                syncSheet = false
                state.feedbackPresented = false
                state.deviceSyncPresented = false
            case .sheetFind:
                try check(feedback || syncSheet, "missing sheet")
                let sheet = Sheet()
                sheet.owner = window
                let responder = sheet.firstResponder
                try check(SettingsWindowController.handleFind("f", in: sheet) && sheet.firstResponder === responder, "sheet focus")
            }
            layout()
            if let openedTarget {
                // Allow bounded layout passes to reveal the target.
                for _ in 0..<16 {
                    if let node = host.view.descendants(of: SettingsMark.Node.self).first(where: { $0.landmark == .row(openedTarget) }),
                       let clip = scrollView()?.contentView.rectInWindow, clip.intersects(node.rectInWindow) { break }
                    layout()
                }
            }
            try check(state.settingsTab == tab && search.query == query && search.highlight == highlight &&
                      search.isPresented == presented, "expected \(tab)/\(query)/\(String(describing: highlight))/\(presented), got \(state.settingsTab)/\(search.query)/\(String(describing: search.highlight))/\(search.isPresented)")
            try check((controller.editing.profile != nil) == creatingProfile, "profile editor expected \(creatingProfile)")
            try check(state.feedbackPresented == feedback && state.deviceSyncPresented == syncSheet, "sheet state")
            if let scrollY {
                guard let scroll = scrollView() else { throw Failure("scroll view disappeared") }
                try near("scroll", scroll.contentView.bounds.minY, scrollY)
            }
            let now = try measure(openedTarget: openedTarget)
            if let previous {
                try near("toolbar", now.toolbar, previous.toolbar)
                try near("title y", now.titleY, previous.titleY)
                try near("feedback right", now.feedbackRight, previous.feedbackRight)
                if checkSplit {
                    try near("sidebar", now.sidebar, previous.sidebar)
                    try near("detail x", now.detail.minX, previous.detail.minX)
                    try near("detail width", now.detail.width, previous.detail.width)
                    try near("title x", now.titleX, previous.titleX)
                }
            }
            previous = now
        }

        private struct Geometry {
            let toolbar, titleX, titleY, feedbackRight, sidebar: CGFloat
            let detail: NSRect
        }

        private func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            if !condition { throw Failure(message()) }
        }

        private func near(_ name: String, _ actual: CGFloat, _ expected: CGFloat, _ tolerance: CGFloat = 1) throws {
            try check(abs(actual - expected) <= tolerance, "\(name) \(expected) → \(actual) Δ=\(actual - expected) pt")
        }

        private func splitView() throws -> NSSplitView {
            guard let split = host.view.descendants(of: NSSplitView.self).first else { throw Failure("split") }
            return split
        }

        private func scrollView() -> NSScrollView? {
            host.view.descendants(of: NSScrollView.self).first { $0.bounds.width > frame.width / 2 }
        }

        private func measure(openedTarget: SettingsTarget? = nil) throws -> Geometry {
            try check(window.appearance?.name == (dark ? .darkAqua : .aqua), "appearance")
            let actual = window.frame
            try near("window x", actual.minX, frame.minX, 0.5)
            try near("window y", actual.minY, frame.minY, 0.5)
            try near("window width", actual.width, frame.width, 0.5)
            try near("window height", actual.height, frame.height, 0.5)
            let area = window.contentLayoutRect
            let toolbar = frame.height - area.maxY
            for displayHeight: CGFloat in [560, 800, 1040] {
                let height = min(frame.height, displayHeight)
                let sheet = ProfileEditor.sheetHeight(availableHeight: height)
                try check(sheet >= 420 && sheet <= height - toolbar, "sheet overflow Δ=\(sheet + toolbar - height)")
            }
            let title = query.isEmpty ? tab.title : "Suchergebnisse"
            guard window.title == title,
                  let label = host.view.superview?.descendants(of: NSTextField.self).first(where: {
                      $0.stringValue == title && $0.rectInWindow.minY >= area.maxY
                  }) else { throw Failure("title \(window.title), expected \(title)") }
            let items = window.toolbar?.visibleItems ?? []
            let profile = items.first { $0.itemIdentifier.rawValue == "tell.settings.newProfile" }
            try check((profile != nil) == (query.isEmpty && tab == .dictation), "profile visibility")
            guard let feedback = items.first(where: { $0.label == SettingsRootView.feedbackLabel })?.view else {
                throw Failure("feedback missing")
            }
            for button in [feedback, profile?.view].compactMap({ $0 }) {
                let rect = button.rectInWindow
                try check(!button.isHiddenOrHasHiddenAncestor && !rect.isEmpty && rect.minY >= area.maxY &&
                          rect.maxY <= frame.height && rect.maxX <= frame.width && rect.minX >= label.rectInWindow.maxX,
                          "toolbar clipped \(rect)")
            }
            let split = try splitView()
            guard let side = split.arrangedSubviews.first else { throw Failure("sidebar") }
            try check(split.isSubviewCollapsed(side) == collapsed, "collapsed expected \(collapsed)")
            let nodes = host.view.descendants(of: SettingsMark.Node.self)
            let marks = Set(nodes.compactMap(\.landmark))
            guard let detail = nodes.first(where: { $0.landmark == .detail })?.rectInWindow else {
                throw Failure("detail missing")
            }
            try near("detail top", detail.maxY, area.maxY)
            try near("detail right", detail.maxX, frame.width)
            try near("detail left", detail.minX, collapsed ? 0 : side.frame.maxX)
            let hits = root.matches
            var expected: Set<SettingsLandmark> = [.detail]
            if query.isEmpty {
                for hit in SettingsSearchIndex.entries where hit.id.tab == tab && visible(hit.id) {
                    expected.insert(.row(hit.id.anchor))
                }
            } else {
                let ids = SettingsSearchIndex.search(query).map(\.id).filter(visible)
                try check(hits.map(\.id) == ids, "matches expected \(ids), got \(hits.map(\.id))")
                if ids.isEmpty { expected.insert(.empty) }
                for id in ids { expected.insert(.hit(id)) }
            }
            try check(marks == expected, "missing \(expected.subtracting(marks)), stale \(marks.subtracting(expected))")
            for case .row(let target) in marks { reached.insert(target) }
            if let empty = nodes.first(where: { $0.landmark == .empty }) {
                try check(empty.rectInWindow.maxY <= area.maxY, "empty clipped \(empty.rectInWindow)")
            } else {
                guard let scroll = scrollView() else { throw Failure("no detail scroll") }
                let clip = scroll.contentView.rectInWindow
                try near("toolbar gap", area.maxY - clip.maxY, 20)
                if let highlight = openedTarget {
                    guard let node = nodes.first(where: { $0.landmark == .row(highlight) }) else {
                        throw Failure("missing highlight target \(highlight)")
                    }
                    try check(clip.intersects(node.rectInWindow), "offscreen \(highlight) \(node.rectInWindow) vs \(clip)")
                }
            }
            return Geometry(toolbar: toolbar, titleX: label.rectInWindow.minX, titleY: frame.height - label.rectInWindow.midY,
                            feedbackRight: frame.width - feedback.rectInWindow.minX,
                            sidebar: collapsed ? 0 : side.frame.width, detail: detail)
        }

        private func visible(_ target: SettingsTarget) -> Bool {
            switch target {
            case .permissions:
                return state.micAuthorized == false || !state.hotkeyActive ||
                    (state.previewScreenCapture == .missing && state.settings.triggers.t3Quick != nil)
            case .access, .connect: return state.agents.access.enabled
            case .language, .fillers: return state.settings.asrEngine == .cohereNano
            case .shotTarget: return state.settings.triggers.t3Quick != nil
            case .dictationSync: return state.deviceSync.isEnabled && !state.deviceSync.deviceOnly
            default: return true
            }
        }
    }
}

private extension NSView {
    var rectInWindow: NSRect { convert(bounds, to: nil) }

    func descendants<T: NSView>(of type: T.Type) -> [T] {
        if isHidden { return [] }
        if let view = self as? T { return [view] }
        return subviews.flatMap { $0.descendants(of: type) }
    }
}
