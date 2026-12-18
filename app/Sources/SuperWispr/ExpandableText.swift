import AppKit
import SwiftUI

/// Langer Text in einer Liste: zu nur die ersten Zeilen, ein Klick klappt auf und die Zeile wächst mit.
/// Auswählbar erst aufgeklappt: SwiftUI zeichnet auswählbaren Text beim Klick ganz aus, auch wenn er mit `lineLimit`
/// nur zwei Zeilen Platz hat, quer über die nächsten Einträge. Deshalb nie `lineLimit` zusammen mit `textSelection`.
struct ExpandableText: View {
    let text: String
    let lines: Int
    let expanded: Bool
    /// Aufgeklappt: jedes Wort anklickbar für die Klick-auf-Wort-Korrektur im Verlauf.
    var onTapWord: ((Int) -> Void)? = nil

    var body: some View {
        if expanded {
            if let onTapWord {
                TappableWordsText(text: text, onTap: onTapWord)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(text).lineLimit(lines)
        }
    }
}

/// Auf und zu per Klick. Der zweite Klick eines Doppelklicks klappt nicht gleich wieder zu.
struct Disclosure {
    private(set) var isOpen = false
    private var openedAt = Date.distantPast

    mutating func tap(now: Date = Date()) {
        if !isOpen { isOpen = true; openedAt = now }
        else if now.timeIntervalSince(openedAt) > NSEvent.doubleClickInterval { isOpen = false }
    }

    mutating func close() { isOpen = false }
}
