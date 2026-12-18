import UIKit
import XCTest
@testable import Tell

/// Model-based test of the full keyboard's surfaces on the real `FullKeyboardView`: the key
/// plane, the emoji panel and its search, the recording capsule and its 52 pt mini bar, the
/// style menu and the strip. Random action sequences from a fixed XorShift64 seed; after every
/// action and after every extra layout pass the visible surfaces must agree with the model.
/// A failure prints the seed and the full trace, so it replays exactly.
@MainActor
final class FullKeyboardSurfaceMBTTests: XCTestCase {
    static let sequences = 260
    static let stepsPerSequence = 40
    static let baseSeed: UInt64 = 0x5445_4C4C_4B42_4D42 // "TELLKBMB"

    enum Action: String, CaseIterable {
        case openEmoji, beginEmojiSearch, endEmojiSearch, closeEmoji
        case startRecording, firstAudio, collapseMiniBar, expandMiniBar, stopRecording, transcribe
        case openStyleMenu, closeStyleMenu, refreshStrip, changeBounds, layoutIfNeeded
    }

    static let sizes: [CGSize] = [
        CGSize(width: 375, height: 0), CGSize(width: 390, height: 0), CGSize(width: 402, height: 0),
        CGSize(width: 440, height: 0), CGSize(width: 874, height: 300),
    ]

    private struct Harness {
        let model: KeyboardViewModel
        let view: FullKeyboardView
        var clock: TimeInterval = 20_000
        var job = 0
    }

    private func makeHarness() -> Harness {
        let model = KeyboardViewModel()
        model.needsGlobeKey = true
        let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: "Hallo "))
        view.hexPlacementOverride = .stripTrailing
        view.emojiOverride = true
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        let t: TimeInterval = 20_000
        model.configureFixture(snapshot: KeyboardSnapshot(state: .offline, heartbeat: t, expiresAt: t), now: t)
        drainMainQueue()
        return Harness(model: model, view: view)
    }

    /// The view refreshes from the model on the next main-queue turn, as on device.
    private func drainMainQueue() {
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
    }

    private func snapshot(_ state: KeyboardDictationState, _ h: inout Harness) -> KeyboardSnapshot {
        h.clock += 1
        return KeyboardSnapshot(
            state: state, heartbeat: h.clock, expiresAt: h.clock + 60,
            recordingStartedAt: state == .recording ? h.clock - 1 : nil, jobID: "mbt-\(h.job)"
        )
    }

    private func perform(_ action: Action, _ h: inout Harness, rng: inout XorShift64) -> String {
        let view = h.view
        switch action {
        case .openEmoji: view.openEmojiPanel()
        case .beginEmojiSearch: view.beginEmojiSearch()
        case .endEmojiSearch: view.endEmojiSearch()
        case .closeEmoji: view.closeEmojiPanel()
        case .startRecording:
            h.job += 1
            h.model.configureFixture(snapshot: snapshot(.starting, &h), now: h.clock)
            drainMainQueue()
        case .firstAudio:
            h.model.configureFixture(snapshot: snapshot(.recording, &h), now: h.clock)
            drainMainQueue()
        case .transcribe:
            h.model.configureFixture(snapshot: snapshot(.transcribing, &h), now: h.clock)
            drainMainQueue()
        case .stopRecording:
            h.clock += 1
            h.model.configureFixture(snapshot: KeyboardSnapshot(state: .offline, heartbeat: h.clock, expiresAt: h.clock), now: h.clock)
            drainMainQueue()
        case .collapseMiniBar: view.setRecordingCollapsed(true)
        case .expandMiniBar: view.setRecordingCollapsed(false)
        case .openStyleMenu: view.debugShowStyleMenu()
        case .closeStyleMenu: view.dismissStyleMenu()
        case .refreshStrip: view.refreshStrip()
        case .changeBounds:
            let size = rng.pick(Self.sizes)
            let height = size.height > 0 ? size.height : view.preferredHeight
            view.frame = CGRect(x: 0, y: 0, width: size.width, height: height)
            return "changeBounds(\(Int(size.width))×\(Int(height)))"
        case .layoutIfNeeded:
            view.setNeedsLayout()
        }
        return action.rawValue
    }

    /// Every violated invariant of the surfaces as drawn right now.
    static func violations(_ view: FullKeyboardView) -> [String] {
        var broken: [String] = []
        let searching = view.routedTarget.isSearching
        if let panel = view.emojiPanel, !searching {
            if !view.plane.isHidden { broken.append("emoji panel open: plane must be hidden") }
            if !view.stripView.isHidden { broken.append("emoji panel open: strip must be hidden") }
            if !view.hexKey.isHidden { broken.append("emoji panel open: hex key must be hidden") }
            if !view.globeButton.isHidden { broken.append("emoji panel open: globe must be hidden") }
            if panel.isHidden { broken.append("emoji panel open: panel itself must show") }
        }
        if view.emojiPanel != nil, searching, view.plane.isHidden {
            broken.append("emoji search: the keys must show to type the query")
        }
        if view.isRecordingCollapsed, view.showsRecording {
            if !view.plane.isHidden { broken.append("mini bar: plane must be hidden") }
            if view.recordingMiniBar?.isHidden ?? true { broken.append("mini bar: bar must show") }
            if view.emojiPanel != nil { broken.append("mini bar: no emoji panel") }
            if view.debugStyleMenu != nil { broken.append("mini bar: no style menu") }
        }
        if view.emojiPanel == nil, !view.isRecordingCollapsed, view.plane.isHidden {
            broken.append("no panel, not collapsed: the keys must show")
        }
        if let panel = view.emojiPanel, !panel.isHidden, !searching, !view.plane.isHidden {
            broken.append("plane and emoji panel both visible")
        }
        if view.isRecordingCollapsed, !view.showsRecording {
            broken.append("collapsed without a recording")
        }
        if view.showsRecording, view.emojiPanel != nil {
            broken.append("recording with the emoji panel open")
        }
        broken += styleMenuViolations(view)
        return broken
    }

    /// The style menu's geometry (Astra audit, Build 47: „Wörtlich“ was cut through its
    /// letters at the keyboard's bottom edge). The menu and its panel lie inside the keyboard;
    /// every row the panel shows at rest, and its title, lie whole inside the panel's visible
    /// window; a panel that doesn't scroll shows every row.
    static func styleMenuViolations(_ view: FullKeyboardView) -> [String] {
        guard let menu = view.debugStyleMenu else { return [] }
        var broken: [String] = []
        let keyboard = view.bounds.insetBy(dx: -0.5, dy: -0.5)
        if !keyboard.contains(menu.frame) {
            broken.append("style menu \(menu.frame) outside the keyboard \(view.bounds)")
        }
        let panel = menu.convert(menu.debugPanelFrame, to: view)
        if !keyboard.contains(panel) {
            broken.append("style menu panel \(panel) outside the keyboard \(view.bounds)")
        }
        let window = menu.debugVisibleRowArea
        let inside = window.insetBy(dx: -0.5, dy: -0.5)
        for row in menu.debugRows {
            let shown = row.frame.intersection(window)
            guard !shown.isNull, shown.height > 0.5 else {
                if !menu.debugScrolls { broken.append("style menu row „\(row.title)“ hidden without scrolling") }
                continue
            }
            if !inside.contains(row.frame) {
                broken.append("style menu row „\(row.title)“ \(row.frame) cut by the panel \(window)")
            }
            if !inside.contains(row.titleFrame) {
                broken.append("style menu title „\(row.title)“ \(row.titleFrame) cut by the panel \(window)")
            }
        }
        return broken
    }

    // fängt: QWERTZ-Tasten, Strip, Hex-Taste oder Weltkugel zeichnen sich nach einer beliebigen
    // Folge aus Emoji, Suche, Aufnahme, Mini-Bar, Stilmenü, Rotation und Layout durch das Emoji-Panel
    // (Build-46-P0-Klasse) oder die Tastatur bleibt nach dem Schließen verborgen.
    func testRandomSurfaceSequencesKeepEveryInvariantAfterEachStepAndLayout() {
        var actionCounts: [Action: Int] = [:]
        var failures = 0
        for index in 0..<Self.sequences {
            let seed = XorShift64.seed(base: Self.baseSeed, index: index)
            var rng = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "FullKeyboardSurfaceMBT", seed: seed)
            var h = makeHarness()
            sequence: for _ in 0..<Self.stepsPerSequence {
                let action = rng.pick(Action.allCases)
                actionCounts[action, default: 0] += 1
                trace.record(perform(action, &h, rng: &rng))
                // What the next frame draws: UIKit lays out before it renders.
                h.view.layoutIfNeeded()
                if let broken = Self.violations(h.view).first {
                    XCTFail(trace.failure(broken))
                    failures += 1
                    break sequence
                }
                // An extra pass must never bring anything back (layoutSubviews re-showed the plane).
                h.view.setNeedsLayout()
                h.view.layoutIfNeeded()
                if let broken = Self.violations(h.view).first {
                    trace.record("relayout")
                    XCTFail(trace.failure(broken))
                    failures += 1
                    break sequence
                }
            }
            h.view.closeEmojiPanel()
            h.view.dismissStyleMenu()
        }
        // Every action really ran, often enough to meet every other one.
        for action in Action.allCases {
            XCTAssertGreaterThan(actionCounts[action, default: 0], 300, "\(action) too rare")
        }
        print("FullKeyboardSurfaceMBT: \(Self.sequences) sequences × \(Self.stepsPerSequence) steps, \(failures) failing")
    }

    // fängt: Stil-Menü schneidet die letzte Zeile („Wörtlich“) mitten durch die Buchstaben ab oder
    // ragt aus der Tastatur (Astra-Audit P0, Build 47), über jede Hex-Platzierung, jede Breite,
    // jede Tastaturhöhe und 5 bis 8 Zeilen.
    func testStyleMenuShowsEveryRowAndTitleWholeAtEveryKeyboardSize() throws {
        let verbatim = DictationStyle.verbatim.label
        var checked = 0
        for placement in HexKeyPlacement.allCases {
            for size in Self.sizes {
                for variant in 0..<3 {
                    let h = makeHarness()
                    h.view.hexPlacementOverride = placement
                    let height = size.height > 0 ? size.height : h.view.preferredHeight
                    h.view.frame = CGRect(x: 0, y: 0, width: size.width, height: height)
                    h.view.layoutIfNeeded()
                    h.view.debugShowStyleMenu()
                    let menu = try XCTUnwrap(h.view.debugStyleMenu, "menu opens")
                    if variant >= 1 { menu.languageChoices = ["de-DE", "en-US"] }
                    if variant >= 2 {
                        menu.translationTarget = "en"
                        menu.translationTargets = ["en", "fr"]
                    }
                    h.view.layoutIfNeeded()
                    let label = "\(placement) \(Int(size.width))×\(Int(height)) rows \(menu.debugRows.count)"
                    XCTAssertEqual(Self.styleMenuViolations(h.view), [], label)
                    // Rows keep their 44 pt touch target (HIG), never squeezed to fit.
                    for row in menu.debugRows {
                        XCTAssertGreaterThanOrEqual(row.frame.height, 44, "\(label): „\(row.title)“ tall enough")
                    }
                    // On a phone's portrait keyboard the style page shows „Recent dictations“
                    // and every style, „Wörtlich“ included, whole at rest, with padding below.
                    if size.height == 0 {
                        if variant == 0 { XCTAssertFalse(menu.debugScrolls, "\(label): styles fit without scrolling") }
                        let row = try XCTUnwrap(menu.debugRows.first { $0.title == verbatim }, label)
                        let window = menu.debugVisibleRowArea
                        XCTAssertTrue(window.contains(row.frame), "\(label): „\(verbatim)“ row whole")
                        XCTAssertTrue(window.contains(row.titleFrame), "\(label): „\(verbatim)“ title whole")
                        let lastShown = menu.debugRows.filter { $0.frame.intersection(window).height > 0.5 }.map(\.frame.maxY).max() ?? 0
                        XCTAssertGreaterThanOrEqual(menu.debugPanelFrame.maxY - lastShown, 4.5,
                                                    "\(label): padding below the last row")
                    }
                    checked += 1
                    h.view.dismissStyleMenu()
                }
            }
        }
        XCTAssertEqual(checked, HexKeyPlacement.allCases.count * Self.sizes.count * 3)
    }

    // fängt: Emoji-Panel zeigt am rechten Rand nur einen abgeschnittenen Buchstaben der nächsten
    // Kategorie (Astra-Audit P2, Build 47): ein Name zeigt sich erst ab 44 pt im Blick.
    func testEmojiSectionNamesNeverShowAsASliverAtTheRightEdge() throws {
        XCTAssertEqual(EmojiSectionHeader.nameAlpha(visibleWidth: 8, nameWidth: 120), 0)
        XCTAssertEqual(EmojiSectionHeader.nameAlpha(visibleWidth: 43.9, nameWidth: 120), 0)
        XCTAssertEqual(EmojiSectionHeader.nameAlpha(visibleWidth: 200, nameWidth: 120), 1)
        XCTAssertEqual(EmojiSectionHeader.nameAlpha(visibleWidth: 30, nameWidth: 30), 1, "a short name shows once whole")
        XCTAssertEqual(EmojiSectionHeader.nameAlpha(visibleWidth: -20, nameWidth: 120), 0)
        var sawHidden = 0
        var sawShown = 0
        for size in Self.sizes {
            let h = makeHarness()
            let height = size.height > 0 ? size.height : h.view.preferredHeight
            h.view.frame = CGRect(x: 0, y: 0, width: size.width, height: height)
            h.view.layoutIfNeeded()
            h.view.openEmojiPanel()
            h.view.layoutIfNeeded()
            let panel = try XCTUnwrap(h.view.emojiPanel)
            for step in 0..<160 {
                panel.debugScrollGrid(toX: CGFloat(step) * 37)
                for header in panel.debugHeaderNames {
                    if header.alpha > 0.001 {
                        sawShown += 1
                        XCTAssertGreaterThanOrEqual(header.visibleWidth, min(44, header.nameWidth) - 0.5,
                                                    "„\(header.name)“ shows with only \(header.visibleWidth) pt in view")
                    } else if header.visibleWidth > 0 {
                        sawHidden += 1
                    }
                }
            }
            h.view.closeEmojiPanel()
        }
        XCTAssertGreaterThan(sawShown, 0)
        XCTAssertGreaterThan(sawHidden, 0, "a sliver of a name came in at the right edge and stayed hidden")
    }

    // fängt: Roter Aufnahmepunkt der 52-pt-Mini-Bar verschwindet im Dark Mode in der Puls-Talsohle
    // (Astra-Audit P2, Build 47): Deckkraft nie unter 0,55.
    func testMiniBarPulseStaysClearlyRedAtItsLowPoint() throws {
        XCTAssertGreaterThanOrEqual(RecordingMiniBar.pulseOpacity.lowerBound, 0.55)
        XCTAssertEqual(RecordingMiniBar.pulseOpacity.upperBound, 1.0)
        for dark in [false, true] {
            let bar = RecordingMiniBar(loudness: { -30 })
            bar.palette = FullKeyboardPalette(isDark: dark)
            bar.frame = CGRect(x: 0, y: 0, width: 402, height: 52)
            bar.update(phase: .recording)
            bar.layoutIfNeeded()
            if let pulse = bar.debugPulseOpacities {
                XCTAssertGreaterThanOrEqual(min(pulse.from, pulse.to), 0.55, "dark \(dark)")
                XCTAssertEqual(max(pulse.from, pulse.to), 1.0, accuracy: 0.001)
            }
            bar.tearDown()
        }
    }

    // fängt: Aufnahme-Start bei offenem Emoji-Panel lässt Panel oder Suche stehen, oder die Mini-Bar
    // bleibt nach dem Stopp eingeklappt und die Tasten kommen nicht zurück.
    func testRecordingOverEmojiSearchAndCollapsedStopRestoreTheKeys() {
        var h = makeHarness()
        var rng = XorShift64(seed: 1)
        for action: Action in [.openEmoji, .beginEmojiSearch, .startRecording, .firstAudio, .collapseMiniBar,
                               .changeBounds, .layoutIfNeeded, .stopRecording] {
            _ = perform(action, &h, rng: &rng)
            h.view.layoutIfNeeded()
            XCTAssertEqual(Self.violations(h.view), [], "after \(action)")
        }
        XCTAssertNil(h.view.emojiPanel)
        XCTAssertFalse(h.view.isRecordingCollapsed)
        XCTAssertFalse(h.view.plane.isHidden)
        XCTAssertFalse(h.view.routedTarget.isSearching)
    }
}
