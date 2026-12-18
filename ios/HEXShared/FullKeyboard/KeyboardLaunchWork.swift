import Foundation

/// What a keyboard process leaves until its keys are on screen. Until a keyboard's first
/// frame iOS shows only an empty panel, and it goes back to the previous keyboard when one is
/// slow to draw or ends while it starts (TestFlight build 56: "a strange rectangle", then the
/// original keyboard). So the text checker and supplementary lexicon wait for that frame,
/// and the optional work before them (Apple Speech's and Translation's language lists, the
/// capture page in-keyboard dictation preloads) also waits for memory to allow it.
nonisolated enum KeyboardLaunchWork {
    /// After the keyboard appears: its first frame is on screen by then.
    static let afterFirstFrame: TimeInterval = 0.3
    /// The optional work, a turn of its own before the text checker's: the capture page it
    /// preloads is what a Dictate tap right after the keyboard opens waits for.
    static let optionalWorkDelay: TimeInterval = 0.05
    /// Memory left below iOS's limit for the keyboard that the optional work needs: what the
    /// first in-keyboard dictation needs (`KeyboardLocalDictation.startHeadroomNeeded`), as
    /// the capture page is that dictation's start made early.
    static let optionalHeadroomNeeded = 32 * 1_048_576

    /// Zero means no room on a device. Only an unbounded simulator can ignore it.
    static func hasRoom(
        headroom: Int, needed: Int,
        allowUnboundedZero: Bool = KeyboardParakeetBudget.defaultAllowUnboundedZero
    ) -> Bool {
        headroom >= needed || (headroom == 0 && allowUnboundedZero)
    }

    static func allowsOptionalWork(
        headroom: Int, memoryWarned: Bool,
        allowUnboundedZero: Bool = KeyboardParakeetBudget.defaultAllowUnboundedZero
    ) -> Bool {
        !memoryWarned && hasRoom(headroom: headroom, needed: optionalHeadroomNeeded, allowUnboundedZero: allowUnboundedZero)
    }
}
