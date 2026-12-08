import CoreGraphics
import XCTest
@testable import Tell

final class KeyboardLayoutTests: XCTestCase {
    private let portraitWidths: [CGFloat] = [320, 375, 393, 402, 430, 440]
    private let layers: [KeyboardLayer] = [.letters, .numbers, .symbols]
    private let fields: [KeyboardFieldKind] = [.text, .url, .email, .webSearch]
    /// Every layout here is Apple's iOS 27 keyboard, read on 27.0 and 27.2 simulators, while CI's
    /// newest simulator runtime is iOS 26.5. Pin the version the expectations describe
    /// (`KeyboardLanguage.systemMajorVersion` exists for this; the before-27 Ukrainian test sets
    /// 26 itself) so the suite does not depend on the runner's runtime.
    private var runningSystemMajorVersion = 0

    override func setUp() {
        super.setUp()
        runningSystemMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
    }

    override func tearDown() {
        KeyboardLanguage.systemMajorVersion = runningSystemMajorVersion
        super.tearDown()
    }

    private func everyPortraitLayout() -> [KeyboardLayout] {
        var layouts: [KeyboardLayout] = []
        for width in portraitWidths {
            for layer in layers {
                for field in fields {
                    for globe in [false, true] {
                        layouts.append(KeyboardLayout(width: width, layer: layer, field: field, showsGlobe: globe))
                    }
                }
            }
            // Only the letters differ between languages.
            for language in KeyboardLanguage.allCases where language != .english {
                for globe in [false, true] {
                    layouts.append(KeyboardLayout(width: width, showsGlobe: globe, language: language))
                }
                layouts.append(KeyboardLayout(width: width, field: .email, language: language))
            }
            // Every other arrangement a language offers (Settings › Keyboard › Languages › Layout).
            for language in KeyboardLanguage.allCases {
                for letters in language.letterLayouts.dropFirst() {
                    for globe in [false, true] {
                        layouts.append(KeyboardLayout(width: width, showsGlobe: globe, language: language, letters: letters))
                    }
                }
            }
        }
        return layouts
    }

    func testPortraitHeightFollowsApplesKeyPlaneAndLandscapeIs190Points() {
        for width in portraitWidths {
            XCTAssertEqual(KeyboardLayout(width: width).totalHeight, 247, "width \(width)")
        }
        // Tell's 40 pt bar and 6 pt to row 1, then 4 rows: 42 pt on a 53 pt pitch, Apple's 43 on 54
        // less the 4 pt below the view shared out (17, 17 Pro), 42 pt on 54 pt and 4 pt under (SE), 45 pt on 56 pt and 7 pt under
        // (Air, Pro Max). Each is Apple's keyboard's height above iOS's globe band.
        XCTAssertEqual(KeyboardLayout.height(for: .portrait), 247)
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, phoneSize: .homeButton), 254)
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, phoneSize: .large), 266)
        XCTAssertEqual(KeyboardLayout.height(for: .landscape), 200)
        XCTAssertEqual(KeyboardPhoneSize.current(screenSize: CGSize(width: 375, height: 667)), .homeButton)
        XCTAssertEqual(KeyboardPhoneSize.current(screenSize: CGSize(width: 402, height: 874)), .regular)
        XCTAssertEqual(KeyboardPhoneSize.current(screenSize: CGSize(width: 390, height: 844)), .regular)
        XCTAssertEqual(KeyboardPhoneSize.current(screenSize: CGSize(width: 420, height: 912)), .large)
        XCTAssertEqual(KeyboardPhoneSize.current(screenSize: CGSize(width: 956, height: 440)), .large)
    }

    /// Where iOS gives the keyboard a shorter view than it asked for (Spotlight, iOS 27.3), the
    /// compact 30 pt bar stays whole and the rows fit the rest; at full height nothing moves.
    func testRowsFitAViewShorterThanAskedFor() {
        for size in [KeyboardPhoneSize.regular, .large, .homeButton] {
            let full = KeyboardLayout(width: 375, showsEmoji: true, phoneSize: size)
            XCTAssertEqual(KeyboardLayout(width: 375, showsEmoji: true, phoneSize: size, availableHeight: full.totalHeight), full)
            XCTAssertEqual(KeyboardLayout(width: 375, showsEmoji: true, phoneSize: size, availableHeight: 0), full)
            let height = full.totalHeight - 20
            let short = KeyboardLayout(width: 375, showsEmoji: true, phoneSize: size, availableHeight: height)
            XCTAssertEqual(short.totalHeight, height, accuracy: 0.01, "\(size)")
            XCTAssertEqual(short.stripFrame.height, full.stripFrame.height)
            XCTAssertEqual(short.key(.character("q"))?.frame.minY, full.key(.character("q"))?.frame.minY)
            XCTAssertEqual(short.keys.count, full.keys.count)
            for key in short.keys where key.row >= 0 {
                XCTAssertLessThanOrEqual(key.frame.maxY, height + 0.01, "\(size) \(key.label)")
                XCTAssertLessThanOrEqual(key.hitFrame.maxY, height + 0.01, "\(size) \(key.label)")
                XCTAssertGreaterThan(key.frame.height, 30, "\(size) \(key.label)")
            }
            let space = short.key(.space)
            XCTAssertEqual(space?.hitFrame.maxY ?? 0, height, accuracy: 0.01)
        }
    }

    /// The strip is Tell's compact bar on every iPhone: 40 pt, then 6 pt to row 1
    /// (46 pt down), upright and turned alike. Its pills are 26 pt, on the words' line.
    func testStripIsPinnedInEveryOrientation() {
        for orientation in [KeyboardOrientation.portrait, .landscape] {
            let m = KeyboardMetrics.for(orientation)
            XCTAssertEqual(m.stripTop, 0, "\(orientation)")
            XCTAssertEqual(m.stripHeight, 40, "\(orientation)")
            XCTAssertEqual(m.stripArea, 46, "\(orientation)")
            XCTAssertEqual(m.stripPillHeight, 26, "\(orientation)")
        }
        for layout in everyPortraitLayout() + landscapeLayouts() {
            XCTAssertEqual(layout.stripFrame.height, layout.metrics.stripHeight, describe(layout))
            XCTAssertTrue([40, 38, 42, 44].contains(layout.stripFrame.height), describe(layout))
            let rowOneTop = layout.keys.filter { $0.row == 0 }.map(\.frame.minY).min()
            XCTAssertEqual(rowOneTop ?? -1, layout.metrics.stripArea, accuracy: 0.001, describe(layout))
        }
    }

    /// On an iPhone the strip is Tell's compact bar (upright and turned): its top is the
    /// keyboard's top edge, the words are on a line 25 pt down (as Apple's under its panel edge)
    /// and 15 pt above the bar's bottom, the bubble behind a pending word is a 26 pt capsule
    /// 12 pt under the top edge, clear of iOS 26's rounded corners, and the pills share it.
    func testPhoneStripKeepsItsContentOffTheTopEdgeAndOnApplesLine() {
        for (size, orientation) in [(KeyboardPhoneSize.regular, KeyboardOrientation.portrait), (.homeButton, .portrait), (.large, .portrait), (.regular, .landscape)] {
            let m = KeyboardMetrics.for(orientation, phoneSize: size)
            XCTAssertTrue(m.appleBar, "\(size)")
            XCTAssertEqual(m.stripHeight, KeyboardMetrics.appleBarHeight, "\(size)")
            XCTAssertEqual(m.stripArea - m.stripTextCenter, 21, "\(size): the words' line above row 1")
            XCTAssertEqual(m.stripTextCenter, 25, "\(size): the words' line below the top edge")
            XCTAssertEqual(m.stripChipHeight, 26, "\(size)")
            XCTAssertEqual(m.stripTextCenter - m.stripChipHeight / 2, 12, "\(size): above the bubble")
            XCTAssertEqual(m.stripInset, 12, "\(size): above a pill")
            XCTAssertEqual(m.stripInset + m.stripPillHeight / 2, m.stripTextCenter, "\(size): pills on the line")
            XCTAssertLessThanOrEqual(m.stripInset + m.stripPillHeight, m.stripHeight, "\(size): pills inside the strip")
            let band = m.stripLineBand
            XCTAssertEqual(band.top + band.height / 2, m.stripTextCenter, "\(size)")
            XCTAssertGreaterThanOrEqual(band.top, 0, "\(size)")
            XCTAssertLessThanOrEqual(band.top + band.height, m.stripHeight, "\(size)")
        }
        let layout = KeyboardLayout(width: 402)
        let hex = layout.key(.hex)!
        XCTAssertEqual(hex.frame.minY, 12, accuracy: 0.001, "the 26 pt mark on the words' line")
        XCTAssertEqual(hex.hitFrame.minY, 0, accuracy: 0.001, "the room above the mark still presses the key")
        // Where the words centre in the strip, the band is the whole strip and nothing moved.
        for m in [KeyboardMetrics.landscape] {
            XCTAssertEqual(m.stripTextCenter, m.stripHeight / 2)
            XCTAssertEqual(m.stripLineBand.top, 0)
            XCTAssertEqual(m.stripLineBand.height, m.stripHeight)
            XCTAssertEqual(m.stripInset, (m.stripHeight - m.stripPillHeight) / 2)
        }
    }

    /// Apple's keys beside Hex's in the same field (iOS 27.2 simulators), every edge within a
    /// device pixel: the numbers below are Apple's, read off screenshots.
    func testPortraitMetricsMatchApple() {
        let proMax = KeyboardLayout(width: 440, phoneSize: .large)
        XCTAssertEqual(proMax.letterWidth, (440 - 13 - 54) / 10, accuracy: 0.001)
        let q = proMax.key(.character("q"))!
        XCTAssertEqual(q.frame.minX, 6.5, accuracy: 0.001)
        XCTAssertEqual(q.frame.minY, 46, accuracy: 0.001)
        XCTAssertEqual(q.frame.height, 45)
        XCTAssertEqual(proMax.key(.character("a"))!.frame.minY - q.frame.minY, 56, accuracy: 0.001)
        XCTAssertEqual(proMax.totalHeight - proMax.key(.space)!.frame.maxY, 7, accuracy: 0.001)
        // Shift 6.67 to 56.67 pt and delete 383.33 to 433.67 pt on Apple's Pro Max.
        XCTAssertEqual(proMax.key(.shift)!.frame.maxX, 56.67, accuracy: 0.34)
        XCTAssertEqual(proMax.key(.delete)!.frame.minX, 383.33, accuracy: 0.34)

        // The 17 Pro: Apple's 43 pt keys on a 54 pt pitch end 4 pt below a third-party keyboard's
        // view, so the 4 pt come out of the four rows alike: 42 pt keys with Apple's 11 pt gaps,
        // row 4 ending on the view's bottom edge and as tall as the others; shift to 52, delete from 350.
        let pro = KeyboardLayout(width: 402)
        let proQ = pro.key(.character("q"))!
        XCTAssertEqual(proQ.frame.height, 42)
        XCTAssertEqual(pro.key(.character("a"))!.frame.minY - proQ.frame.minY, 53, accuracy: 0.001)
        XCTAssertEqual(pro.key(.space)!.frame.minY - proQ.frame.minY, 3 * 53, accuracy: 0.001)
        XCTAssertEqual(pro.key(.space)!.frame.height, 42)
        XCTAssertEqual(pro.key(.space)!.hitFrame.maxY, pro.totalHeight, accuracy: 0.001, "taps reach the view's bottom edge")
        let v = pro.key(.character("v"))!
        XCTAssertEqual(pro.key(.space)!.gapHitFrame?.minY ?? 0, v.frame.maxY, accuracy: 0.001, "the gap over the space bar is the space bar's")
        XCTAssertEqual(v.hitFrame.maxY, v.frame.maxY, accuracy: 0.001)
        XCTAssertEqual(pro.key(.space)!.frame.maxY, pro.totalHeight, accuracy: 0.001)
        XCTAssertEqual(pro.key(.shift)!.frame.maxX, 52, accuracy: 0.34)
        XCTAssertEqual(pro.key(.delete)!.frame.minX, 350, accuracy: 0.34)

        // The SE: 6.5 pt in from each side, 42 pt keys on a 54 pt pitch, 4 pt under row 4.
        let se = KeyboardLayout(width: 375, showsGlobe: true, phoneSize: .homeButton)
        XCTAssertEqual(se.key(.character("q"))!.frame.minX, 6.5, accuracy: 0.001)
        XCTAssertEqual(se.key(.character("p"))!.frame.maxX, 368.5, accuracy: 0.001)
        XCTAssertEqual(se.key(.character("q"))!.frame.height, 42)
        XCTAssertEqual(se.totalHeight - se.key(.space)!.frame.maxY, 4, accuracy: 0.001)
        XCTAssertEqual(se.key(.shift)!.frame.maxX, 48.5, accuracy: 0.26)
    }

    /// Apple's emoji key (iPhone 17 Pro, mapped by tapping): its keycap runs 56 to 99.3 pt, but
    /// only 62 to 94 pt types it, from 7.5 pt below its top; 54 to 62 and 94 to 102 type
    /// nothing, so a tap meant for 123 or space that lands near it doesn't switch keyboards.
    func testEmojiKeyTakesOnlyTheMiddleOfItsKeycapAsApplesDoes() {
        let layout = KeyboardLayout(width: 402, showsEmoji: true)
        let emoji = layout.key(.emoji)!
        XCTAssertEqual(emoji.frame.minX, 56, accuracy: 0.34)
        XCTAssertEqual(emoji.frame.maxX, 99.33, accuracy: 0.34)
        XCTAssertEqual(emoji.hitFrame.minX, emoji.frame.minX + 6, accuracy: 0.001)
        XCTAssertEqual(emoji.hitFrame.maxX, emoji.frame.maxX - 6, accuracy: 0.001)
        XCTAssertEqual(emoji.hitFrame.minY, emoji.frame.minY + 7.5, accuracy: 0.001)
        let y = emoji.frame.midY + 5
        XCTAssertEqual(layout.hitTest(CGPoint(x: emoji.frame.midX, y: y))?.kind, .emoji)
        XCTAssertNil(layout.hitTest(CGPoint(x: emoji.frame.minX + 3, y: y)), "the emoji key's left margin types nothing")
        XCTAssertNil(layout.hitTest(CGPoint(x: emoji.frame.maxX - 3, y: y)), "nor its right margin")
        XCTAssertNil(layout.hitTest(CGPoint(x: emoji.frame.midX, y: emoji.frame.minY + 3)), "nor its top")
        XCTAssertEqual(layout.hitTest(CGPoint(x: emoji.frame.minX - 4, y: y))?.kind, .layerSwitch(.numbers))
        XCTAssertEqual(layout.hitTest(CGPoint(x: emoji.frame.maxX + 4, y: y))?.kind, .space)
    }

    /// The 9 pt strip Apple's emoji inset leaves beside the space bar: space takes half of it,
    /// and a 4.5 pt dead buffer stays immediately beside emoji.
    func testSpaceTakesHalfTheDeadStripBesideEmoji() {
        let layout = KeyboardLayout(width: 402, showsEmoji: true)
        let emoji = layout.key(.emoji)!
        let space = layout.key(.space)!
        XCTAssertEqual(space.hitFrame.minX, emoji.hitFrame.maxX + 4.5, accuracy: 0.001)
        XCTAssertEqual(space.frame.minX, emoji.frame.maxX + layout.metrics.gap, accuracy: 0.001, "the keycap does not move")
        let y = space.frame.midY
        XCTAssertNil(layout.hitTest(CGPoint(x: emoji.hitFrame.maxX + 2, y: y)), "the dead buffer")
        XCTAssertEqual(layout.hitTest(CGPoint(x: emoji.hitFrame.maxX + 5, y: y))?.kind, .space)
    }

    /// Apple's portrait bottom row stands on row 3's columns: 123 (and emoji or the globe) end
    /// at z's right edge, space runs from x to n, return from m to the edge. Without an emoji key
    /// Apple's 123 fills the first block, which is Hex's usual row.
    func testBottomRowStandsOnRowThreesColumns() {
        for width in portraitWidths {
            for (globe, emoji) in [(false, false), (true, false), (false, true)] {
                for layer in [KeyboardLayer.letters, .numbers, .symbols] {
                    let layout = KeyboardLayout(width: width, layer: layer, showsGlobe: globe, showsEmoji: emoji)
                    let letters = KeyboardLayout(width: width)
                    let label = "\(width) globe \(globe) emoji \(emoji) \(layer)"
                    let z = letters.key(.character("z"))!.frame, x = letters.key(.character("x"))!.frame
                    let n = letters.key(.character("n"))!.frame, m = letters.key(.character("m"))!.frame
                    let space = layout.key(.space)!.frame, ret = layout.key(.returnKey)!.frame
                    XCTAssertEqual(space.minX, x.minX, accuracy: 0.001, label)
                    XCTAssertEqual(space.maxX, n.maxX, accuracy: 0.001, label)
                    XCTAssertEqual(ret.minX, m.minX, accuracy: 0.001, label)
                    XCTAssertEqual(ret.maxX, width - layout.metrics.side, accuracy: 0.001, label)
                    let page = layout.key(.layerSwitch(layer == .letters ? .numbers : .letters))!.frame
                    XCTAssertEqual(page.minX, layout.metrics.side, accuracy: 0.001, label)
                    let blockEnd = [KeyKind.globe, .emoji].compactMap { layout.key($0)?.frame.maxX }.max() ?? page.maxX
                    XCTAssertEqual(blockEnd, z.maxX, accuracy: 0.001, label)
                }
            }
        }
    }

    func testHitTargetsTileTheKeyAreaWithNoDeadZonesOrOverlaps() {
        var generator = SystemRandomNumberGenerator()
        for layout in everyPortraitLayout() + landscapeLayouts() {
            let area = layout.touchAreaFrame
            // Row 1 also takes the gap under the strip (or, on the Duo, the strip's bottom band,
            // under its pills), as Apple's keys reach above their keycaps; the Hex key in the
            // strip stops where it starts.
            XCTAssertEqual(area.minY, layout.keysAreaFrame.minY - layout.rowOneReach, describe(layout))
            XCTAssertGreaterThanOrEqual(area.minY, layout.stripFrame.maxY - KeyboardLayout.stripTouchBand, describe(layout))
            if let hex = layout.key(.hex), hex.row < 0 {
                XCTAssertLessThanOrEqual(hex.hitFrame.maxY, area.minY, describe(layout))
            }
            for key in layout.keys where key.row == 0 {
                let justAbove = CGPoint(x: key.frame.midX, y: key.frame.minY - 2)
                XCTAssertEqual(layout.hitTest(justAbove)?.kind, key.kind, "\(describe(layout)) \(key.label)")
            }
            // Apple's emoji key on row 4 takes only the middle of its keycap; the rest of its
            // slot types nothing (`testEmojiKeyTakesOnlyTheMiddleOfItsKeycapAsApplesDoes`).
            let emoji = layout.key(.emoji).flatMap { $0.row == 3 && layout.metrics.keyHeight >= 40 ? $0 : nil }
            var emojiSlot: CGRect?
            var rowTop = area.minY
            for row in 0..<4 {
                var keys = layout.keys.filter { $0.row == row }.sorted { $0.hitFrame.minX < $1.hitFrame.minX }
                if row == 3, let emoji, let i = keys.firstIndex(where: { $0.kind == .emoji }) {
                    let slot = CGRect(x: keys[i - 1].hitFrame.maxX, y: rowTop, width: keys[i + 1].hitFrame.minX - keys[i - 1].hitFrame.maxX, height: area.maxY - rowTop)
                    XCTAssertTrue(slot.contains(emoji.hitFrame), describe(layout))
                    emojiSlot = slot
                    keys.remove(at: i)
                    var targets = keys.map(\.hitFrame)
                    targets.insert(slot, at: i)
                    for target in targets { XCTAssertEqual(target.minY, rowTop, accuracy: 0.0001, describe(layout)) }
                    for (a, b) in zip(targets, targets.dropFirst()) { XCTAssertEqual(a.maxX, b.minX, accuracy: 0.0001, describe(layout)) }
                    rowTop = targets[0].maxY
                    continue
                }
                let targets = keys.map(\.hitFrame)
                XCTAssertEqual(targets.first?.minX, 0, describe(layout))
                XCTAssertEqual(targets.last?.maxX, layout.width, describe(layout))
                for target in targets {
                    XCTAssertEqual(target.minY, rowTop, accuracy: 0.0001, "\(describe(layout)) row \(row)")
                }
                for (a, b) in zip(targets, targets.dropFirst()) {
                    XCTAssertEqual(a.maxX, b.minX, accuracy: 0.0001, "\(describe(layout)) row \(row)")
                }
                rowTop = targets[0].maxY
            }
            XCTAssertEqual(rowTop, area.maxY, accuracy: 0.0001, describe(layout))

            for _ in 0..<400 {
                let point = CGPoint(
                    x: CGFloat.random(in: 0..<layout.width, using: &generator),
                    y: CGFloat.random(in: area.minY..<area.maxY, using: &generator)
                )
                let hits = layout.keys.filter { $0.takes(point) }
                let inEmojiMargin = emojiSlot?.contains(point) == true && emoji?.hitFrame.contains(point) == false
                XCTAssertEqual(hits.count, inEmojiMargin ? 0 : 1, "\(describe(layout)) at \(point): \(hits.map(\.label))")
            }
            XCTAssertNil(layout.hitTest(CGPoint(x: 20, y: layout.stripFrame.midY)), "strip is not a key")
        }
    }

    func testKeycapsSitInsideTheirTargetsAndNeverOverlap() {
        for layout in everyPortraitLayout() + landscapeLayouts() {
            let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight).insetBy(dx: -0.001, dy: -0.001)
            for key in layout.keys {
                XCTAssertTrue(key.hitFrame.insetBy(dx: -0.001, dy: -0.001).contains(key.frame), "\(describe(layout)) \(key.label)")
                XCTAssertTrue(bounds.contains(key.frame), "\(describe(layout)) \(key.label)")
                XCTAssertGreaterThan(key.frame.width, 20, "\(describe(layout)) \(key.label)")
            }
            for (i, a) in layout.keys.enumerated() {
                for b in layout.keys[(i + 1)...] {
                    XCTAssertFalse(a.frame.intersects(b.frame), "\(describe(layout)) \(a.label) × \(b.label)")
                }
            }
        }
    }

    func testBalloonsStayInsideTheKeyboard() {
        for layout in everyPortraitLayout() {
            let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight)
            for key in layout.keys where key.character != nil {
                guard let balloon = layout.balloon(for: key) else {
                    return XCTFail("\(describe(layout)) \(key.label) has no balloon")
                }
                XCTAssertTrue(
                    bounds.insetBy(dx: -0.001, dy: -0.001).contains(balloon.bounds),
                    "\(describe(layout)) \(key.label): \(balloon.bubble)"
                )
                XCTAssertGreaterThanOrEqual(balloon.bubble.width, key.frame.width)
            }
        }
    }

    func testAccentMenusClampInwardAcrossEveryWidth() {
        for width in portraitWidths {
            let layout = KeyboardLayout(width: width)
            let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight)
            for ch in ["e", "a", "i", "o", "u", "n", "c", "s", "z"] {
                let key = layout.key(.character(ch))!
                let options = AccentCatalog.options(for: ch, uppercase: false)!
                let menu = AccentMenu.build(for: key.frame, rawOptions: options, in: layout.width)
                XCTAssertTrue(
                    bounds.insetBy(dx: -0.01, dy: -0.01).contains(menu.bubbleFrame),
                    "width \(width) key \(ch): \(menu.bubbleFrame)"
                )
                XCTAssertEqual(menu.selectedOption, ch)
            }
        }
    }

    func testEdgeBalloonsArePushedInward() {
        let layout = KeyboardLayout(width: 375)
        let q = layout.balloon(for: layout.key(.character("q"))!)!
        let p = layout.balloon(for: layout.key(.character("p"))!)!
        let g = layout.balloon(for: layout.key(.character("g"))!)!
        XCTAssertGreaterThan(q.offsetX, 0)
        XCTAssertLessThan(p.offsetX, 0)
        XCTAssertEqual(g.offsetX, 0, accuracy: 0.001)
        XCTAssertEqual(q.bubble.minY, 0, accuracy: 0.001)
    }

    func testNoBalloonsForModifiersOrInLandscape() {
        let portrait = KeyboardLayout(width: 393)
        XCTAssertNil(portrait.balloon(for: portrait.key(.space)!))
        XCTAssertNil(portrait.balloon(for: portrait.key(.shift)!))
        let landscape = KeyboardLayout(width: 852, orientation: .landscape)
        XCTAssertNil(landscape.balloon(for: landscape.key(.character("a"))!))
    }

    func testBottomRowMatchesIOS26EmailAndURLRightOfSpace() {
        // The Hex key sits at the strip's trailing edge, so the bottom row is Apple's.
        XCTAssertEqual(bottomRow(KeyboardLayout(width: 393)), [.layerSwitch(.numbers), .space, .returnKey])
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 375, showsGlobe: true)),
            [.layerSwitch(.numbers), .globe, .space, .returnKey]
        )
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 393, layer: .numbers, field: .email)),
            [.layerSwitch(.letters), .space, .character("@"), .character("."), .returnKey]
        )
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 393, field: .url)),
            [.layerSwitch(.numbers), .space, .character("."), .character("/"), .returnKey]
        )
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 393, field: .webSearch)),
            [.layerSwitch(.numbers), .space, .character("."), .returnKey]
        )
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 393, field: .webSearch, showsEmoji: true)),
            [.layerSwitch(.numbers), .emoji, .space, .character("."), .returnKey]
        )
    }

    /// Apple's web search row (Safari's address bar, iPhone 17 Pro, iOS 26.5 and 27.2): its text
    /// row's 123, a space bar from x a quarter pitch shorter, a letter-wide `.` and a return 1.75
    /// pitches wide, measured at 6.7–99.3, 105.3–287, 293–326.7 and 332.3–395.7 pt on 402 pt.
    /// Only that row changes; a docked iPad's web search row is its text row, as Apple's is.
    func testWebSearchBottomRowHasApplesPeriodBeforeReturn() {
        let apple: [(KeyKind, CGFloat, CGFloat)] = [
            (.layerSwitch(.numbers), 6.7, 99.3), (.space, 105.3, 287), (.character("."), 293, 326.7), (.returnKey, 332.3, 395.7),
        ]
        let row = KeyboardLayout(width: 402, field: .webSearch).keys.filter { $0.row == 3 }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(row.map(\.kind), apple.map(\.0))
        for (key, (kind, minX, maxX)) in zip(row, apple) {
            XCTAssertEqual(key.frame.minX, minX, accuracy: 0.5, "\(kind)")
            XCTAssertEqual(key.frame.maxX, maxX, accuracy: 0.5, "\(kind)")
        }
        for width in portraitWidths {
            for emoji in [false, true] {
                let text = KeyboardLayout(width: width, showsEmoji: emoji)
                let search = KeyboardLayout(width: width, field: .webSearch, showsEmoji: emoji)
                let label = "\(width) emoji \(emoji)"
                XCTAssertEqual(search.keys.filter { $0.row < 3 }, text.keys.filter { $0.row < 3 }, label)
                let letter = text.key(.character("z"))!.frame.width
                let pitch = letter + text.metrics.gap
                let dot = search.key(.character("."))!.frame
                let space = search.key(.space)!.frame
                let ret = search.key(.returnKey)!.frame
                XCTAssertEqual(search.key(.layerSwitch(.numbers))!.frame, text.key(.layerSwitch(.numbers))!.frame, label)
                XCTAssertEqual(space.minX, text.key(.space)!.frame.minX, accuracy: 0.001, label)
                XCTAssertEqual(space.maxX, text.key(.space)!.frame.maxX - pitch / 4, accuracy: 0.001, label)
                XCTAssertEqual(dot.width, letter, accuracy: 0.001, label)
                XCTAssertEqual(dot.minX - space.maxX, text.metrics.gap, accuracy: 0.001, label)
                XCTAssertEqual(ret.width, 1.75 * pitch - text.metrics.gap, accuracy: 0.001, label)
                XCTAssertEqual(ret.maxX, text.key(.returnKey)!.frame.maxX, accuracy: 0.001, label)
            }
        }
        XCTAssertEqual(
            bottomRow(KeyboardLayout(width: 744, field: .webSearch, pad: .docked(.mini))),
            bottomRow(KeyboardLayout(width: 744, pad: .docked(.mini)))
        )
    }

    func testHexKeySitsAtTheStripsTrailingEdge() {
        let layout = KeyboardLayout(width: 402)
        let hex = layout.key(.hex)!
        XCTAssertEqual(hex.row, -1)
        // Centred in its 59 pt cell, as Apple's writing tools icon is in its own at the other end.
        XCTAssertEqual(hex.frame.midX, 402 - 29.5, accuracy: 0.001)
        XCTAssertEqual(hex.frame.midY, layout.metrics.stripTextCenter, accuracy: 0.001)
        XCTAssertEqual(layout.stripFrame.maxX, 402 - 59, accuracy: 0.001)
        XCTAssertEqual(hex.hitFrame.minX, layout.stripFrame.maxX, accuracy: 0.001, "the key takes its whole cell")
        XCTAssertLessThanOrEqual(layout.stripFrame.maxX, hex.frame.minX)
    }

    /// Apple's bar is its icon's 59 pt cell and three equal cells in the rest; Hex's is its key's
    /// 59 pt cell at its own end and thirds of the rest (114.33 pt on a 402 pt iPhone), on either
    /// side.
    func testSuggestionSlotsAreThirdsOfTheBarLessTheHexKey() {
        let right = KeyboardLayout(width: 402)
        let slots = right.stripSlotFrames
        let third = (402 - 59) / 3.0
        for (x, expected) in zip(slots.map(\.minX), [0, third, 2 * third] as [CGFloat]) { XCTAssertEqual(x, expected, accuracy: 0.001) }
        XCTAssertEqual(slots[0].maxX, third, accuracy: 0.001)
        XCTAssertEqual(slots[1].maxX, 2 * third, accuracy: 0.001)
        XCTAssertEqual(slots[2].maxX, right.stripFrame.maxX, accuracy: 0.001)
        XCTAssertTrue(slots.allSatisfy { $0.minY == right.stripFrame.minY && $0.height == right.stripFrame.height })

        let left = KeyboardLayout(width: 402, hexPlacement: .stripLeading)
        let mirrored = left.stripSlotFrames
        XCTAssertEqual(mirrored[0].minX, left.stripFrame.minX, accuracy: 0.001)
        for (x, expected) in zip(mirrored.map(\.maxX), [59 + third, 59 + 2 * third, 402] as [CGFloat]) { XCTAssertEqual(x, expected, accuracy: 0.001) }

        for layout in everyPortraitLayout() + landscapeLayouts() {
            let frames = layout.stripSlotFrames
            XCTAssertEqual(frames.first!.minX, layout.stripFrame.minX, accuracy: 0.001, describe(layout))
            XCTAssertEqual(frames.last!.maxX, layout.stripFrame.maxX, accuracy: 0.001, describe(layout))
            XCTAssertTrue(frames.allSatisfy { $0.width > 40 }, describe(layout))
        }
    }

    /// Settings › Keyboard › Hex key › Left: the key at the strip's leading edge, the strip
    /// after it to the keyboard's side, and every other key where Right puts it.
    func testHexKeyOnTheLeftSitsAtTheStripsLeadingEdge() {
        let right = KeyboardLayout(width: 402, hexPlacement: .stripTrailing)
        let layout = KeyboardLayout(width: 402, hexPlacement: .stripLeading)
        let hex = layout.key(.hex)!
        XCTAssertTrue(layout.hexOnLeading)
        XCTAssertFalse(right.hexOnLeading)
        XCTAssertEqual(hex.row, -1)
        XCTAssertEqual(hex.frame.midX, 29.5, accuracy: 0.001)
        XCTAssertEqual(hex.frame.size, right.key(.hex)!.frame.size)
        XCTAssertGreaterThanOrEqual(layout.stripFrame.minX, hex.frame.maxX)
        XCTAssertEqual(layout.stripFrame.maxX, 402, accuracy: 0.001)
        XCTAssertEqual(layout.stripFrame.width, right.stripFrame.width, accuracy: 0.001)
        XCTAssertEqual(layout.keys.filter { $0.row >= 0 }, right.keys.filter { $0.row >= 0 })
        XCTAssertNil(layout.hitTest(CGPoint(x: layout.stripFrame.maxX - 20, y: layout.stripFrame.midY)), "strip is not a key")
    }

    func testRowThreeModifiersFollowTheLayer() {
        XCTAssertNotNil(KeyboardLayout(width: 393).key(.shift))
        XCTAssertEqual(KeyboardLayout(width: 393, layer: .numbers).key(.layerSwitch(.symbols))?.row, 2)
        XCTAssertEqual(KeyboardLayout(width: 393, layer: .symbols).key(.layerSwitch(.numbers))?.row, 2)
        let numbers = KeyboardLayout(width: 393, layer: .numbers)
        XCTAssertEqual(numbers.keys.filter { $0.row == 2 }.compactMap(\.character), [".", ",", "?", "!", "'"])
    }

    func testRowTwoIsCentred() {
        let layout = KeyboardLayout(width: 402)
        let a = layout.key(.character("a"))!.frame
        let l = layout.key(.character("l"))!.frame
        XCTAssertEqual(a.minX, layout.width - l.maxX, accuracy: 0.001)
        XCTAssertEqual(layout.key(.character("a"))!.hitFrame.minX, 0)
        XCTAssertEqual(layout.key(.character("l"))!.hitFrame.maxX, layout.width)
    }

    func testLandscapeKeepsInsetsAndHeight() {
        let layout = KeyboardLayout(width: 932, orientation: .landscape, horizontalInset: 60)
        XCTAssertEqual(layout.totalHeight, 200)
        XCTAssertEqual(layout.key(.character("q"))!.frame.minX, 64, accuracy: 0.001)
        XCTAssertEqual(layout.key(.character("q"))!.hitFrame.minX, 0)
    }

    /// Apple's keys turned (iPhone 17 Pro, 874 pt, keys from 79 to 795 pt; iOS 27.2): 32 pt on a
    /// 40 pt pitch, 2 pt under row 4, and row 4 on row 1's columns: 123 on q, emoji on w, space
    /// from e to i, return from o. On the SE they start 72 pt in, 47 pt wide.
    func testLandscapeMatchesApplesKeys() {
        let pro = KeyboardLayout(width: 874, orientation: .landscape, showsEmoji: true, horizontalInset: 75)
        let col = { (c: String) in pro.key(.character(c))!.frame }
        XCTAssertEqual(col("q").minX, 79, accuracy: 0.34)
        XCTAssertEqual(col("p").maxX, 795, accuracy: 0.34)
        XCTAssertEqual(col("q").height, 32)
        XCTAssertEqual(col("a").minY - col("q").minY, 40, accuracy: 0.001)
        XCTAssertEqual(pro.totalHeight - pro.key(.space)!.frame.maxY, 2, accuracy: 0.001)
        XCTAssertEqual(pro.key(.layerSwitch(.numbers))!.frame.minX, col("q").minX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.layerSwitch(.numbers))!.frame.maxX, col("q").maxX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.emoji)!.frame.minX, col("w").minX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.space)!.frame.minX, col("e").minX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.space)!.frame.maxX, col("i").maxX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.returnKey)!.frame.minX, col("o").minX, accuracy: 0.001)
        XCTAssertEqual(pro.key(.returnKey)!.frame.maxX, col("p").maxX, accuracy: 0.001)

        let se = KeyboardLayout(width: 667, orientation: .landscape, phoneSize: .homeButton)
        XCTAssertEqual(se.key(.character("q"))!.frame.minX, 72, accuracy: 0.5)
        XCTAssertEqual(se.key(.character("p"))!.frame.maxX, 595, accuracy: 0.5)
        XCTAssertEqual(se.key(.character("q"))!.frame.width, 47, accuracy: 0.2)
    }

    // MARK: - Languages

    /// The plain layouts are the same 26 letters in English and German (iOS 27.0 simulator).
    func testPlainLayoutsAreApplesInEveryLanguage() {
        let plain: [KeyboardLetterLayout: [String]] = [
            .qwerty: ["qwertyuiop", "asdfghjkl", "zxcvbnm"],
            .qwertz: ["qwertzuiop", "asdfghjkl", "yxcvbnm"],
            .azerty: ["azertyuiop", "qsdfghjklm", "wxcvbn"],
        ]
        for language in KeyboardLanguage.allCases {
            for letters in language.letterLayouts where letters != .own {
                let layout = KeyboardLayout(width: 402, language: language, letters: letters)
                for row in 0..<3 {
                    XCTAssertEqual(self.letters(layout, row: row).joined(), plain[letters]?[row], "\(language) \(letters) row \(row + 1)")
                }
            }
        }
    }

    /// The TestFlight request: English on QWERTZ. Y and Z swap places; nothing else moves, and
    /// the keys keep English's holds (no ä ö ü keys; ü only on a held u, as on English QWERTY).
    @MainActor
    func testEnglishOnQWERTZSwapsYAndZAndKeepsEnglishsHolds() throws {
        let qwerty = KeyboardLayout(width: 402, language: .english)
        let qwertz = KeyboardLayout(width: 402, language: .english, letters: .qwertz)
        let z = try XCTUnwrap(qwertz.key(.character("z")))
        let y = try XCTUnwrap(qwertz.key(.character("y")))
        XCTAssertEqual(z.frame, qwerty.key(.character("y"))?.frame)
        XCTAssertEqual(y.frame, qwerty.key(.character("z"))?.frame)
        XCTAssertEqual(z.row, 0)
        XCTAssertEqual(y.row, 2)
        for letter in "abcdefghijklmnopqrstuvwx" {
            XCTAssertEqual(qwertz.key(.character(String(letter)))?.frame, qwerty.key(.character(String(letter)))?.frame, "\(letter)")
        }
        XCTAssertEqual(qwertz.keys.filter { $0.character == nil }.map(\.frame), qwerty.keys.filter { $0.character == nil }.map(\.frame))
        for letter in "aeiouyzsnc" {
            XCTAssertEqual(
                AccentCatalog.options(for: String(letter), uppercase: false, language: .english, letters: .qwertz),
                AccentCatalog.options(for: String(letter), uppercase: false, language: .english),
                "\(letter)"
            )
        }
        XCTAssertNil(qwertz.key(.character("ü")))
        // Its neighbours price a slip: T and Z touch on QWERTZ, not on QWERTY.
        XCTAssertTrue(AutocorrectEngine.areAdjacentKeys("t", "z", language: .english, letters: .qwertz))
        XCTAssertFalse(AutocorrectEngine.areAdjacentKeys("t", "z", language: .english))
        XCTAssertTrue(AutocorrectEngine.areAdjacentKeys("y", "x", language: .english, letters: .qwertz))
        XCTAssertTrue(AutocorrectEngine.areAdjacentKeys("t", "y", language: .english))
        XCTAssertFalse(AutocorrectEngine.areAdjacentKeys("t", "y", language: .english, letters: .qwertz))
    }

    /// A plain layout has no keys for German's ä ö ü; Apple's keyboard then holds each right
    /// after its base letter (iOS 27.0 simulator, German QWERTZ and QWERTY), every other hold
    /// staying the language's.
    func testPlainLayoutsHoldTheLanguagesOwnLetters() {
        func held(_ letter: String, _ language: KeyboardLanguage, _ letters: KeyboardLetterLayout) -> [String]? {
            AccentCatalog.options(for: letter, uppercase: false, language: language, letters: letters)
        }
        for letters in [KeyboardLetterLayout.qwertz, .qwerty, .azerty] {
            XCTAssertEqual(held("a", .german, letters), ["a", "ä", "à", "á", "â", "æ", "ã", "å", "ā"], "\(letters)")
            XCTAssertEqual(held("o", .german, letters), ["o", "ö", "ô", "ò", "ó", "õ", "œ", "ø", "ō"])
            XCTAssertEqual(held("u", .german, letters), ["u", "ü", "û", "ù", "ú", "ū"])
            XCTAssertEqual(held("s", .german, letters), ["s", "ß", "ś", "š"])
            XCTAssertEqual(held("y", .german, letters), ["y", "ÿ"])
            XCTAssertNil(KeyboardLayout(width: 402, language: .german, letters: letters).key(.character("ä")))
        }
        XCTAssertEqual(held("A", .german, .qwertz), ["a", "ä", "à", "á", "â", "æ", "ã", "å", "ā"])
        XCTAssertEqual(AccentCatalog.options(for: "u", uppercase: true, language: .german, letters: .qwertz)?.prefix(2), ["U", "Ü"])
        XCTAssertEqual(held("u", .german, .own), ["u", "û", "ù", "ú", "ū"], "its own layout has a ü key")
    }

    /// Settings › Labs › Comma and period keys changes only an iPhone's letters page in a
    /// text field: every other page, field and iPad builds the same keys with it on as with it
    /// off.
    func testCommaAndPeriodKeysChangeOnlyAnIPhonesLettersPage() {
        for width in portraitWidths {
            for layer in layers {
                for field in fields {
                    for letters in [KeyboardLetterLayout.qwerty, .qwertz] {
                        for globe in [false, true] {
                            let label = "\(width) \(layer) \(field) \(letters) globe \(globe)"
                            let off = KeyboardLayout(
                                width: width, layer: layer, field: field, showsGlobe: globe,
                                language: .english, letters: letters
                            )
                            let on = KeyboardLayout(
                                width: width, layer: layer, field: field, showsGlobe: globe,
                                language: .english, letters: letters, commaPeriodKeys: true
                            )
                            XCTAssertEqual(on.commaPeriodKeys, layer == .letters && field == .text, label)
                            if on.commaPeriodKeys {
                                XCTAssertNotEqual(on.keys, off.keys, label)
                                XCTAssertEqual(on.keys.filter { $0.kind == .character(",") }.count, 1, label)
                                XCTAssertEqual(on.keys.filter { $0.kind == .character(".") }.count, 1, label)
                            } else {
                                XCTAssertEqual(on.keys, off.keys, label)
                            }
                        }
                    }
                }
            }
        }
        // An iPad keeps Apple's bottom row, docked or floating, where Hex draws the iPhone's rows.
        for pad in [KeyboardPadPlacement.docked(.mini), .docked(.medium), .docked(.large), .floating] {
            for orientation in [KeyboardOrientation.portrait, .landscape] {
                let off = KeyboardLayout(width: 402, orientation: orientation, pad: pad)
                let on = KeyboardLayout(width: 402, orientation: orientation, pad: pad, commaPeriodKeys: true)
                XCTAssertFalse(on.commaPeriodKeys, "\(pad) \(orientation)")
                XCTAssertEqual(on.keys, off.keys, "\(pad) \(orientation)")
            }
        }
        // A web search field keeps Apple's one `.` by the space bar, and gains no comma.
        let search = KeyboardLayout(width: 402, field: .webSearch, commaPeriodKeys: true)
        XCTAssertEqual(search.keys.filter { $0.kind == .character(".") }.count, 1)
        XCTAssertNil(search.key(.character(",")))
    }

    /// Settings › Labs › Comma and period keys, on: a comma sits just left of the space
    /// bar and a period just right of it, a letter wide and taking their width from the bar,
    /// and no other key moves. It fits every bottom row the iPhone builds.
    func testCommaAndPeriodKeysSitBesideTheSpaceBar() throws {
        let cases: [(CGFloat, KeyboardOrientation, CGFloat, KeyboardPhoneSize)] = [
            (320, .portrait, 0, .regular),
            (375, .portrait, 0, .homeButton),
            (402, .portrait, 0, .regular),
            (440, .portrait, 0, .large),
            (667, .landscape, 0, .regular),
            (874, .landscape, 0, .regular),
            (956, .landscape, 60, .regular),
        ]
        for (width, orientation, inset, phoneSize) in cases {
            let off = KeyboardLayout(
                width: width, orientation: orientation, horizontalInset: inset, language: .english,
                phoneSize: phoneSize
            )
            let on = KeyboardLayout(
                width: width, orientation: orientation, horizontalInset: inset, language: .english,
                phoneSize: phoneSize, commaPeriodKeys: true
            )
            let label = "\(width)pt \(orientation)"
            XCTAssertTrue(on.commaPeriodKeys, label)
            let m = on.metrics
            let offSpace = try XCTUnwrap(off.key(.space)).frame
            let space = try XCTUnwrap(on.key(.space)).frame
            let comma = try XCTUnwrap(on.key(.character(",")))
            let period = try XCTUnwrap(on.key(.character(".")))
            XCTAssertEqual(comma.row, 3, label)
            XCTAssertEqual(period.row, 3, label)
            XCTAssertEqual(comma.frame.width, off.letterWidth, accuracy: 0.001, label)
            XCTAssertEqual(period.frame.width, off.letterWidth, accuracy: 0.001, label)
            XCTAssertEqual(comma.frame.height, offSpace.height, accuracy: 0.001, label)
            XCTAssertEqual(period.frame.height, offSpace.height, accuracy: 0.001, label)
            XCTAssertEqual(comma.frame.minX, offSpace.minX, accuracy: 0.001, "\(label): at the bar's left end")
            XCTAssertEqual(comma.frame.maxX + m.gap, space.minX, accuracy: 0.001, "\(label): just left of space")
            XCTAssertEqual(space.maxX + m.gap, period.frame.minX, accuracy: 0.001, "\(label): just right of space")
            XCTAssertEqual(period.frame.maxX, offSpace.maxX, accuracy: 0.001, "\(label): at the bar's right end")
            XCTAssertEqual(
                space.width, offSpace.width - 2 * (off.letterWidth + m.gap), accuracy: 0.001,
                "\(label): space gives up both"
            )
            XCTAssertNil(comma.shifted, label)
            XCTAssertNil(period.shifted, label)
            for key in off.keys where key.row == 3 && key.kind != .space {
                XCTAssertEqual(on.keys.first { $0.kind == key.kind }?.frame, key.frame, "\(label) \(key.label)")
            }
            XCTAssertEqual(
                try XCTUnwrap(AdaptiveTouchGeometry(layout: on)).key,
                try XCTUnwrap(AdaptiveTouchGeometry(layout: off)).key,
                "\(label): the letters' key plane doesn't move"
            )
        }
    }

    /// Settings › Labs › Comma and period keys on the portrait bottom row, across widths,
    /// phone sizes, globe and emoji, and every Hex key placement: the comma and period are there
    /// if and only if the space bar held three letters and two gaps, the bar they leave is still
    /// a letter wide, every key is inside the keyboard, and its midpoint hits itself.
    func testCommaAndPeriodKeysFitEveryPortraitBottomRow() throws {
        var cases: [(KeyboardLayout, KeyboardLayout)] = []
        for width in portraitWidths {
            for phoneSize in [KeyboardPhoneSize.homeButton, .regular, .large] {
                for (globe, emoji) in [(false, false), (true, false), (false, true), (true, true)] {
                    for placement in [HexKeyPlacement.leftOfSpace, .rightOfSpace, .stripLeading, .stripTrailing] {
                        func layout(_ punctuation: Bool) -> KeyboardLayout {
                            KeyboardLayout(
                                width: width, showsGlobe: globe, showsEmoji: emoji,
                                hexPlacement: placement, phoneSize: phoneSize,
                                commaPeriodKeys: punctuation
                            )
                        }
                        cases.append((layout(false), layout(true)))
                    }
                }
            }
        }
        for (off, on) in cases {
            let label = describe(on) + " emoji=\(on.showsEmoji) hex=\(on.hexPlacement.rawValue)"
            let gap = on.metrics.gap
            let letterWidth = on.letterWidth
            let offSpace = try XCTUnwrap(off.key(.space)).frame
            let room = offSpace.width >= 3 * letterWidth + 2 * gap
            let comma = on.key(.character(","))
            let period = on.key(.character("."))
            XCTAssertEqual(comma != nil, room, "\(label): a comma if and only if the bar had room")
            XCTAssertEqual(period != nil, room, "\(label): a period if and only if the bar had room")
            if let comma, let period {
                let space = try XCTUnwrap(on.key(.space)).frame
                XCTAssertGreaterThanOrEqual(space.width, letterWidth, "\(label): the space bar stays a letter wide")
                XCTAssertEqual(comma.frame.minX, offSpace.minX, accuracy: 0.001, "\(label): the comma starts where the bar did")
                XCTAssertEqual(comma.frame.maxX + gap, space.minX, accuracy: 0.001, "\(label): just left of space")
                XCTAssertEqual(space.maxX + gap, period.frame.minX, accuracy: 0.001, "\(label): just right of space")
                XCTAssertEqual(period.frame.maxX, offSpace.maxX, accuracy: 0.001, "\(label): the period ends where the bar did")
                XCTAssertEqual(comma.frame.width, letterWidth, accuracy: 0.001, "\(label): a comma a letter wide")
                XCTAssertEqual(period.frame.width, letterWidth, accuracy: 0.001, "\(label): a period a letter wide")
                XCTAssertNil(comma.shifted, label)
                XCTAssertNil(period.shifted, label)
            }
            let bounds = CGRect(x: 0, y: 0, width: on.width, height: on.totalHeight).insetBy(dx: -0.001, dy: -0.001)
            for key in on.keys {
                XCTAssertTrue(bounds.contains(key.frame), "\(label) \(key.label)")
                XCTAssertEqual(on.hitTest(CGPoint(x: key.frame.midX, y: key.frame.midY))?.kind, key.kind, "\(label) \(key.label)")
            }
        }
    }

    /// Settings › Keyboard › Languages › Layout is kept per language in the App Group; a language
    /// never set, or set to one it doesn't offer, types on its own, as without the App Group.
    func testTheLayoutIsKeptPerLanguageWithItsOwnAsTheFallback() {
        let suite = "KeyboardLayoutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.letterLayout(for: .english), .qwerty)
        XCTAssertEqual(settings.letterLayout(for: .german), .own)
        settings.setLetterLayout(.qwertz, for: .english)
        settings.setLetterLayout(.qwertz, for: .german)
        XCTAssertEqual(settings.letterLayout(for: .english), .qwertz)
        XCTAssertEqual(settings.letterLayout(for: .german), .qwertz)
        settings.setLetterLayout(.own, for: .english)
        XCTAssertEqual(settings.letterLayout(for: .english), .qwerty, "not offered: its own")
        defaults.set(["en": "colemak"], forKey: "settings.keyboardLanguages.layouts")
        XCTAssertEqual(settings.letterLayout(for: .english), .qwerty, "unknown: its own")
        XCTAssertEqual(LanguageSettings(defaults: nil).letterLayout(for: .english), .qwerty, "no App Group")
    }

    func testElevenKeyRowsFitEveryIPhoneWidthAndLandscape() {
        let cases: [(CGFloat, KeyboardOrientation, CGFloat)] = [
            (375, .portrait, 0), (402, .portrait, 0), (440, .portrait, 0),
            (667, .landscape, 0), (874, .landscape, 0), (956, .landscape, 60),
        ]
        for language in [KeyboardLanguage.german] {
            for (width, orientation, inset) in cases {
                let layout = KeyboardLayout(width: width, orientation: orientation, horizontalInset: inset, language: language)
                let english = KeyboardLayout(width: width, orientation: orientation, horizontalInset: inset)
                let m = layout.metrics
                let label = "\(language) \(width)pt \(orientation)"
                let inner = width - 2 * inset
                XCTAssertEqual(layout.characterWidth, (inner - 2 * m.side - 10 * m.gap) / 11, accuracy: 0.001, label)
                XCTAssertGreaterThan(layout.characterWidth, 26, label)
                for row in 0..<2 {
                    let keys = layout.keys.filter { $0.row == row }.sorted { $0.frame.minX < $1.frame.minX }
                    XCTAssertEqual(keys.count, 11, label)
                    // Rows 1 and 2 run edge to edge, like English row 1.
                    XCTAssertEqual(keys.first!.frame.minX, inset + m.side, accuracy: 0.001, label)
                    XCTAssertEqual(keys.last!.frame.maxX, width - inset - m.side, accuracy: 0.001, label)
                }
                // Row 3's letters are as wide as the others and centred between shift and delete,
                // which keep their English size, as does the whole bottom row.
                let row3 = layout.keys.filter { $0.row == 2 && $0.character != nil }.sorted { $0.frame.minX < $1.frame.minX }
                XCTAssertEqual(row3.first!.frame.width, layout.characterWidth, accuracy: 0.001, label)
                XCTAssertEqual(row3.first!.frame.minX - inset, width - inset - row3.last!.frame.maxX, accuracy: 0.001, label)
                XCTAssertEqual(layout.key(.shift)!.frame, english.key(.shift)!.frame, label)
                XCTAssertEqual(layout.key(.delete)!.frame, english.key(.delete)!.frame, label)
                XCTAssertLessThan(layout.key(.shift)!.frame.maxX, row3.first!.frame.minX, label)
                XCTAssertEqual(
                    layout.keys.filter { $0.row == 3 }.map(\.frame),
                    english.keys.filter { $0.row == 3 }.map(\.frame),
                    label
                )
            }
        }
    }

    /// Before iOS 27 the system Ukrainian keyboard is Russian's rows with і for ы and є for э
    /// (iOS 26.2, 26.4 and 26.5 simulators, iPhone 12 and 17 Pro, read through accessibility):
    /// 11, 11 and 9 keys, every letter the two share on Russian's key, shift and delete one
    /// letter wide, ї on a held і, ґ on a held г and ʼ only on the 123 and #+= pages. From iOS 27
    /// it is the twelve-key rows (`testUkrainiansTwelveKeyRowsMatchApples`).
    /// Before iOS 27 Apple's iPhone keyboard draws other rows (iOS 26.5 simulators, beside Hex in
    /// the same field, black box): upright on an 844 to 874 pt iPhone every row is 7 pt higher
    /// with row 4 whole (254 pt), on a 900 pt or taller one 2 pt lower (264 pt), and turned its
    /// keycaps are 27.33 pt on a 35.33 pt pitch (187.33 pt). The keys' columns, the strip, the SE,
    /// the Duo and the iPad are the same as from iOS 27. iOS 18 (unmeasured) keeps the iOS 27 rows,
    /// so any version but 26 draws the same keys.
    func testIOS26RowsAreApplesIOS26Rows() {
        let running = KeyboardLanguage.systemMajorVersion
        defer { KeyboardLanguage.systemMajorVersion = running }
        func layouts() -> [String: KeyboardLayout] {
            [
                "17 Pro": KeyboardLayout(width: 402),
                "12": KeyboardLayout(width: 390),
                "Pro Max": KeyboardLayout(width: 440, phoneSize: .large),
                "SE": KeyboardLayout(width: 375, phoneSize: .homeButton),
                "17 Pro turned": KeyboardLayout(width: 874, orientation: .landscape, horizontalInset: 62),
                "Pro Max turned": KeyboardLayout(width: 956, orientation: .landscape, horizontalInset: 62, phoneSize: .large),
                "SE turned": KeyboardLayout(width: 667, orientation: .landscape, phoneSize: .homeButton),
                "iPad mini": KeyboardLayout(width: 744, pad: .docked(.mini)),
            ]
        }
        KeyboardLanguage.systemMajorVersion = 27
        let today = layouts()
        KeyboardLanguage.systemMajorVersion = 25
        let older = layouts()
        KeyboardLanguage.systemMajorVersion = 18
        let ios18 = layouts()
        KeyboardLanguage.systemMajorVersion = 26
        let ios26 = layouts()
        // Rows counted from the view's bottom, where iOS keeps a keyboard; 18 and 25 keep the 38 pt
        // strip (Apple's bar there is unmeasured), so only the strip differs from 27's.
        func keysFromBottom(_ layout: KeyboardLayout) -> [CGRect] {
            layout.keys.filter { $0.row >= 0 }.map { $0.frame.offsetBy(dx: 0, dy: -layout.totalHeight) }
        }
        for (name, layout) in today {
            XCTAssertEqual(keysFromBottom(older[name]!), keysFromBottom(layout), "\(name): 25 draws 27's rows")
            XCTAssertEqual(keysFromBottom(ios18[name]!), keysFromBottom(layout), "\(name): 18 draws 27's rows")
            XCTAssertEqual(ios18[name]!.keys, older[name]!.keys, name)
            XCTAssertFalse(older[name]!.metrics.appleBar, name)
        }
        for name in ["17 Pro", "Pro Max", "17 Pro turned"] {
            XCTAssertNotEqual(ios26[name]!.keys, today[name]!.keys, "\(name): 26 differs")
        }
        let heights: [String: (CGFloat, CGFloat)] = [
            "17 Pro": (247, 254), "12": (247, 254), "Pro Max": (266, 264), "SE": (254, 254),
            "17 Pro turned": (200, 183.33), "Pro Max turned": (200, 183.33), "SE turned": (202, 202),
        ]
        for (name, (before, after)) in heights {
            XCTAssertEqual(today[name]!.totalHeight, before, accuracy: 0.01, name)
            XCTAssertEqual(ios26[name]!.totalHeight, after, accuracy: 0.01, name)
            XCTAssertEqual(ios26[name]!.stripFrame, today[name]!.stripFrame, "\(name): the strip stays")
            XCTAssertEqual(ios26[name]!.keys.map(\.frame.minX), today[name]!.keys.map(\.frame.minX), "\(name): the same columns")
            XCTAssertEqual(ios26[name]!.keys.map(\.frame.width), today[name]!.keys.map(\.frame.width), "\(name): the same widths")
        }
        for name in ["iPad mini", "SE", "SE turned"] {
            XCTAssertEqual(ios26[name]!.keys, today[name]!.keys, "\(name) keeps today's keys")
            XCTAssertEqual(ios26[name]!.totalHeight, today[name]!.totalHeight, name)
        }
        // Rows from the view's bottom, as Apple's sit above where iOS ends a third-party keyboard.
        func rows(_ layout: KeyboardLayout) -> [(CGFloat, CGFloat)] {
            (0..<4).map { row in
                let frames = layout.keys.filter { $0.row == row }.map(\.frame)
                return (layout.totalHeight - frames.map(\.minY).min()!, layout.totalHeight - frames.map(\.maxY).max()!)
            }
        }
        let pro = rows(ios26["17 Pro"]!)
        XCTAssertEqual(pro.map(\.0), [208, 154, 100, 46], "Apple's iOS 26 rows")
        XCTAssertEqual(pro.map(\.1), [165, 111, 57, 3], "row 4 whole, 3 pt above the bottom")
        XCTAssertEqual(rows(today["17 Pro"]!).map(\.0), [201, 148, 95, 42], "iOS 27: four 42 pt rows sharing Apple's 4 pt")
        XCTAssertEqual(rows(ios26["Pro Max"]!).map(\.0), [218, 162, 106, 50], "2 pt lower than today's 220")
        let turned = rows(ios26["17 Pro turned"]!)
        for (row, expected) in [(0, 137.33), (1, 102.0), (2, 66.67), (3, 31.33)] {
            XCTAssertEqual(turned[row].0, expected, accuracy: 0.01, "turned row \(row + 1)")
        }
        XCTAssertEqual(turned[3].1, 4, accuracy: 0.01)
        XCTAssertEqual(KeyboardLayout.height(for: .landscape), 82.0 / 3 * 4 + 24 + 4 + 46, accuracy: 0.01)
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, numberRow: true) - KeyboardLayout.height(for: .portrait), 54 * KeyboardMetrics.numberRowPitchRatio, accuracy: 0.01, "the number row sits on top")
        // A view iOS makes 20 pt shorter than asked (Spotlight, #2280) still holds every row.
        for (width, orientation, size) in [(402.0, KeyboardOrientation.portrait, KeyboardPhoneSize.regular), (440, .portrait, .large), (874, .landscape, .regular)] {
            let full = KeyboardLayout(width: width, orientation: orientation, phoneSize: size)
            let short = KeyboardLayout(width: width, orientation: orientation, phoneSize: size, availableHeight: full.totalHeight - 20)
            XCTAssertLessThanOrEqual(short.keys.map(\.frame.maxY).max()!, full.totalHeight - 20 + 0.01, "\(width)")
            XCTAssertEqual(Set(short.keys.map(\.row)), Set(full.keys.map(\.row)), "\(width)")
        }
    }

    /// A held key's callout as Hex shows it, left to right, without the base.
    private func shownHolds(_ character: String, _ language: KeyboardLanguage, width: CGFloat = 402) -> [String] {
        let layout = KeyboardLayout(width: width, language: language)
        guard let key = layout.key(.character(character)),
              let options = AccentCatalog.options(for: character, uppercase: false, language: language) else { return [] }
        return AccentMenu.build(for: key.frame, rawOptions: options, in: layout.width).options.filter { $0 != character }
    }

    /// English's and German's held keys match the system keyboard's long-press options as
    /// observed (iOS 27.2 simulator): a key it holds nothing on holds nothing, and Hex's callout
    /// shows the others in the system's left-to-right order, the base under the thumb.
    func testAccentsMatchEachLanguage() {
        XCTAssertTrue(AccentCatalog.options(for: "s", uppercase: false, language: .german)!.contains("ß"))
        XCTAssertFalse(AccentCatalog.options(for: "u", uppercase: false, language: .german)!.contains("ü"))
        XCTAssertNil(AccentCatalog.options(for: "ü", uppercase: false, language: .german))
        XCTAssertNil(AccentCatalog.options(for: "z", uppercase: false, language: .german))
        XCTAssertEqual(AccentCatalog.options(for: "z", uppercase: false), ["z", "ź", "ž", "ż"])
        XCTAssertNil(AccentCatalog.options(for: "q", uppercase: false))
        // English's held I offers the dotless ı, İ in capitals; never a second I.
        let capitalI = AccentCatalog.options(for: "i", uppercase: true)!
        XCTAssertTrue(capitalI.contains("İ"))
        XCTAssertEqual(capitalI.filter { $0 == "I" }.count, 1)
        XCTAssertEqual(shownHolds("u", .english), ["ų", "ů", "ű", "ũ", "ü", "ú", "ù", "û", "ǔ", "ū"])
        XCTAssertEqual(shownHolds("a", .english), ["à", "á", "â", "ä", "ǎ", "æ", "ã", "å", "ā", "ă", "ą"])
        // The 123 and #+= pages: English's, with German's own quotes.
        XCTAssertEqual(AccentCatalog.options(for: "&", uppercase: false), ["&", "§"])
        XCTAssertNil(AccentCatalog.options(for: "#", uppercase: false))
        XCTAssertNil(AccentCatalog.options(for: "1", uppercase: false))
        XCTAssertEqual(AccentCatalog.options(for: "\"", uppercase: false, language: .german)?.dropFirst().first, "„")
    }

    /// Apple's key flicks over the docked iPad's keys (iPad mini, iPadOS 27.2): digits over row 1,
    /// @ # $ & * ( ) ' " over row 2 and % - + = / ; : over row 3 in English and German, the #+= page's characters over the 123 page's symbols, nothing on the
    /// two-symbol keys or the floating keyboard.
    func testDockedIPadKeysCarryApplesKeyFlicks() {
        func flicks(_ language: KeyboardLanguage, _ layer: KeyboardLayer = .letters, pad: KeyboardPadPlacement = .docked(.mini)) -> [String] {
            let layout = KeyboardLayout(width: 744, layer: layer, language: language, pad: pad)
            return (0..<3).map { row in
                layout.keys.filter { $0.row == row }.sorted { $0.frame.minX < $1.frame.minX }.compactMap(\.flick).joined()
            }
        }
        XCTAssertEqual(flicks(.english), ["1234567890", "@#$&*()'\"", "%-+=/;:"])
        XCTAssertEqual(flicks(.german), ["1234567890", "@#$&*()'\"", "%-+=/;:"])
        XCTAssertEqual(flicks(.english, .numbers), ["", "€£¥_^[]{}", "§|~…\\<>"])
        XCTAssertEqual(flicks(.english, .symbols), ["", "", ""])
        XCTAssertEqual(flicks(.english, pad: .floating), ["", "", ""])
        XCTAssertNil(KeyboardLayout(width: 744, layer: .letters, pad: .docked(.mini)).key(.character(","))?.flick)
    }

    /// English and Deutsch chosen together are Apple's bilingual English & German keyboard the
    /// same way (TestFlight build 128: Apple's "DE EN" on QWERTZ showed ten keys a row, Hex's
    /// Deutsch eleven). German leading on its QWERTZ: ten keys a row for both, ä ö ü and ß held
    /// right after their letters, as Apple's (iOS 27.2 and 26.5 simulators).
    func testEnglishAndGermanTypeOnTheFirstOnesKeys() {
        func layout(_ chosen: [KeyboardLanguage], _ current: KeyboardLanguage) -> KeyboardLanguage {
            KeyboardLanguageList.resolve(chosen: chosen, stored: current, automatic: .english).layout
        }
        XCTAssertEqual(layout([.german, .english], .english), .german, "English on German's keys")
        XCTAssertEqual(layout([.german, .english], .german), .german)
        XCTAssertEqual(layout([.english, .german], .german), .english, "Deutsch on English's keys")
        XCTAssertEqual(layout([.german], .german), .german)

        XCTAssertEqual(KeyboardLanguage.german.letterRows(.qwertz).map { $0.joined() }, ["qwertzuiop", "asdfghjkl", "yxcvbnm"])
        let holds = KeyboardLanguage.german.letterHolds(on: .qwertz)
        XCTAssertEqual(holds["a"], ["a", "ä", "à", "á", "â", "æ", "ã", "å", "ā"])
        XCTAssertEqual(holds["o"], ["o", "ö", "ô", "ò", "ó", "õ", "œ", "ø", "ō"])
        XCTAssertEqual(holds["u"], ["u", "ü", "û", "ù", "ú", "ū"])
        XCTAssertEqual(holds["s"], ["s", "ß", "ś", "š"])
    }

    /// With Switch dictation too on, while the keyboard switches between English and German,
    /// Automatic dictates in the one it shows; a language picked by hand or one keyboard
    /// language keeps dictation where it was. Off, from iOS 26 it never follows (TestFlight
    /// build 150: English speech came out as German with the keyboard on Deutsch); before
    /// iOS 26, which offers no switch, it follows unless the iPhone's language has no layout
    /// (Hebrew).
    func testAutomaticDictationFollowsTheKeyboardsLanguage() {
        let suite = "KeyboardLayoutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        settings.supportedDictationLanguages = ["en-US", "en-GB", "de-DE", "de-AT", "de-CH"]
        settings.automaticDictationLanguage = "en-US"
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["en-US"]), "Automatic keyboard")
        XCTAssertEqual(settings.effectiveDictationLanguage, "en-US")

        settings.keyboardLanguages = [.english, .german]
        settings.currentKeyboardLanguage = .german
        XCTAssertFalse(settings.dictationFollowsKeyboard, "off by default")
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["en-US"], region: "DE", osMajorVersion: 26), "off: Automatic stays")
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["en-US"], region: "DE", osMajorVersion: 27))
        XCTAssertEqual(settings.effectiveDictationLanguage, "en-US", "the keyboard on Deutsch, dictation still English")
        XCTAssertEqual(
            settings.keyboardDictationLanguage(preferred: ["en-US"], region: "DE", osMajorVersion: 18),
            "de-DE",
            "before iOS 26, which has no switch, it follows"
        )
        settings.dictationFollowsKeyboard = true
        settings.currentKeyboardLanguage = nil
        XCTAssertEqual(settings.keyboardDictationLanguage(preferred: ["en-US"]), "en-US", "the first until switched")
        settings.currentKeyboardLanguage = .german
        XCTAssertEqual(settings.keyboardDictationLanguage(preferred: ["en-US"], region: "DE"), "de-DE")
        XCTAssertEqual(settings.keyboardDictationLanguage(preferred: ["en-US", "de-CH"], region: "DE"), "de-CH", "the iPhone's German")
        settings.chooseDictationLanguage("de-AT")
        settings.chooseDictationLanguage(nil)
        XCTAssertEqual(
            settings.keyboardDictationLanguage(preferred: ["en-US"], region: "DE"),
            "de-AT",
            "the variant picked by hand survives a swipe away and back"
        )
        settings.currentKeyboardLanguage = .english
        XCTAssertEqual(settings.keyboardDictationLanguage(preferred: ["en-GB"]), "en-GB")

        settings.dictationLanguage = "de-AT"
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["en-US"]), "picked by hand")
        XCTAssertEqual(settings.effectiveDictationLanguage, "de-AT")
        settings.dictationLanguage = nil

        settings.keyboardLanguages = [.german]
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["en-US"]), "one language: nothing to follow")

        settings.keyboardLanguages = [.english, .german]
        settings.automaticDictationLanguage = "he-IL"
        settings.dictationFollowsKeyboard = false
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["he-IL"], osMajorVersion: 18), "Hebrew is dictated, never typed")
        XCTAssertNil(settings.keyboardDictationLanguage(preferred: ["he-IL"], osMajorVersion: 27))
        settings.dictationFollowsKeyboard = true
        XCTAssertEqual(settings.keyboardDictationLanguage(preferred: ["he-IL"]), "en-US", "Switch dictation too")
    }

    /// The languages read the one layout chosen before them, and write their first for an
    /// older build.
    func testLanguagesReadTheOneLayoutChosenBefore() {
        let suite = "KeyboardLayoutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.keyboardLanguages, [], "Automatic")
        defaults.set("de", forKey: "settings.keyboardLayout")
        XCTAssertEqual(settings.keyboardLanguages, [.german])
        settings.keyboardLanguages = [.english, .german, .english]
        XCTAssertEqual(settings.keyboardLanguages, [.english, .german])
        XCTAssertEqual(defaults.string(forKey: "settings.keyboardLayout"), "en")
        settings.keyboardLanguages = []
        XCTAssertEqual(settings.keyboardLanguages, [])
        XCTAssertNil(defaults.string(forKey: "settings.keyboardLayout"))
        XCTAssertFalse(settings.dictationFollowsKeyboard, "off by default")
    }

    func testSpellCheckUsesTheLayoutsLanguageOrNone() {
        XCTAssertEqual(KeyboardLanguage.german.spellCheckLanguage(available: ["de"]), "de")
        XCTAssertEqual(KeyboardLanguage.spellCheckLanguage(forDictation: "hu-HU", available: ["en_US", "hu"]), "hu")
        XCTAssertEqual(KeyboardLanguage.spellCheckLanguage(forDictation: "nl-NL", available: ["en_US", "nl"]), "nl")
        XCTAssertEqual(KeyboardLanguage.spellCheckLanguage(forDictation: "pl-PL", available: ["en_US", "pl"]), "pl")
        XCTAssertEqual(KeyboardLanguage.spellCheckLanguage(forDictation: "uk-UA", available: ["en_US", "uk_UA"]), "uk_UA")
        XCTAssertEqual(KeyboardLanguage.spellCheckLanguage(forDictation: "el-GR", available: ["en_US", "el"]), "el")
    }

    /// The input mode's language (`UIInputViewController.primaryLanguage`) is BCP 47 and
    /// supersedes the Info.plist's `mul`, so each layout names the language the host's
    /// spelling and autocorrection follow.
    func testEachLanguageNamesItsInputMode() {
        XCTAssertEqual(KeyboardLanguage.english.inputModeLanguage, "en-US")
        XCTAssertEqual(KeyboardLanguage.german.inputModeLanguage, "de-DE")
        XCTAssertEqual(
            Set(KeyboardLanguage.allCases.map(\.inputModeLanguage)).count,
            KeyboardLanguage.allCases.count,
            "one identifier each"
        )
    }

    // MARK: - Helpers

    // MARK: - iPad

    /// Every iPad keyboard Hex draws: docked on the three sizes either way up, and floating.
    private func padLayouts() -> [KeyboardLayout] {
        var layouts: [KeyboardLayout] = []
        let placements: [(CGFloat, KeyboardOrientation, KeyboardPadPlacement)] = [
            (744, .portrait, .docked(.mini)), (1133, .landscape, .docked(.mini)),
            (834, .portrait, .docked(.medium)), (1210, .landscape, .docked(.medium)),
            (1032, .portrait, .docked(.large)), (1376, .landscape, .docked(.large)),
            (320, .portrait, .floating),
        ]
        for (width, orientation, pad) in placements {
            for layer in layers {
                for field in fields {
                    for (globe, emoji) in [(true, true), (true, false), (false, true)] {
                        layouts.append(KeyboardLayout(
                            width: width, orientation: orientation, layer: layer, field: field,
                            showsGlobe: globe, showsEmoji: emoji, pad: pad
                        ))
                    }
                }
            }
            for language in KeyboardLanguage.allCases {
                layouts.append(KeyboardLayout(width: width, orientation: orientation, showsGlobe: true, language: language, pad: pad))
            }
        }
        return layouts
    }

    func testPadPlacementFollowsTheScreenAndTheKeyboardsWidth() {
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 744, height: 1133)), .mini)
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 1133, height: 744)), .mini)
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 834, height: 1210)), .medium)
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 820, height: 1180)), .medium)
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 1032, height: 1376)), .large)
        XCTAssertEqual(KeyboardPadSize.current(screenSize: CGSize(width: 1366, height: 1024)), .large)

        let portrait = CGSize(width: 834, height: 1210), turned = CGSize(width: 1210, height: 834)
        XCTAssertEqual(KeyboardPadPlacement.current(screenSize: portrait, keyboardWidth: 834), .docked(.medium))
        XCTAssertEqual(KeyboardPadPlacement.current(screenSize: portrait, keyboardWidth: 0), .docked(.medium))
        XCTAssertEqual(KeyboardPadPlacement.current(screenSize: turned, keyboardWidth: 320), .floating)
        XCTAssertEqual(KeyboardPadPlacement.orientation(screenSize: portrait, placement: .docked(.medium), keyboardWidth: 834), .portrait)
        XCTAssertEqual(KeyboardPadPlacement.orientation(screenSize: turned, placement: .docked(.medium), keyboardWidth: 1210), .landscape)
        XCTAssertEqual(KeyboardPadPlacement.orientation(screenSize: turned, placement: .docked(.medium)), .landscape)
        XCTAssertEqual(KeyboardPadPlacement.orientation(screenSize: turned, placement: .floating, keyboardWidth: 320), .portrait)
    }

    /// Apple's iPad keyboards beside Hex's in the same field (iPadOS 27.2 simulator: iPad mini
    /// A17 Pro, iPad Pro 11-inch and 13-inch M5), read off screenshots in screen points: the top
    /// of Apple's q, a, z and space rows, their keycaps' height, and their side inset and gap.
    /// iPadOS ends a third-party keyboard's view 20 pt above the screen's bottom.
    func testPadDockedRowsSitOnApplesRows() {
        let apple: [(KeyboardPadPlacement, KeyboardOrientation, CGSize, [CGFloat], CGFloat, CGFloat, CGFloat)] = [
            (.docked(.mini), .portrait, CGSize(width: 744, height: 1133), [856, 920.5, 985, 1049.5], 55.5, 6, 12),
            (.docked(.mini), .landscape, CGSize(width: 1133, height: 744), [382, 468, 553.5, 639.5], 74.75, 7, 14),
            (.docked(.medium), .portrait, CGSize(width: 834, height: 1210), [933, 997.5, 1062, 1126.5], 55.5, 9, 10),
            (.docked(.medium), .landscape, CGSize(width: 1210, height: 834), [472, 558, 643.5, 729.5], 73.75, 15, 14),
            (.docked(.large), .portrait, CGSize(width: 1032, height: 1376), [1086.5, 1154.5, 1222.5, 1291], 61.1, 3.5, 7),
            (.docked(.large), .landscape, CGSize(width: 1376, height: 1032), [665, 753, 841, 929], 79, 5, 10),
        ]
        for (pad, orientation, screen, tops, height, side, gap) in apple {
            let layout = KeyboardLayout(width: screen.width, orientation: orientation, showsGlobe: true, showsEmoji: true, pad: pad)
            let label = "\(pad) \(orientation)"
            let viewTop = screen.height - 20 - layout.totalHeight
            for (row, kind) in [KeyKind.character("q"), .character("a"), .character("z"), .space].enumerated() {
                let key = layout.key(kind)!.frame
                XCTAssertEqual(viewTop + key.minY, tops[row], accuracy: 0.34, "\(label) row \(row)")
                XCTAssertEqual(key.height, height, accuracy: 0.34, "\(label) row \(row)")
            }
            let q = layout.key(.character("q"))!.frame, w = layout.key(.character("w"))!.frame
            XCTAssertEqual(q.minX, side, accuracy: 0.001, label)
            XCTAssertEqual(w.minX - q.maxX, gap, accuracy: 0.001, label)
            XCTAssertEqual(layout.key(.delete)!.frame.maxX, screen.width - side, accuracy: 0.001, label)
            // The strip, Apple's 44 pt bar, under 44 pt kept clear for iPadOS's shortcut bar.
            XCTAssertEqual(layout.metrics.stripTop, 44, label)
            XCTAssertEqual(layout.stripFrame.height, 44, label)
            XCTAssertFalse(layout.showsBalloons, label)
            XCTAssertNil(layout.balloon(for: layout.key(.character("g"))!), label)
            XCTAssertEqual(KeyboardLayout.height(for: orientation, pad: pad), layout.totalHeight, label)
        }
    }

    /// Apple's floating keyboard (the same 320 pt on every iPad): 26 pt keycaps on a 54.3 pt
    /// pitch, 4 pt in, shift and delete 35.5 pt, 123 and return 73.5 pt with space 153 pt
    /// between, all in 271 pt under its 44 pt bar; Hex's strip takes the bar's place.
    /// The docked iPad's own rows against Apple's iPad mini keyboard (iPadOS 27.2 simulator,
    /// screenshots): every key's width and where each row starts, English and German,
    /// upright and turned. Hex's bottom row is Apple's with the Hex key where its dictation key
    /// is and emoji (when on) where its second 123 is.
    func testPadMiniRowsMatchApples() {
        struct Apple { let language: KeyboardLanguage; let orientation: KeyboardOrientation; let width: CGFloat
            let letter: CGFloat; let delete: CGFloat; let rowTwoX: CGFloat; let returnW: CGFloat; let shift: CGFloat; let rightShift: CGFloat; let bottom: [CGFloat] }
        let apple = [
            Apple(language: .english, orientation: .portrait, width: 744, letter: 54.5, delete: 67.5, rowTwoX: 32.5, returnW: 107.5, shift: 54.5, rightShift: 67.5, bottom: [57, 57, 57, 318, 91.5, 91.5]),
            Apple(language: .german, orientation: .portrait, width: 744, letter: 54.5, delete: 67.5, rowTwoX: 32.5, returnW: 107.5, shift: 54.5, rightShift: 67.5, bottom: [57, 57, 57, 318, 91.5, 91.5]),
            Apple(language: .english, orientation: .landscape, width: 1133, letter: 87.1, delete: 107.5, rowTwoX: 47.5, returnW: 168, shift: 87.1, rightShift: 107.5, bottom: [89, 89, 88.5, 502, 140, 140.5]),
            Apple(language: .german, orientation: .landscape, width: 1133, letter: 87.1, delete: 107.5, rowTwoX: 47.5, returnW: 168, shift: 87.1, rightShift: 107.5, bottom: [89, 89, 88.5, 502, 140, 140.5]),
        ]
        for a in apple {
            let layout = KeyboardLayout(width: a.width, orientation: a.orientation, showsGlobe: true, showsEmoji: true, language: a.language, pad: .docked(.mini))
            let label = "\(a.language) \(a.orientation)"
            let rows = (0..<4).map { r in layout.keys.filter { $0.row == r }.sorted { $0.frame.minX < $1.frame.minX } }
            XCTAssertEqual(layout.letterWidth, a.letter, accuracy: 0.5, label)
            XCTAssertEqual(rows[0].last?.kind, .delete, label)
            XCTAssertEqual(rows[0].last!.frame.width, a.delete, accuracy: 1, label)
            XCTAssertEqual(rows[1].first!.frame.minX, a.rowTwoX, accuracy: 0.75, label)
            XCTAssertEqual(rows[1].last?.kind, .returnKey, label)
            XCTAssertEqual(rows[1].last!.frame.width, a.returnW, accuracy: 1, label)
            XCTAssertEqual(rows[2].first?.kind, .shift, label)
            XCTAssertEqual(rows[2].last?.kind, .shift, label)
            XCTAssertEqual(rows[2].first!.frame.width, a.shift, accuracy: 0.75, label)
            XCTAssertEqual(rows[2].last!.frame.width, a.rightShift, accuracy: 1, label)
            XCTAssertEqual(rows[2].count, 11, label)
            XCTAssertEqual(rows[3].map(\.kind), [.globe, .layerSwitch(.numbers), .hex, .space, .emoji, .dismiss], label)
            for (key, width) in zip(rows[3], a.bottom) { XCTAssertEqual(key.frame.width, width, accuracy: 1, "\(label) \(key.label)") }
            XCTAssertNil(layout.key(.hex).flatMap { $0.row < 0 ? $0 : nil }, "no Hex key in the strip: \(label)")
            XCTAssertEqual(layout.stripFrame.width, layout.stripBarFrame.width, label)
        }
        // German on an iPad is QWERTZ without ü ö ä, held on u o a.
        let german = KeyboardLayout(width: 744, language: .german, pad: .docked(.mini))
        XCTAssertEqual(german.letters, .qwertz)
        XCTAssertNil(german.key(.character("ü")))
        XCTAssertEqual(german.keys.filter { $0.row == 2 }.compactMap(\.character), ["y", "x", "c", "v", "b", "n", "m", ",", "."])
        XCTAssertEqual(AccentCatalog.options(for: "u", uppercase: false, language: .german, letters: german.letters)?.dropFirst().first, "ü")
        let english = KeyboardLayout(width: 744, pad: .docked(.mini))
        XCTAssertEqual(english.key(.character(","))?.shifted, "!")
        XCTAssertEqual(english.key(.character("."))?.shifted, "?")
        // The 123 and #+= pages: digits and delete, Apple's nine symbols and return, a page key
        // either side of row 3; ABC where 123 was.
        let numbers = KeyboardLayout(width: 744, layer: .numbers, showsGlobe: true, pad: .docked(.mini))
        XCTAssertEqual(numbers.keys.filter { $0.row == 1 }.compactMap(\.character), ["@", "#", "$", "&", "*", "(", ")", "'", "\""])
        XCTAssertEqual(numbers.keys.filter { $0.row == 2 && $0.kind == .layerSwitch(.symbols) }.count, 2)
        let symbols = KeyboardLayout(width: 744, layer: .symbols, showsGlobe: true, pad: .docked(.mini))
        XCTAssertEqual(symbols.keys.filter { $0.row == 1 }.compactMap(\.character), ["€", "£", "¥", "_", "^", "[", "]", "{", "}"])
        XCTAssertEqual(symbols.keys.filter { $0.row == 3 && $0.kind == .layerSwitch(.letters) }.count, 2)
        // Settings › Keyboard › Number row is iPhone only: on an iPad, docked or floating, nothing changes.
        for (width, orientation, pad) in [(744.0, KeyboardOrientation.portrait, KeyboardPadPlacement.docked(.mini)), (1376, .landscape, .docked(.large)), (320, .portrait, .floating)] {
            XCTAssertEqual(
                KeyboardLayout(width: width, orientation: orientation, showsGlobe: true, pad: pad, numberRow: true),
                KeyboardLayout(width: width, orientation: orientation, showsGlobe: true, pad: pad),
                "\(pad)"
            )
        }
        // Every language's rows fit the mini, upright and turned, and the 11- and 13-inch use them.
        for language in KeyboardLanguage.allCases {
            for letters in language.letterLayouts {
                for (width, orientation, pad) in [(744.0, KeyboardOrientation.portrait, KeyboardPadPlacement.docked(.mini)), (1133, .landscape, .docked(.mini)), (834, .portrait, .docked(.medium)), (1376, .landscape, .docked(.large))] {
                    let layout = KeyboardLayout(width: width, orientation: orientation, showsGlobe: true, language: language, letters: letters, pad: pad)
                    let label = "\(language) \(letters) \(width)"
                    for row in 0..<4 {
                        let keys = layout.keys.filter { $0.row == row }.sorted { $0.frame.minX < $1.frame.minX }
                        XCTAssertEqual(keys.last!.frame.maxX, width - layout.metrics.side, accuracy: 0.01, "\(label) row \(row)")
                        XCTAssertGreaterThanOrEqual(keys.first!.frame.minX, layout.metrics.side - 0.01, "\(label) row \(row)")
                        for (l, r) in zip(keys, keys.dropFirst()) { XCTAssertEqual(r.frame.minX - l.frame.maxX, layout.metrics.gap, accuracy: 0.01, "\(label) row \(row)") }
                        XCTAssertTrue(keys.allSatisfy { $0.frame.width >= layout.letterWidth - 0.01 }, "\(label) row \(row)")
                    }
                }
            }
        }
    }

    /// Docked on an iPad a held key's accents sit in Apple's cells (30 to 46.5 pt, 53 pt tall),
    /// two rows once there are more than five, the key's own option nearest the key and first
    /// picked, every menu inside the keyboard; floating and on an iPhone, cells stay key-wide.
    func testPadAccentMenusUseApplesCellsInsideTheKeyboard() {
        let cells: [(CGFloat, KeyboardOrientation, KeyboardPadPlacement, CGFloat)] = [
            (744, .portrait, .docked(.mini), 30), (1133, .landscape, .docked(.mini), 46.5),
            (834, .portrait, .docked(.medium), 31), (1210, .landscape, .docked(.medium), 43.5),
            (1032, .portrait, .docked(.large), 34.5), (1376, .landscape, .docked(.large), 45.5),
        ]
        for (width, orientation, pad, cell) in cells {
            let layout = KeyboardLayout(width: width, orientation: orientation, pad: pad)
            XCTAssertEqual(layout.metrics.accentCellWidth, cell, "\(pad) \(orientation)")
            let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight).insetBy(dx: -0.01, dy: -0.01)
            for ch in ["e", "a", "i", "o", "u", "n", "c", "s", "z", "p", "q"] {
                guard let key = layout.key(.character(ch)), let options = AccentCatalog.options(for: ch, uppercase: false) else { continue }
                let arrangement = AccentMenu.padArrangement(options, opensLeft: key.frame.midX > width * 0.52)
                let menu = AccentMenu.build(for: key.frame, arrangement: arrangement, in: width, cellWidth: cell, cellHeight: AccentMenu.padCellHeight)
                let label = "\(pad) \(orientation) \(ch)"
                XCTAssertTrue(bounds.contains(menu.bubbleFrame), "\(label): \(menu.bubbleFrame)")
                XCTAssertEqual(menu.selectedOption, ch, label)
                XCTAssertEqual(menu.cellFrames.first?.width ?? 0, cell, accuracy: 0.001, label)
                XCTAssertEqual(menu.cellFrames.first?.height, AccentMenu.padCellHeight, label)
                XCTAssertEqual(arrangement.rows.count, options.count > 5 ? 2 : 1, label)
                XCTAssertEqual(menu.cellFrames[menu.selectedIndex].midX, key.frame.midX, accuracy: cell, label)
            }
        }
        XCTAssertNil(KeyboardLayout(width: 320, pad: .floating).metrics.accentCellWidth)
        XCTAssertNil(KeyboardLayout(width: 402).metrics.accentCellWidth)
        XCTAssertEqual(
            AccentMenu.padArrangement(["e", "è", "é", "ê", "ë", "ē", "ė", "ę", "ě"], opensLeft: false),
            AccentArrangement(rows: [["ē", "ė", "ę", "ě"], ["e", "è", "é", "ê", "ë"]], baseRow: 1, baseColumn: 0)
        )
    }

    func testPadFloatingIsApplesFloatingKeyboard() {
        let layout = KeyboardLayout(width: 320, showsGlobe: false, pad: .floating)
        XCTAssertEqual(layout.totalHeight, 271, accuracy: 0.01)
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, pad: .floating), layout.totalHeight)
        let q = layout.key(.character("q"))!.frame
        XCTAssertEqual(q.minX, 4, accuracy: 0.001)
        XCTAssertEqual(q.width, 25.8, accuracy: 0.001)
        XCTAssertEqual(q.height, 38.25, accuracy: 0.001)
        XCTAssertEqual(layout.key(.character("a"))!.frame.minY - q.minY, 54.33, accuracy: 0.01)
        XCTAssertEqual(layout.key(.shift)!.frame.width, 35.5, accuracy: 0.1)
        XCTAssertEqual(layout.key(.delete)!.frame.width, 35.5, accuracy: 0.1)
        XCTAssertEqual(layout.key(.layerSwitch(.numbers))!.frame.width, 73.5, accuracy: 0.5)
        XCTAssertEqual(layout.key(.space)!.frame.width, 153, accuracy: 0.5)
        XCTAssertEqual(layout.key(.returnKey)!.frame.width, 73.5, accuracy: 0.5)
        XCTAssertEqual(layout.stripFrame.minY, 0)
        XCTAssertEqual(layout.stripFrame.height, 44)
        XCTAssertNil(layout.key(.dismiss))
        XCTAssertTrue(layout.showsBalloons)
    }

    /// Docked on an iPad the bottom row ends in Apple's hide-keyboard key, one letter wide, on
    /// every page and field; floating and on an iPhone there is none.
    func testHideKeyboardKeyEndsTheDockedIPadsBottomRow() {
        for layout in padLayouts() {
            let dismiss = layout.key(.dismiss)
            guard layout.metrics.pad?.isDocked == true else {
                XCTAssertNil(dismiss, describe(layout))
                continue
            }
            guard let key = dismiss?.frame else {
                XCTFail("no hide-keyboard key: \(describe(layout))")
                continue
            }
            XCTAssertEqual(key.maxX, layout.width - layout.metrics.side, accuracy: 0.001, describe(layout))
            XCTAssertEqual(key.width, (layout.orientation == .landscape ? 1.61 : 1.679) * (layout.width - 2 * layout.metrics.side - 10 * layout.metrics.gap) / 11.236, accuracy: 0.001, describe(layout))
            XCTAssertEqual(layout.keys.filter { $0.row == 3 }.max { $0.frame.maxX < $1.frame.maxX }?.kind, .dismiss, describe(layout))
        }
        for layout in everyPortraitLayout() + landscapeLayouts() {
            XCTAssertNil(layout.key(.dismiss), describe(layout))
            XCTAssertNil(layout.metrics.pad, describe(layout))
        }
        XCTAssertEqual(KeyboardLayout(width: 402).metrics, KeyboardMetrics.portrait.withAppleBar())
    }

    func testPadTargetsTileTheKeyAreaAndKeycapsNeverOverlap() {
        for layout in padLayouts() {
            let area = layout.touchAreaFrame
            var rowTop = area.minY
            for row in 0..<4 {
                let targets = layout.keys.filter { $0.row == row }.sorted { $0.hitFrame.minX < $1.hitFrame.minX }
                    .filter { !($0.kind == .emoji && row == 3) }.map(\.hitFrame)
                XCTAssertEqual(targets.first?.minX, 0, describe(layout))
                XCTAssertEqual(targets.last?.maxX, layout.width, describe(layout))
                for target in targets { XCTAssertEqual(target.minY, rowTop, accuracy: 0.0001, "\(describe(layout)) row \(row)") }
                rowTop = targets[0].maxY
            }
            XCTAssertEqual(rowTop, area.maxY, accuracy: 0.0001, describe(layout))
            let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight).insetBy(dx: -0.001, dy: -0.001)
            for (i, a) in layout.keys.enumerated() {
                // Apple's emoji key takes only the middle of its keycap (`testEmojiKeyTakesOnlyTheMiddleOfItsKeycapAsApplesDoes`).
                if a.kind != .emoji {
                    XCTAssertTrue(a.hitFrame.insetBy(dx: -0.001, dy: -0.001).contains(a.frame), "\(describe(layout)) \(a.label)")
                }
                XCTAssertTrue(bounds.contains(a.frame), "\(describe(layout)) \(a.label)")
                for b in layout.keys[(i + 1)...] {
                    XCTAssertFalse(a.frame.intersects(b.frame), "\(describe(layout)) \(a.label) × \(b.label)")
                }
            }
            // Nothing of Hex's in the room kept clear above a docked strip.
            if layout.metrics.pad?.isDocked == true {
                XCTAssertTrue(layout.keys.allSatisfy { $0.hitFrame.minY >= KeyboardMetrics.padClearance }, describe(layout))
            }
        }
    }

    // MARK: - Number row (Settings › Keyboard › Number row)

    private func assertSameRect(_ a: CGRect, _ b: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.0001, "\(message): \(a) vs \(b)", file: file, line: line)
        }
    }

    /// Each keyboard with the number row on and off, and its 123 page with the row on.
    private func numberRowLayouts() -> [(on: KeyboardLayout, off: KeyboardLayout, numbers: KeyboardLayout)] {
        var pairs: [(KeyboardLayout, KeyboardLayout, KeyboardLayout)] = []
        func pair(_ layer: KeyboardLayer = .letters, _ make: (Bool, KeyboardLayer) -> KeyboardLayout) {
            pairs.append((make(true, layer), make(false, layer), make(true, .numbers)))
        }
        for width in portraitWidths {
            for layer in layers {
                for size in [KeyboardPhoneSize.regular, .large, .homeButton] {
                    pair(layer) { KeyboardLayout(width: width, layer: $1, showsEmoji: true, phoneSize: size, numberRow: $0) }
                }
                pair(layer) { KeyboardLayout(width: width, layer: $1, field: .email, showsGlobe: true, numberRow: $0) }
            }
            for language in KeyboardLanguage.allCases {
                pair { KeyboardLayout(width: width, layer: $1, language: language, numberRow: $0) }
                for letters in language.letterLayouts.dropFirst() {
                    pair { KeyboardLayout(width: width, layer: $1, language: language, letters: letters, numberRow: $0) }
                }
            }
        }
        for layer in layers {
            pair(layer) { KeyboardLayout(width: 874, orientation: .landscape, layer: $1, horizontalInset: 62, numberRow: $0) }
            pair(layer) { KeyboardLayout(width: 667, orientation: .landscape, layer: $1, phoneSize: .homeButton, numberRow: $0) }
        }
        return pairs
    }

    /// Off (the default) the number row changes nothing, and an iPad never gets one yet.
    func testNumberRowOffLeavesEveryKeyOnApplesRows() {
        for width in portraitWidths {
            XCTAssertEqual(KeyboardLayout(width: width, numberRow: false), KeyboardLayout(width: width))
            XCTAssertEqual(KeyboardLayout(width: width, numberRow: false).totalHeight, 247)
        }
        XCTAssertEqual(KeyboardMetrics.for(.portrait).numberRowHeight, 0)
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, numberRow: false), 247)
        for placement in [KeyboardPadPlacement.docked(.mini), .docked(.large), .floating] {
            let width: CGFloat = placement == .floating ? 320 : 744
            XCTAssertEqual(
                KeyboardLayout(width: width, pad: placement, numberRow: true),
                KeyboardLayout(width: width, pad: placement),
                "\(placement)"
            )
        }
    }

    /// On, 1 to 0 sit above row 1 on the 123 page's digit columns, 0.85 of a letter row's pitch
    /// tall with the row gap under them: the keyboard grows upward by that pitch (45.05 pt on a
    /// 17 Pro, 34 pt turned) and every other key keeps its place counted from the bottom, which
    /// is where iOS keeps a keyboard, so the strip moves up with the keyboard's top.
    func testNumberRowGrowsTheKeyboardUpwardAndLeavesEveryOtherKeyInPlace() {
        XCTAssertEqual(KeyboardLayout.height(for: .portrait, numberRow: true), 247 + 0.85 * 53, accuracy: 0.001)
        XCTAssertEqual(KeyboardLayout.height(for: .landscape, numberRow: true), 200 + 34, accuracy: 0.001)
        XCTAssertEqual(KeyboardMetrics.for(.portrait, numberRow: true).numberRowHeight, 0.85 * 53 - 11, accuracy: 0.001)
        for (on, off, numbers) in numberRowLayouts() {
            let m = on.metrics
            let pitch = KeyboardMetrics.numberRowPitchRatio * (m.keyHeight + m.rowGap)
            XCTAssertTrue(on.hasNumberRow, describe(on))
            XCTAssertFalse(off.hasNumberRow, describe(off))
            XCTAssertEqual(on.totalHeight - off.totalHeight, pitch, accuracy: 0.001, describe(on))
            XCTAssertEqual(m.numberRowPitch, pitch, accuracy: 0.001, describe(on))
            XCTAssertEqual(on.stripFrame, off.stripFrame, describe(on))
            let others = on.keys.filter { !$0.isNumberRow }
            XCTAssertEqual(others.count, off.keys.count, describe(on))
            for (a, b) in zip(others, off.keys) {
                XCTAssertEqual(a.kind, b.kind, describe(on))
                let shift = b.row < 0 ? 0 : pitch
                assertSameRect(a.frame, b.frame.offsetBy(dx: 0, dy: shift), "\(describe(on)) \(a.label)")
                if b.row > 0 { assertSameRect(a.hitFrame, b.hitFrame.offsetBy(dx: 0, dy: shift), "\(describe(on)) \(a.label)") }
            }

            let digits = on.keys.filter(\.isNumberRow)
            guard on.layer != .numbers else {
                XCTAssertTrue(digits.isEmpty, "the 123 page's own row 1 is the digits: \(describe(on))")
                continue
            }
            XCTAssertEqual(digits.map(\.label), KeyboardLayout.numberRowDigits, describe(on))
            XCTAssertEqual(digits.map(\.kind), KeyboardLayout.numberRowDigits.map { .character($0) }, describe(on))
            for key in digits {
                XCTAssertEqual(key.frame.minY, m.stripArea, accuracy: 0.001, describe(on))
                XCTAssertEqual(key.frame.height, m.numberRowHeight, accuracy: 0.001, describe(on))
            }
            // Same widths and gaps as the 123 page's digits (row 1's letter columns), and the 123
            // page keeps the keyboard's height.
            XCTAssertEqual(numbers.totalHeight, on.totalHeight, accuracy: 0.001, describe(on))
            let numberDigits = numbers.keys.filter { $0.row == 0 }
            XCTAssertEqual(digits.map(\.frame.minX), numberDigits.map(\.frame.minX), describe(on))
            XCTAssertEqual(digits.map(\.frame.width), numberDigits.map(\.frame.width), describe(on))
        }
    }

    /// The gap between rows 3 and 4 is the space bar's only across its width (row 3's keys whose
    /// middle is over the space bar end at their keycaps); over 123, emoji, return and the rest it
    /// splits, so a tap just under m or delete above return stays m or delete (a low m sent
    /// return in Ryan's logged taps). English and the number row.
    func testTheGapAboveRowFourIsTheSpaceBarsOnlyOverTheSpaceBar() {
        let layouts = [
            KeyboardLayout(width: 402), KeyboardLayout(width: 440, phoneSize: .large),
            KeyboardLayout(width: 375, showsGlobe: true, phoneSize: .homeButton),
            KeyboardLayout(width: 874, orientation: .landscape, horizontalInset: 62),
            KeyboardLayout(width: 402, numberRow: true),
        ]
        for layout in layouts {
            let space = layout.key(.space)!
            for key in layout.keys where key.row == 2 {
                let below = CGPoint(x: key.frame.midX, y: key.frame.maxY + 1)
                let overSpace = key.frame.midX > space.frame.minX && key.frame.midX < space.frame.maxX
                XCTAssertEqual(layout.hitTest(below)?.kind, overSpace ? .space : key.kind, "\(describe(layout)) under \(key.label)")
            }
            let gap = CGPoint(x: space.frame.midX, y: space.frame.minY - 1)
            XCTAssertEqual(layout.hitTest(gap)?.kind, .space, describe(layout))
            XCTAssertEqual(layout.hitTest(CGPoint(x: space.frame.midX, y: space.frame.minY - layout.metrics.rowGap + 0.5))?.kind, .space, describe(layout))
        }
        let pro = KeyboardLayout(width: 402)
        let m = pro.key(.character("m"))!
        XCTAssertEqual(pro.hitTest(CGPoint(x: m.frame.midX, y: m.frame.maxY + 1))?.kind, .character("m"), "above return")
    }

    /// With the number row the touch targets still tile the keys with no gaps: the digits take
    /// the gap under the strip, as row 1 did, and row 1 starts halfway down the gap under them.
    /// On the 123 page the band stays (the keyboard keeps its height) and its row 1, the same
    /// digits, reaches up through it, so a tap where a digit was types that digit.
    func testNumberRowTargetsTileAndThe123PageReachesUpThroughItsBand() {
        var generator = SystemRandomNumberGenerator()
        for (layout, _, _) in numberRowLayouts() {
            let area = layout.touchAreaFrame
            XCTAssertEqual(area.minY, layout.metrics.stripArea - layout.rowOneReach, accuracy: 0.001, describe(layout))
            let top = layout.hasNumberRow && layout.layer != .numbers ? KeyboardLayout.numberRowIndex : 0
            for key in layout.keys where key.row == top {
                XCTAssertEqual(key.hitFrame.minY, area.minY, accuracy: 0.001, "\(describe(layout)) \(key.label)")
            }
            for key in layout.keys where key.isNumberRow {
                let rowOne = layout.keys.first { $0.row == 0 }!
                XCTAssertEqual(key.hitFrame.maxY, rowOne.frame.minY - layout.metrics.rowGap / 2, accuracy: 0.001, describe(layout))
                XCTAssertGreaterThanOrEqual(key.hitFrame.height, 0.8 * (layout.metrics.keyHeight + layout.metrics.rowGap) - 0.01, describe(layout))
                XCTAssertEqual(layout.balloon(for: key) == nil, !layout.showsBalloons, describe(layout))
            }
            for _ in 0..<300 {
                let point = CGPoint(
                    x: CGFloat.random(in: 0..<layout.width, using: &generator),
                    y: CGFloat.random(in: area.minY..<area.maxY, using: &generator)
                )
                let hits = layout.keys.filter { $0.takes(point) }
                let emoji = layout.key(.emoji)
                let inEmojiMargin = emoji.map { $0.row == 3 && !$0.hitFrame.contains(point) && point.y >= $0.frame.minY - layout.metrics.rowGap / 2
                    && point.x >= $0.frame.minX - layout.metrics.gap / 2 && point.x < $0.frame.maxX + layout.metrics.gap / 2 } ?? false
                if !inEmojiMargin {
                    XCTAssertEqual(hits.count, 1, "\(describe(layout)) at \(point): \(hits.map(\.label))")
                } else {
                    XCTAssertLessThanOrEqual(hits.count, 1, "\(describe(layout)) at \(point)")
                }
            }
            if layout.layer == .numbers {
                let three = layout.key(.character("3"))!
                let band = CGPoint(x: three.frame.midX, y: layout.metrics.stripArea + layout.metrics.numberRowHeight / 2)
                XCTAssertEqual(layout.hitTest(band)?.kind, .character("3"), describe(layout))
            }
            for (i, a) in layout.keys.enumerated() {
                if a.kind != .emoji {
                    XCTAssertTrue(a.hitFrame.insetBy(dx: -0.001, dy: -0.001).contains(a.frame), "\(describe(layout)) \(a.label)")
                }
                for b in layout.keys[(i + 1)...] {
                    XCTAssertFalse(a.frame.intersects(b.frame), "\(describe(layout)) \(a.label) × \(b.label)")
                }
            }
        }
    }

    /// Where iOS gives the keyboard less room than it asked for, the number row shrinks with the
    /// other rows, under the same strip, and everything still fits.
    func testNumberRowFitsAShorterViewWithTheOtherRows() {
        for orientation in [KeyboardOrientation.portrait, .landscape] {
            for size in [KeyboardPhoneSize.regular, .large, .homeButton] {
                let width: CGFloat = orientation == .portrait ? 393 : 852
                let full = KeyboardLayout(width: width, orientation: orientation, showsEmoji: true, phoneSize: size, numberRow: true)
                XCTAssertEqual(KeyboardLayout(width: width, orientation: orientation, showsEmoji: true, phoneSize: size, numberRow: true, availableHeight: full.totalHeight), full)
                let height = full.totalHeight - 20
                let short = KeyboardLayout(width: width, orientation: orientation, showsEmoji: true, phoneSize: size, numberRow: true, availableHeight: height)
                XCTAssertEqual(short.totalHeight, height, accuracy: 0.01, "\(size) \(orientation)")
                XCTAssertEqual(short.stripFrame.height, full.stripFrame.height, "the compact bar stays whole")
                XCTAssertEqual(short.key(.character("1"))?.frame.minY, full.key(.character("1"))?.frame.minY)
                XCTAssertLessThan(short.metrics.numberRowHeight, full.metrics.numberRowHeight)
                XCTAssertEqual(
                    short.metrics.numberRowHeight / short.metrics.keyHeight,
                    full.metrics.numberRowHeight / full.metrics.keyHeight, accuracy: 0.001
                )
                for key in short.keys where key.row != -1 {
                    XCTAssertLessThanOrEqual(key.frame.maxY, height + 0.01, "\(size) \(key.label)")
                }
                XCTAssertEqual(short.key(.space)?.hitFrame.maxY ?? 0, height, accuracy: 0.01)
            }
        }
    }

    private func landscapeLayouts() -> [KeyboardLayout] {
        [
            KeyboardLayout(width: 667, orientation: .landscape),
            KeyboardLayout(width: 852, orientation: .landscape, layer: .numbers),
            KeyboardLayout(width: 956, orientation: .landscape, field: .email, horizontalInset: 60),
        ] + KeyboardLanguage.allCases.flatMap { language in
            [
                KeyboardLayout(width: 667, orientation: .landscape, language: language),
                KeyboardLayout(width: 956, orientation: .landscape, showsGlobe: true, horizontalInset: 60, language: language),
            ]
        }
    }

    private func letters(_ layout: KeyboardLayout, row: Int) -> [String] {
        layout.keys.filter { $0.row == row && $0.character != nil }
            .sorted { $0.frame.minX < $1.frame.minX }
            .compactMap(\.character)
    }

    private func bottomRow(_ layout: KeyboardLayout) -> [KeyKind] {
        layout.keys.filter { $0.row == 3 }.sorted { $0.frame.minX < $1.frame.minX }.map(\.kind)
    }

    // MARK: - Backdrop

    /// Hex draws its backdrop only over an earlier Hex keyboard that iOS never took off screen
    /// in the same field: the one case where iOS leaves Apple's keyboard under a third-party
    /// one (a field with an accessory view that takes focus as its screen appears, opened with
    /// Hex, then Hex, Apple's keyboard, Hex; iOS 27.0 and 27.2 simulators). Everywhere else
    /// the keyboard is clear, so it is the colour of iOS's glass panel on any background.
    func testBackdropShowsOnlyOverAnEarlierKeyboardLeftOnScreen() {
        let field = UUID(), other = UUID()
        var keyboards = KeyboardsOnScreen()
        XCTAssertFalse(keyboards.isOverAnother(1), "not on screen")

        // A field opens with Hex: one keyboard, clear.
        keyboards.appeared(1, in: field)
        XCTAssertFalse(keyboards.isOverAnother(1))

        // Dismissed and opened again (iOS says it disappeared, then makes a new one): clear.
        keyboards.disappeared(1)
        keyboards.appeared(2, in: field)
        XCTAssertFalse(keyboards.isOverAnother(2))
        XCTAssertEqual(keyboards.count, 1)

        // Switched to Apple's keyboard and back where iOS never says the first one disappeared:
        // the new keyboard is over it, and the old one under it is superseded so it retires.
        keyboards.appeared(3, in: field)
        XCTAssertTrue(keyboards.isOverAnother(3))
        XCTAssertFalse(keyboards.isOverAnother(2))
        XCTAssertTrue(keyboards.isSuperseded(2))
        XCTAssertFalse(keyboards.isSuperseded(3))
        // Again: over both, and both earlier ones are superseded while another field's is not.
        keyboards.appeared(4, in: field)
        keyboards.appeared(9, in: other)
        XCTAssertTrue(keyboards.isOverAnother(4))
        XCTAssertTrue(keyboards.isOverAnother(3))
        XCTAssertTrue(keyboards.isSuperseded(2))
        XCTAssertTrue(keyboards.isSuperseded(3))
        XCTAssertFalse(keyboards.isSuperseded(4))
        XCTAssertFalse(keyboards.isSuperseded(9))
        keyboards.disappeared(9)

        // If the newest keyboard in that field disappears without iOS dismissing the earlier one,
        // the one directly under it is no longer superseded and can restore its surface.
        keyboards.disappeared(4)
        XCTAssertFalse(keyboards.isSuperseded(3))
        XCTAssertTrue(keyboards.isOverAnother(3))
        XCTAssertTrue(keyboards.isSuperseded(2))
        keyboards.disappeared(3)
        XCTAssertFalse(keyboards.isSuperseded(2))
        XCTAssertFalse(keyboards.isOverAnother(2))

        // The app closes and iOS frees them all: the next keyboard is clear again.
        keyboards.disappeared(2)
        keyboards.appeared(5, in: other)
        XCTAssertFalse(keyboards.isOverAnother(5))
    }

    func testSharedCaptureOwnershipProtectsActiveOwnerFromStaleKeyboards() {
        var ownership = KeyboardCaptureOwnership()
        XCTAssertTrue(ownership.canAcquire(by: 1))
        ownership.acquireIdle(by: 1)
        XCTAssertEqual(ownership.owner, 1)
        XCTAssertFalse(ownership.isCapturing)

        // A second keyboard appears (unnamed field, so 1 was not retired) and starts recording.
        XCTAssertTrue(ownership.canAcquire(by: 2))
        ownership.beginCapture(by: 2)
        XCTAssertEqual(ownership.owner, 2)
        XCTAssertTrue(ownership.isCapturing)
        XCTAssertFalse(ownership.canAcquire(by: 3), "an idle preload must not steal an active capture")

        // Stale keyboard 1 hiding, receiving a memory warning, seeing termination, or deallocating
        // must not park or tear down keyboard 2's active capture.
        XCTAssertFalse(ownership.park(by: 1))
        XCTAssertFalse(ownership.evictForMemoryWarning(by: 1))
        XCTAssertFalse(ownership.dropTerminated(by: 1))
        XCTAssertFalse(ownership.ownerDidDeinit(1))
        XCTAssertEqual(ownership.owner, 2)
        XCTAssertTrue(ownership.isCapturing)
        // Nor does a memory warning on the recording owner itself evict while capturing.
        XCTAssertFalse(ownership.evictForMemoryWarning(by: 2))

        // Once 2 finishes recording and stays idle on screen, 1 still cannot evict, while 2 can
        // park it; once parked (unowned), any idle controller's memory warning may evict it.
        ownership.endCapture(by: 2)
        XCTAssertFalse(ownership.isCapturing)
        XCTAssertFalse(ownership.evictForMemoryWarning(by: 1))
        XCTAssertTrue(ownership.park(by: 2))
        XCTAssertNil(ownership.owner)
        XCTAssertTrue(ownership.evictForMemoryWarning(by: 1))
        XCTAssertFalse(ownership.hasSharedCapture)

        // If iOS frees the owning controller without viewWillDisappear, ownerDidDeinit parks it.
        ownership.acquireIdle(by: 4)
        XCTAssertTrue(ownership.ownerDidDeinit(4))
        XCTAssertNil(ownership.owner)
        XCTAssertTrue(ownership.hasSharedCapture)
    }

    /// A keyboard still on screen in another field (another app's) is not under this one. A
    /// field UIKit hasn't named yet might be the same one, so the doubt covers until it is.
    func testBackdropFollowsTheFieldEachKeyboardIsIn() {
        let field = UUID(), other = UUID()
        var keyboards = KeyboardsOnScreen()
        keyboards.appeared(1, in: other)
        keyboards.appeared(2, in: field)
        XCTAssertFalse(keyboards.isOverAnother(2), "another field")

        keyboards.appeared(3, in: nil)
        XCTAssertTrue(keyboards.isOverAnother(3), "unnamed: it may be over either")
        keyboards.moved(3, to: UUID())
        XCTAssertFalse(keyboards.isOverAnother(3), "named, and a field of its own")
        keyboards.moved(3, to: field)
        XCTAssertTrue(keyboards.isOverAnother(3), "the same field as 2")

        // An earlier keyboard iOS hasn't named counts as under every later one.
        var unnamed = KeyboardsOnScreen()
        unnamed.appeared(1, in: nil)
        unnamed.appeared(2, in: field)
        XCTAssertTrue(unnamed.isOverAnother(2))
        unnamed.moved(1, to: other)
        XCTAssertFalse(unnamed.isOverAnother(2))
        unnamed.moved(9, to: field)
        XCTAssertEqual(unnamed.count, 2, "a keyboard off screen isn't added by its field")

        // A keyboard that appears again goes to the top.
        var again = KeyboardsOnScreen()
        again.appeared(1, in: field)
        again.appeared(2, in: field)
        again.appeared(1, in: field)
        XCTAssertTrue(again.isOverAnother(1))
        XCTAssertFalse(again.isOverAnother(2))
    }

    /// Where it shows, the backdrop is a blurred material in the keyboard's own appearance,
    /// not a fixed colour: a layout iOS leaves behind the keyboard has no shapes through it
    /// (TestFlight build 56, iOS 27.0.1; iOS 27.0 and 27.2 simulators). Only the dark one is
    /// shaded, and never opaque.
    func testBackdropIsAThinMaterialInLightAndDark() {
        XCTAssertEqual(KeyboardBackdropView.blurStyle(isDark: false), .systemUltraThinMaterialLight)
        XCTAssertEqual(KeyboardBackdropView.blurStyle(isDark: true), .systemUltraThinMaterialDark)
        XCTAssertEqual(KeyboardBackdropView.shadeAlpha(isDark: false), 0)
        XCTAssertGreaterThan(KeyboardBackdropView.shadeAlpha(isDark: true), 0)
        XCTAssertLessThan(KeyboardBackdropView.shadeAlpha(isDark: true), 0.5)
    }

    /// Every keycap sits on the backdrop on every iPhone width, and so do the strip's Hex mark
    /// and the middle of each suggestion slot on the words' line, so nothing behind the
    /// keyboard shows through a key or a word.
    func testBackdropCoversEveryKeycapAndTheStripsLine() {
        for width in portraitWidths {
            let layout = KeyboardLayout(width: width)
            let outline = KeyboardBackdropView.outline(in: CGRect(x: 0, y: 0, width: width, height: layout.totalHeight))
            for key in layout.keys where key.row >= 0 {
                let frame = key.frame.insetBy(dx: 0.01, dy: 0.01)
                for corner in [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                               CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)] {
                    XCTAssertTrue(outline.contains(corner), "width \(width) key \(key.kind) corner \(corner)")
                }
            }
            let line = layout.metrics.stripTop + layout.metrics.stripTextCenter
            let hex = layout.key(.hex)!
            XCTAssertTrue(outline.contains(CGPoint(x: hex.frame.midX - 12, y: line - 12)), "width \(width): the Hex mark")
            XCTAssertTrue(outline.contains(CGPoint(x: hex.frame.midX + 12, y: line - 12)), "width \(width): the Hex mark")
            for slot in layout.stripSlotFrames {
                XCTAssertTrue(outline.contains(CGPoint(x: slot.midX, y: line - 9)), "width \(width): a chip's top")
            }
        }
    }

    /// The backdrop stays inside Apple's panel and its 1 pt rim: its corners are the panel's
    /// 26 pt corners, 1 pt in, at the keyboard's own top edge, where the panel's edge is when
    /// iOS draws nothing above the keyboard. With iOS's 17.5 pt above, the panel is wider still
    /// at every height. It never draws over the app beside the panel's rounded corners.
    func testBackdropStaysInsideThePanelsCornersAndRim() {
        let width: CGFloat = 402
        let outline = KeyboardBackdropView.outline(in: CGRect(x: 0, y: 0, width: width, height: 247))
        let radius: CGFloat = 26
        // Around each corner's centre: inside at 24.9 pt, outside at 25.1 pt (the rim's inner edge).
        for step in 0 ... 90 {
            let angle = CGFloat(step) * .pi / 180
            for (center, sign) in [(CGPoint(x: radius, y: radius), CGFloat(-1)), (CGPoint(x: width - radius, y: radius), CGFloat(1))] {
                func point(_ r: CGFloat) -> CGPoint { CGPoint(x: center.x + sign * r * cos(angle), y: center.y - r * sin(angle)) }
                XCTAssertTrue(outline.contains(point(radius - 1.1)), "covers, \(step)° \(sign)")
                XCTAssertFalse(outline.contains(point(radius - 0.9)), "inside the rim, \(step)° \(sign)")
            }
        }
        // The panel's edge at each height, with and without iOS's own 17.5 pt above the keyboard.
        for panelTop in [CGFloat(0), -17.5] {
            func panelInset(atY y: CGFloat) -> CGFloat {
                let rise = radius + panelTop - y
                return rise > 0 ? radius - sqrt(radius * radius - rise * rise) : 0
            }
            for step in 0 ..< 120 {
                let y = CGFloat(step) * 0.25 + 0.01
                let edge = panelInset(atY: y)
                XCTAssertFalse(outline.contains(CGPoint(x: edge + 0.9, y: y)), "left, y \(y), panel top \(panelTop)")
                XCTAssertFalse(outline.contains(CGPoint(x: width - edge - 0.9, y: y)), "right, y \(y), panel top \(panelTop)")
            }
        }
        XCTAssertTrue(outline.contains(CGPoint(x: 1.05, y: 246.9)), "down to the bottom")
        XCTAssertTrue(outline.contains(CGPoint(x: width / 2, y: 1.05)), "up to the rim at the top")
        XCTAssertFalse(outline.contains(CGPoint(x: width / 2, y: 0.9)), "not over the top rim")
    }

    private func describe(_ layout: KeyboardLayout) -> String {
        "\(layout.width)pt \(layout.orientation) \(layout.layer) \(layout.field) globe=\(layout.showsGlobe) \(layout.language)"
    }
}

@MainActor
final class FullKeyboardSettingsTests: XCTestCase {
    func testFullKeyboardAndAutocorrectAreOnByDefault() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertTrue(settings.isEnabled)
        XCTAssertTrue(settings.autocorrect)

        settings.applyLaunchArguments(["HEX"])
        XCTAssertTrue(settings.isEnabled)
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.keyboardLaunchArgument, "dictation-bar"])
        XCTAssertFalse(settings.isEnabled)
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.launchArgument])
        XCTAssertTrue(settings.isEnabled)

        settings.autocorrect = false
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).autocorrect)
    }

    func testHexKeyIsOnTheRightByDefault() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertFalse(settings.hexKeyOnLeft)
        XCTAssertEqual(settings.hexKeyPlacement, .stripTrailing)
        XCTAssertEqual(FullKeyboardSettings(defaults: nil).hexKeyPlacement, .stripTrailing, "without the App Group")

        settings.hexKeyOnLeft = true
        XCTAssertEqual(FullKeyboardSettings(defaults: defaults).hexKeyPlacement, .stripLeading)
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.hexKeyLaunchArgument, "right"])
        XCTAssertFalse(settings.hexKeyOnLeft)
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.hexKeyLaunchArgument, "left"])
        XCTAssertTrue(settings.hexKeyOnLeft)
    }

    /// Key haptics are Light until a strength is chosen; a chosen one stays, Medium included.
    func testKeyHapticStrengthIsLightUntilChosen() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertEqual(settings.hapticStrength, .light)
        XCTAssertEqual(FullKeyboardSettings(defaults: nil).hapticStrength, .light, "without the App Group")
        for strength in KeyHapticStrength.allCases {
            settings.hapticStrength = strength
            XCTAssertEqual(FullKeyboardSettings(defaults: defaults).hapticStrength, strength)
        }
        defaults.set("medium", forKey: "settings.keyboardHapticStrength")
        XCTAssertEqual(settings.hapticStrength, .medium, "a stored Medium stays Medium")
    }

    /// The experiment is off until its switch is turned on, and it keeps its App Group key.
    func testHideWordSuggestionsIsOffByDefaultAndKeepsItsAppGroupKey() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertFalse(settings.hideWordSuggestions)
        settings.hideWordSuggestions = true
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).hideWordSuggestions)
        XCTAssertEqual(defaults.object(forKey: "experiments.hideWordSuggestions") as? Bool, true)
    }

    /// The experiment is off until its switch is turned on, and it keeps its App Group key.
    func testDeleteSwipedWordsLetterByLetterIsOffByDefaultAndKeepsItsAppGroupKey() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertFalse(settings.deletesSwipedWordsLetterByLetter)
        settings.deletesSwipedWordsLetterByLetter = true
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).deletesSwipedWordsLetterByLetter)
        XCTAssertEqual(defaults.object(forKey: "experiments.swipeDeleteLetterByLetter") as? Bool, true)
    }

    /// Testers who turned the full keyboard experiment off chose the dictation bar and keep
    /// it; those who never touched it (unset) get the full keyboard.
    func testExplicitlyOffKeepsTheDictationBar() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(false, forKey: "experiments.fullKeyboard")
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).isEnabled)
        defaults.set(true, forKey: "experiments.fullKeyboard")
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).isEnabled)

        FullKeyboardSettings(defaults: defaults).isEnabled = false
        XCTAssertEqual(defaults.object(forKey: "experiments.fullKeyboard") as? Bool, false)
    }

    /// Without Full Access the keyboard reads no App Group: the full keyboard, which types.
    func testNoAppGroupReadsAsFullKeyboard() {
        XCTAssertTrue(FullKeyboardSettings(defaults: nil).isEnabled)
    }

    /// Swipe typing and Emoji are on by default: an unset key (a fresh install, or a tester
    /// who never touched the old experiments) is on, a stored off stays off, and the keyboard
    /// without the App Group reads them as on.
    func testSwipeTypingAndEmojiAreOnByDefaultAndAStoredOffStaysOff() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = FullKeyboardSettings(defaults: defaults)
        XCTAssertTrue(fresh.swipeTyping)
        XCTAssertTrue(fresh.emojiKey)
        XCTAssertNil(defaults.object(forKey: "experiments.swipeTyping"), "reading writes nothing")
        XCTAssertNil(defaults.object(forKey: "experiments.emoji"))
        XCTAssertTrue(FullKeyboardSettings(defaults: nil).swipeTyping, "without the App Group")
        XCTAssertTrue(FullKeyboardSettings(defaults: nil).emojiKey)

        defaults.set(false, forKey: "experiments.swipeTyping")
        defaults.set(false, forKey: "experiments.emoji")
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).swipeTyping, "an upgrade that turned it off")
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).emojiKey)
        fresh.applyLaunchArguments(["HEX"])
        XCTAssertFalse(fresh.swipeTyping, "no launch argument leaves a stored off")
        fresh.applyLaunchArguments(["HEX", FullKeyboardSettings.swipeLaunchArgument, FullKeyboardSettings.emojiLaunchArgument])
        XCTAssertTrue(fresh.swipeTyping)
        XCTAssertTrue(fresh.emojiKey)
        XCTAssertTrue(fresh.emojiSuggestions)
        fresh.swipeTyping = false
        XCTAssertEqual(defaults.object(forKey: "experiments.swipeTyping") as? Bool, false)
    }

    /// Settings › Keyboard › Emoji was one switch for the key and the strip's emoji; testers
    /// asked for the suggestions without the key (X). Unset, the suggestions read the key's
    /// value, so the one switch's on or off carries over to both, in the app and the keyboard,
    /// whichever reads first; once either changes, they're apart.
    func testEmojiKeyAndSuggestionsSplitFromTheOneSwitch() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)

        XCTAssertTrue(settings.emojiKey)
        XCTAssertTrue(settings.emojiSuggestions, "a fresh install: both on")
        XCTAssertNil(defaults.object(forKey: "settings.keyboardEmojiSuggestions"), "reading writes nothing")
        XCTAssertTrue(FullKeyboardSettings(defaults: nil).emojiSuggestions, "without the App Group")

        defaults.set(false, forKey: "experiments.emoji")
        XCTAssertFalse(settings.emojiKey)
        XCTAssertFalse(settings.emojiSuggestions, "the one switch off: both off")
        defaults.set(true, forKey: "experiments.emoji")
        XCTAssertTrue(settings.emojiSuggestions, "the one switch on: both on")

        settings.emojiKey = false
        XCTAssertFalse(settings.emojiKey)
        XCTAssertTrue(settings.emojiSuggestions, "the key off keeps the suggestions it had")
        XCTAssertEqual(defaults.object(forKey: "settings.keyboardEmojiSuggestions") as? Bool, true)
        settings.emojiKey = true
        settings.emojiSuggestions = false
        XCTAssertTrue(settings.emojiKey, "the suggestions off leave the key")
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).emojiSuggestions)

        // An upgrade with the one switch off: turning the key on later keeps the suggestions off.
        defaults.removeObject(forKey: "settings.keyboardEmojiSuggestions")
        defaults.set(false, forKey: "experiments.emoji")
        settings.emojiKey = true
        XCTAssertFalse(settings.emojiSuggestions)
    }

    /// Emoji suggestions without the emoji key: the bottom row has no emoji key (123 in its
    /// place, as with Emoji off), while the strip still offers the typed word's emoji.
    func testEmojiSuggestionsWithoutTheEmojiKey() {
        let target = FixtureTextTarget(text: "we cry")
        target.autocapitalizationType = .none
        let view = FullKeyboardView(model: KeyboardViewModel(), target: target)
        view.emojiOverride = false
        view.emojiSuggestionsOverride = true
        view.refreshEmojiKey()
        view.engine.configureForField()
        XCTAssertFalse(view.engine.showsEmoji)
        XCTAssertNil(view.engine.layout.key(.emoji), "no emoji key")
        XCTAssertTrue(view.showsEmojiSuggestions)
        let literal = KeyboardSuggestion(displayText: "“cry”", replacement: "cry", kind: .keepLiteral)
        XCTAssertEqual(
            view.withTypedWordEmoji([literal]),
            [literal, KeyboardSuggestion(displayText: "😭", replacement: "😭", kind: .emoji)],
            "cry offers 😭, the example Settings gives"
        )
        let sobbing = FixtureTextTarget(text: "we sob")
        sobbing.autocapitalizationType = .none
        let sobView = FullKeyboardView(model: KeyboardViewModel(), target: sobbing)
        sobView.emojiOverride = false
        sobView.emojiSuggestionsOverride = true
        sobView.refreshEmojiKey()
        sobView.engine.configureForField()
        let sob = KeyboardSuggestion(displayText: "“sob”", replacement: "sob", kind: .keepLiteral)
        XCTAssertEqual(
            sobView.withTypedWordEmoji([sob]),
            [sob, KeyboardSuggestion(displayText: "😭", replacement: "😭", kind: .emoji)],
            "sob offers 😭 too, the tester's own word (a chat word since CLDR's keyword alone was too weak)"
        )

        view.emojiOverride = true
        view.emojiSuggestionsOverride = false
        XCTAssertTrue(view.engine.showsEmoji, "the key alone")
        XCTAssertNotNil(view.engine.layout.key(.emoji))
        XCTAssertFalse(view.showsEmojiSuggestions)
        XCTAssertNil(view.withTypedWordEmoji([literal]), "and no emoji in the strip")
    }

    /// Settings › Keyboard › Number row is off by default, and `--number-row on|off` sets it.
    func testNumberRowIsOffByDefault() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.numberRow)
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).numberRow, "without the App Group")
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.numberRowLaunchArgument, "on"])
        XCTAssertTrue(settings.numberRow)
        XCTAssertEqual(defaults.object(forKey: "settings.keyboardNumberRow") as? Bool, true)
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.numberRowLaunchArgument, "off"])
        XCTAssertFalse(settings.numberRow)
    }

    /// Settings › Labs › Comma and period keys is off by default, keeps its App Group
    /// key, and `--experiment-comma-period-keys` turns it on.
    func testCommaAndPeriodKeysAreOffByDefault() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.commaPeriodKeys)
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).commaPeriodKeys, "without the App Group")
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.commaPeriodKeysLaunchArgument])
        XCTAssertTrue(settings.commaPeriodKeys)
        XCTAssertEqual(defaults.object(forKey: "experiments.commaPeriodKeys") as? Bool, true)
    }

    /// Settings › Labs › Quick accents is off by default, keeps its App Group key
    /// (`experiments.quickAccents`), and `--experiment-quick-accents` turns it on.
    func testQuickAccentsIsOffByDefault() throws {
        let suite = "FullKeyboardSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.quickAccents)
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).quickAccents, "without the App Group")
        settings.applyLaunchArguments(["HEX", FullKeyboardSettings.quickAccentsLaunchArgument])
        XCTAssertTrue(settings.quickAccents)
        XCTAssertEqual(defaults.object(forKey: "experiments.quickAccents") as? Bool, true)
    }

    /// Hex's number pad sits on Apple's columns (iOS 26.5 and 27.2 simulators: 4.67, 126.33, 6,
    /// 126.67, 6, 126.33, 6 pt across a 402 pt iPhone; 4.5, 117.5 × 3 with 6 pt gaps on the SE;
    /// turned, 137.33 pt keys centred) in the letter keys' band, so the keyboard keeps its
    /// height from a text field to a number field.
    func testNumberPadSitsOnApplesColumnsInTheLetterKeysBand() throws {
        func columns(_ layout: KeyboardLayout) -> [[CGFloat]] {
            [("1", 0), ("2", 1), ("3", 2)].map { name, _ in
                let f = layout.key(.character(name))!.frame
                return [(f.minX * 100).rounded() / 100, (f.width * 100).rounded() / 100]
            }
        }
        let pro = KeyboardLayout(width: 402, layer: .numbers, field: .numberPad)
        XCTAssertTrue(pro.isNumberPad)
        XCTAssertEqual(pro.totalHeight, KeyboardLayout(width: 402).totalHeight)
        XCTAssertEqual(columns(pro), [[4.67, 126.33], [137, 126.67], [269.67, 126.33]])
        XCTAssertEqual(pro.keys.filter { $0.kind != .hex }.count, 11, "1 to 9, 0 and delete")
        let one = try XCTUnwrap(pro.key(.character("1"))).frame
        let zero = try XCTUnwrap(pro.key(.character("0"))).frame
        let letters = KeyboardLayout(width: 402)
        XCTAssertEqual(one.minY, try XCTUnwrap(letters.key(.character("q"))).frame.minY)
        XCTAssertEqual(zero.maxY, try XCTUnwrap(letters.key(.space)).frame.maxY, accuracy: 0.01)
        XCTAssertEqual(one.height, 45.75, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pro.key(.character("4"))).frame.minY - one.maxY, 6, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pro.key(.delete)).frame.midX, try XCTUnwrap(pro.key(.character("3"))).frame.midX)

        let se = KeyboardLayout(width: 375, layer: .numbers, field: .numberPad, phoneSize: .homeButton)
        XCTAssertEqual(columns(se), [[4.5, 117.5], [128, 117.5], [251.5, 117.5]])
        let turned = KeyboardLayout(width: 874, orientation: .landscape, layer: .numbers, field: .numberPad)
        XCTAssertEqual(columns(turned), [[225, 137.33], [368.33, 137.33], [511.67, 137.33]])

        // The decimal pad's separator takes the blank corner; on a Home-button iPhone, where iOS
        // draws no globe, Hex's globe shares it.
        let decimal = KeyboardLayout(width: 402, layer: .numbers, field: .decimalPad)
        XCTAssertEqual(decimal.keys.first { $0.row == 3 && $0.kind != .character("0") && $0.kind != .delete }?.frame.minX, 14.0 / 3)
        let globe = KeyboardLayout(width: 375, layer: .numbers, field: .numberPad, showsGlobe: true, phoneSize: .homeButton)
        XCTAssertEqual(globe.key(.globe)?.frame.minX, 4.5)
        let both = KeyboardLayout(width: 375, layer: .numbers, field: .decimalPad, showsGlobe: true, phoneSize: .homeButton)
        XCTAssertNotNil(both.key(.globe))
        XCTAssertEqual(both.keys.filter { $0.row == 3 }.count, 4)

        // Every key's touch target tiles its cell: a tap between two keys is one of theirs.
        for key in pro.keys where key.kind != .hex {
            XCTAssertTrue(key.hitFrame.contains(CGPoint(x: key.frame.midX, y: key.frame.midY)))
        }
        XCTAssertEqual(pro.hitTest(CGPoint(x: 134, y: one.midY))?.kind, .character("2"))

        // An iPad keeps the 123 page, as Apple's iPad keyboard does in a number field.
        let iPad = KeyboardLayout(width: 744, layer: .numbers, field: .numberPad, pad: .docked(.mini))
        XCTAssertFalse(iPad.isNumberPad)
        XCTAssertNotNil(iPad.key(.space))
    }

    func testDecimalPadFollowsTheRegionsSeparator() {
        XCTAssertEqual(KeyboardNumberPad.decimalSeparator(Locale(identifier: "en_US")), ".")
        XCTAssertEqual(KeyboardNumberPad.decimalSeparator(Locale(identifier: "de_DE")), ",")
        XCTAssertEqual(KeyboardNumberPad.decimalSeparator(Locale(identifier: "fr_FR")), ",")
        XCTAssertEqual(KeyboardNumberPad.letters(for: "7"), "PQRS")
        XCTAssertNil(KeyboardNumberPad.letters(for: "1"))
    }

}
