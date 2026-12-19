import AppKit
import SwiftUI
import TellMeetings

/// Notizfeld der Meetings-Ansicht: natives NSTextView (Undo, Auswahl über mehrere Zeilen, Einfügen), jede Zeile eine
/// Notiz. Links in der 56-pt-Spalte steht leise die Meeting-Zeit, zu der die Zeile begonnen wurde (`tabular-nums`,
/// tertiär). Während der Aufnahme und beim Tippen nur an der Zeile unter der Maus, damit nichts neben dem Satz tickt.
struct MeetingNotesEditor: NSViewRepresentable {
    @ObservedObject var meetings: MeetingsController
    var placeholder = "Stichpunkte tippen"
    /// Zeitmarken zeigen (erst ab dem Start)
    var showStamps: Bool
    /// beim Tippen nur die Marke der Zeile unter der Maus
    var stampsOnHover = false

    static let gutter: CGFloat = MeetingLayout.gutter
    /// Lucas Zeile: 15 pt medium, Zeilenhöhe 22
    static let bodyFont = DS.MeetingText.noteNS
    static let stampFont = DS.MeetingText.stampNS
    static let noteID = NSAttributedString.Key("tellNoteID")

    static var paragraphStyle: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = DS.MeetingText.noteLineHeight
        p.maximumLineHeight = DS.MeetingText.noteLineHeight
        p.paragraphSpacing = 8
        return p
    }

    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: bodyFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraphStyle]
    }

    /// erste Notiz-ID im Absatz (am Zeilenanfang Getipptes hat noch keine)
    static func firstID(in storage: NSAttributedString, range: NSRange) -> String? {
        guard range.length > 0 else { return nil }
        var found: String?
        storage.enumerateAttribute(noteID, in: range) { v, _, stop in
            if let v = v as? String { found = v; stop.pointee = true }
        }
        return found
    }

    func makeCoordinator() -> Coordinator { Coordinator(meetings: meetings) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let tv = NotesTextView(frame: .zero)
        tv.coordinator = context.coordinator
        tv.placeholder = placeholder
        tv.showStamps = showStamps
        tv.stampsOnHover = stampsOnHover
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.font = Self.bodyFont
        tv.typingAttributes = Self.baseAttributes
        tv.defaultParagraphStyle = Self.paragraphStyle
        tv.textContainerInset = NSSize(width: 0, height: 4)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.lineFragmentPadding = 0
        tv.delegate = context.coordinator
        tv.setAccessibilityLabel("Notizen")
        _ = tv.layoutManager   // TextKit 1: die Zeitmarken brauchen Zeilenrechtecke
        scroll.documentView = tv
        context.coordinator.textView = tv
        context.coordinator.load()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NotesTextView else { return }
        context.coordinator.meetings = meetings
        if context.coordinator.revision != meetings.editorRevision { context.coordinator.load() }
        if tv.showStamps != showStamps { tv.showStamps = showStamps }
        if tv.stampsOnHover != stampsOnHover { tv.stampsOnHover = stampsOnHover }
        tv.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var meetings: MeetingsController
        weak var textView: NotesTextView?
        var revision = -1

        init(meetings: MeetingsController) { self.meetings = meetings }

        /// Inhalt neu aus dem Meeting aufbauen (anderes Meeting, neues Meeting)
        func load() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            revision = meetings.editorRevision
            let notes = meetings.noteIDs.compactMap { id in meetings.noteStamps[id].map { (id, $0.text) } }
            let text = NSMutableAttributedString()
            for (i, n) in notes.enumerated() {
                var a = MeetingNotesEditor.baseAttributes
                a[MeetingNotesEditor.noteID] = n.0
                text.append(NSAttributedString(string: n.1 + (i < notes.count - 1 ? "\n" : ""), attributes: a))
            }
            storage.setAttributedString(text)
            tv.typingAttributes = MeetingNotesEditor.baseAttributes
            tv.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) { sync() }

        /// Absätze mit ihren IDs lesen, vom Controller abgleichen lassen und die IDs zurückschreiben.
        func sync() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            let ns = storage.string as NSString
            var ranges: [NSRange] = []
            var paragraphs: [NoteParagraphs.Paragraph] = []
            var loc = 0
            repeat {
                let r = ns.paragraphRange(for: NSRange(location: loc, length: 0))
                var body = r
                if body.length > 0, ns.character(at: NSMaxRange(body) - 1) == 10 { body.length -= 1 }
                let id = MeetingNotesEditor.firstID(in: storage, range: body)
                ranges.append(r)
                paragraphs.append(.init(id: id, text: ns.substring(with: body)))
                loc = NSMaxRange(r)
            } while loc < ns.length
            // letzte Zeile nach einem Zeilenumbruch ist ein eigener (leerer) Absatz
            if ns.length > 0, ns.character(at: ns.length - 1) == 10 {
                ranges.append(NSRange(location: ns.length, length: 0))
                paragraphs.append(.init(id: nil, text: ""))
            }
            let ids = meetings.editorChanged(paragraphs)
            storage.beginEditing()
            for (r, id) in zip(ranges, ids) where r.length > 0 {
                storage.addAttribute(MeetingNotesEditor.noteID, value: id, range: r)
            }
            storage.endEditing()
            var typing = tv.typingAttributes
            typing.removeValue(forKey: MeetingNotesEditor.noteID)
            tv.typingAttributes = typing
            tv.needsDisplay = true
        }

        func stamp(for id: String) -> Double? { meetings.noteStamps[id]?.typedAt }
    }
}

/// Text links eingerückt um die Zeitmarken-Spalte; die Marken stehen auf der Grundlinie der ersten Zeile jeder Notiz.
final class NotesTextView: NSTextView {
    weak var coordinator: MeetingNotesEditor.Coordinator?
    var placeholder = ""
    var showStamps = true { didSet { needsDisplay = true } }
    var stampsOnHover = false { didSet { needsDisplay = true } }
    /// Zeichenposition unter der Maus (nil = Maus nicht im Feld)
    private var hoverLocation: Int? { didSet { if hoverLocation != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard coordinator?.meetings.canCopyNotes == true else { return false }
        return super.writeSelection(to: pboard, type: type)
    }

    override func cut(_ sender: Any?) {
        guard coordinator?.meetings.canCopyNotes == true else { return }
        super.cut(sender)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        hoverArea = a
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let lm = layoutManager, let tc = textContainer, (textStorage?.length ?? 0) > 0 else { hoverLocation = nil; return }
        var p = convert(event.locationInWindow, from: nil)
        p.x = max(textContainerOrigin.x, p.x) - textContainerOrigin.x
        p.y -= textContainerOrigin.y
        let g = lm.glyphIndex(for: p, in: tc)
        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        hoverLocation = p.y >= frag.minY - 2 && p.y <= frag.maxY + 2 ? lm.characterIndexForGlyph(at: g) : nil
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoverLocation = nil
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

    /// Beim Tippen während der Aufnahme: nur die Zeile unter der Maus trägt ihre Zeit
    private var typing: Bool { stampsOnHover && window?.firstResponder === self }

    override var textContainerOrigin: NSPoint {
        NSPoint(x: MeetingNotesEditor.gutter, y: textContainerInset.height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let w = max(40, newSize.width - MeetingNotesEditor.gutter - 8)
        if textContainer?.size.width != w {
            textContainer?.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let storage = textStorage else { return }
        let origin = textContainerOrigin
        if storage.length == 0 {
            let attrs: [NSAttributedString.Key: Any] = [.font: MeetingNotesEditor.bodyFont, .foregroundColor: NSColor.placeholderTextColor,
                                                        .paragraphStyle: MeetingNotesEditor.paragraphStyle]
            (placeholder as NSString).draw(at: NSPoint(x: origin.x, y: origin.y), withAttributes: attrs)
            return
        }
        guard showStamps, let coordinator else { return }
        let ns = storage.string as NSString
        let only = typing ? hoverLocation.map { ns.paragraphRange(for: NSRange(location: min($0, max(0, ns.length - 1)), length: 0)) } : nil
        if typing && only == nil { return }
        let stampAttrs: [NSAttributedString.Key: Any] = [.font: MeetingNotesEditor.stampFont, .foregroundColor: DS.detailNS]
        var loc = 0
        while loc < ns.length {
            let r = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            defer { loc = NSMaxRange(r) }
            guard r.length > 0, ns.character(at: r.location) != 10,
                  let id = MeetingNotesEditor.firstID(in: storage, range: r),
                  let t = coordinator.stamp(for: id) else { continue }
            if let only, only.location != r.location { continue }
            let glyph = lm.glyphIndexForCharacter(at: r.location)
            let frag = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
            guard frag.maxY + origin.y >= rect.minY, frag.minY + origin.y <= rect.maxY else { continue }
            let baseline = frag.minY + origin.y + lm.location(forGlyphAt: glyph).y
            let label = MeetingTime.label(t) as NSString
            let size = label.size(withAttributes: stampAttrs)
            let font = MeetingNotesEditor.stampFont
            label.draw(at: NSPoint(x: MeetingNotesEditor.gutter - 16 - size.width, y: baseline - font.ascender), withAttributes: stampAttrs)
        }
    }
}
