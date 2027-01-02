import QuartzCore
import UIKit

/// What the engine hands Spatial autocorrect and Record typing logs when the keys or the
/// field change: the letter keys to read taps against, and the keys' and shift's state.
@MainActor
extension FullKeyboardEngine {
    /// Static letter-key info prepared whenever the layout (or its model) changes: the letter
    /// keys, each key's reachable neighbours and the letter codes present on the keys. Taps
    /// then read this instead of filtering all layout keys and rebuilding sets per touch.
    struct SpatialKeys {
        var letterKeys: [KeyboardKey] = []
        var neighbors: [KeyKind: [KeyboardKey]] = [:]
        var keyedCodes: Set<UInt8> = []
        var modelLanguage: String?
    }

    func prepareSpatialKeys() {
        let letterKeys = layout.keys.filter { $0.character != nil && !$0.isNumberRow }
        var neighbors: [KeyKind: [KeyboardKey]] = [:]
        for key in letterKeys {
            let reachFrame = key.hitFrame.insetBy(dx: -letterReach, dy: -letterReach)
            neighbors[key.kind] = letterKeys.filter { $0.kind != key.kind && $0.hitFrame.intersects(reachFrame) }
        }
        var keyed = Set<UInt8>()
        if let model = letterOdds {
            for key in layout.keys {
                guard let character = key.character, character.count == 1,
                      let code = model.codes[Character(character)] else { continue }
                keyed.insert(code)
            }
        }
        spatialKeys = SpatialKeys(
            letterKeys: letterKeys, neighbors: neighbors, keyedCodes: keyed, modelLanguage: letterOdds?.language
        )
    }

    /// The letter keys Spatial autocorrect scores taps against: this layout's, moved by
    /// `tapOffsets`. Off the letters page the last letters page's stay: a closing mark from the 123 page still reads the word's taps
    /// ("ofthe." -> "of the.").
    func syncDecoderKeys() {
        guard let keys = TypingDecoder.Keys(layout: layout, offsets: tapOffsets) else { return }
        autocorrect.decoderKeys = keys
        autocorrect.decoderGeometricKeys = tapOffsets.isEmpty ? keys : TypingDecoder.Keys(layout: layout)
    }

    /// Hands the layout and shift to typing logs, which writes a line when either changed.
    func logState(_ cause: String) {
        typingLog?.keyboardState(layout: layout, shift: shift, cause: cause)
    }

    /// Whether a finger going down at `point`, in the strip above the keys, belongs to the
    /// keys: in the strip's lower half while you type (a key is down, or one went down or came
    /// up within `stripTouchGuard`) it is a row-1 key aimed high, not a pick. Nobody reads a
    /// new suggestion and taps it that fast; Record typing logs showed such picks were the e
    /// below the left slot, which kept "th" and typed a space where "the" was meant.
    func takesStripTouch(at point: CGPoint) -> Bool {
        let strip = layout.stripFrame
        guard point.y < layout.touchAreaFrame.minY, point.y >= strip.midY,
              point.x >= strip.minX, point.x < strip.maxX else { return false }
        if !touches.isEmpty { return true }
        guard let last = lastKeyTouchAt else { return false }
        let elapsed = clock() - last
        return elapsed >= 0 && elapsed < Self.stripTouchGuard
    }

    /// `point`, or for one above the keys (a strip touch `takesStripTouch(at:)` gave them)
    /// the same spot on row 1's top edge.
    func pointOnKeys(_ point: CGPoint) -> CGPoint {
        let top = layout.touchAreaFrame.minY
        return point.y < top ? CGPoint(x: point.x, y: top) : point
    }

    /// The kind of key a finger going down at `point` lands on, or nil off the keys: what
    /// `touchBegan(id:at:)` will press, up to the next-letter odds choosing a neighbouring
    /// letter. Cheap and free of side effects, so the key haptic can fire before any typing.
    func keyKind(at point: CGPoint) -> KeyKind? {
        layout.hitTest(pointOnKeys(point))?.kind
    }

    /// The kinds of every key a finger holds down now, its slide's key too.
    var pressedKinds: Set<KeyKind> {
        Set(touches.values.flatMap { touch in [touch.key.kind] + (touch.slideKey.map { [$0.kind] } ?? []) })
    }

    /// A key's label as the keys read it: upper case on the letters page with shift on (the
    /// docked iPad draws Apple's own pairs).
    func displayLabel(for key: KeyboardKey) -> String {
        guard let character = key.character else { return key.label }
        guard isUppercase, layerState.layer == .letters else { return character }
        if let shifted = key.shifted, layout.metrics.pad?.isDocked != true, shift.isUserShift { return shifted }
        return character.uppercased()
    }

    /// Whether the letter keys read as capitals: as `isUppercase`, except while a press that
    /// turns shift on is still down (`ShiftStateMachine.pressShowsOff`).
    var keycapsUppercase: Bool { isUppercase && !shift.pressShowsOff }

    /// A key's label as its keycap shows it (`keycapsUppercase`); pop-ups use `displayLabel`.
    func keycapLabel(for key: KeyboardKey) -> String {
        guard let character = key.character else { return key.label }
        guard keycapsUppercase else { return character }
        if let shifted = key.shifted, layout.metrics.pad?.isDocked != true, shift.isUserShift { return shifted }
        return character.uppercased()
    }

    /// The key a touch going down at `point` presses: the one under it, or a neighbouring
    /// letter within `letterReach` points that is enough likelier to come next in the word.
    /// The number row's digits are never letters: a digit's tap stays a digit, and no digit
    /// claims a row-1 letter's.
    func key(at point: CGPoint) -> KeyboardKey? {
        let point = pointOnKeys(point)
        guard let key = layout.hitTest(point) else { return nil }
        guard key.character != nil, !key.isNumberRow, let model = letterOdds, layerState.layer == .letters,
              field.takesWords, autocorrect.isEnabled, target.autocorrectionType != .no,
              shift.state != .locked, model.language == language.rawValue else { return key }
        let reach = letterReach
        let near = (spatialKeys.neighbors[key.kind] ?? []).filter {
            Self.distance(from: point, to: $0.hitFrame) < reach
        }
        guard !near.isEmpty, let continuations = continuationMass(model) else { return key }
        // An accented letter without a key of its own is typed from its base letter's (é from e).
        var mass = [Double](repeating: 0, count: continuations.count)
        let keyed = spatialKeys.modelLanguage == model.language
            ? spatialKeys.keyedCodes
            : Set(layout.keys.compactMap { key in
                key.character.flatMap { $0.count == 1 ? model.codes[Character($0)] : nil }
            })
        for (code, m) in continuations.enumerated() where m > 0 {
            mass[keyed.contains(UInt8(code)) ? code : Int(model.baseCodes[code])] += m
        }
        let total = mass.reduce(0, +)
        func odds(_ k: KeyboardKey) -> Double? {
            guard let c = k.character, c.count == 1, let code = model.codes[Character(c)] else { return nil }
            return log(mass[Int(code)] + total * 1e-4)
        }
        guard let own = odds(key) else { return key }
        var best = key
        var bestScore = own
        for other in near {
            guard let theirs = odds(other) else { continue }
            let score = theirs - letterOddsPerPoint * Double(Self.distance(from: point, to: other.hitFrame))
            if score > bestScore {
                best = other
                bestScore = score
            }
        }
        return best
    }

    /// Whether a shift press goes down while another finger holds an uncommitted space or
    /// delete: Caps Lock stays on through that quick rollover, as Apple's does.
    func capsLockHoldsThroughRollover(for key: KeyboardKey) -> Bool {
        key.kind == .shift && shift.state == .locked && touches.values.contains {
            !$0.committed && ($0.key.kind == .space || $0.key.kind == .delete)
        }
    }

    /// Whether the word before the cursor is under way and typed key by key: a drag there is
    /// more likely a rolling thumb than a slide or a swipe.
    var isMidTappedWord: Bool {
        guard swipedWord == nil, !spacePending else { return false }
        if !tokenTaps.isEmpty { return true }
        guard let last = typingContext?.last else { return false }
        return last.isLetter || last == "'"
    }

    /// A thumb that landed low on row 2 and slides predominantly down onto the space bar: the
    /// touch retargeted to space, or nil for any other move. Reading `.space` here covers the
    /// band over the bar too, so a slide that stays just above the keycap still types a space.
    /// Inside a word it takes a longer slide, so a thumb's wobble keeps its letter.
    func rowTwoSlideToSpace(_ touch: ActiveTouch, at point: CGPoint) -> ActiveTouch? {
        guard touch.key.character != nil, !touch.committed, touch.key.row == 2,
              touch.downPoint.y >= touch.key.frame.midY,
              let space = layout.hitTest(point), space.kind == .space else { return nil }
        let dx = point.x - touch.downPoint.x
        let dy = point.y - touch.downPoint.y
        guard dy >= (isMidTappedWord ? 14 : 8), dy > abs(dx) else { return nil }
        var retargeted = touch
        retargeted.claimed = false
        retargeted.key = space
        retargeted.startPoint = point
        return retargeted
    }

    /// The character key under `point` that a 123 or shift press types on letting go, or nil
    /// over any other key or off the keys.
    func slideTarget(for touch: ActiveTouch, at point: CGPoint) -> KeyboardKey? {
        guard Self.slidesToType(touch), let under = layout.hitTest(point),
              under.character != nil, under.kind != touch.key.kind else { return nil }
        return under
    }

    /// A 123 or shift touch lifted: slid onto a character, it types that character and goes
    /// back; slid back to the page key, it just goes back; off the keys it types nothing.
    func layerSwitchEnded(_ touch: ActiveTouch, at point: CGPoint) {
        guard let returnLayer = touch.returnLayer else { return }
        if let under = slideTarget(for: touch, at: point), let character = under.character {
            if dropsSuggestionSpace(before: character) || !correctWord(endingWith: character) {
                insert(character, source: "slide")
            }
            layerState.switchTo(returnLayer)
            rebuildLayout(cause: "layer_slide")
            refreshAutoCapitalization()
        } else if touch.hasSlid, layout.hitTest(point)?.kind == .layerSwitch(returnLayer) {
            layerState.switchTo(returnLayer)
            if returnLayer == .letters { shift.reset() }
            rebuildLayout(cause: "layer_slide_back")
            if returnLayer == .letters { refreshAutoCapitalization() }
        }
    }
}
