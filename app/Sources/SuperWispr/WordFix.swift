import AppKit
import Foundation
import SwiftUI
import TellCore

/// Klick-auf-Wort-Korrektur im Verlauf: ein falsch verstandenes Wort sofort im sichtbaren Text ersetzen und auf
/// Wunsch dauerhaft ins Glossar legen (mit Alias „gehört als …“). Rein und ohne UI testbar.
enum WordFix {
    typealias Word = (range: Range<String.Index>, word: String)

    private static func enumerateWords(in text: String, _ visit: @escaping (Word, inout Bool) -> Void) {
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, stop in
            // ICU meldet vor kurzen Fragen („ x?“, „ T3? Ja“) auch Leerraum als Wort. Der wäre im Verlauf klickbar und eine
            // Korrektur würde ihn ersetzen und zwei Wörter verkleben.
            if let word, !word.allSatisfy(\.isWhitespace) { visit((range, word), &stop) }
        }
    }

    static func words(in text: String) -> [Word] {
        var result: [Word] = []
        enumerateWords(in: text) { word, _ in result.append(word) }
        return result
    }

    static func word(at index: Int, in text: String) -> Word? {
        guard index >= 0 else { return nil }
        var result: Word?
        var position = 0
        enumerateWords(in: text) { word, stop in
            if position == index {
                result = word
                stop = true
            }
            position += 1
        }
        return result
    }

    /// `text` mit nur dem Wort an `index` ersetzt; Satzzeichen und Leerraum drumherum bleiben unverändert.
    static func replacingWord(at index: Int, in text: String, with written: String) -> String {
        let written = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty, let match = word(at: index, in: text) else { return text }
        var copy = text
        copy.replaceSubrange(match.range, with: written)
        return copy
    }

    /// Alias nur, wenn sich „gehört“ und Schreibweise unterscheiden; sonst reicht der Begriff allein.
    static func alias(heard: String, written: String) -> String? {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h.caseInsensitiveCompare(w) != .orderedSame else { return nil }
        return h
    }

    /// Begriff und optional den gehörten Alias dauerhaft speichern. true = steht danach im Glossar.
    @discardableResult
    static func remember(term: String, heard: String, in store: LocalGlossaryStore) -> Bool {
        let w = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(w) else { return false }
        let current = store.load()
        if let alias = alias(heard: heard, written: w) {
            let key = LocalGlossaryStore.heardKey(alias)
            if current.aliases[key] == w, current.terms.contains(w) { return true }
            if store.setAlias(heard: alias, fixed: w) { return true }
        }
        if current.terms.contains(w) { return true }
        return store.addTerm(w) || store.load().terms.contains(w)
    }

    /// Ein Klick auf ein Wort: Text sofort ersetzen und bei `remember` das Glossar schreiben.
    struct Outcome: Equatable, Sendable {
        var text: String
        var changedText: Bool
        var remembered: Bool
        var valid: Bool
    }

    static func apply(text: String, at index: Int, written: String, heard: String, remember: Bool,
                      store: LocalGlossaryStore = .shared) -> Outcome {
        let w = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(w) else {
            return Outcome(text: text, changedText: false, remembered: false, valid: false)
        }
        let next = replacingWord(at: index, in: text, with: w)
        let changed = next != text
        let saved = remember ? Self.remember(term: w, heard: heard, in: store) : false
        return Outcome(text: next, changedText: changed, remembered: saved, valid: !remember || saved)
    }

    static let urlScheme = "tell-word"

    static func url(forWordAt index: Int) -> URL? {
        URL(string: "\(urlScheme)://\(index)")
    }

    static func wordIndex(from url: URL) -> Int? {
        guard url.scheme == urlScheme, let host = url.host else { return nil }
        return Int(host)
    }
}

/// Angeklicktes Wort im Verlauf: Index im sichtbaren Text und die ursprünglich gehörte Schreibweise.
struct WordFixSelection: Identifiable, Equatable {
    let id = UUID()
    let index: Int
    let heard: String

    init(index: Int, heard: String) {
        self.index = index
        self.heard = heard
    }
}

/// Text, dessen Wörter einzeln anklickbar sind. Sieht aus wie normaler Text; der Klick meldet den Wortindex.
struct TappableWordsText: View {
    let text: String
    let onTap: (Int) -> Void

    var body: some View {
        Text(attributed)
            .tint(.primary)
            .environment(\.openURL, OpenURLAction { url in
                guard let index = WordFix.wordIndex(from: url) else { return .systemAction }
                onTap(index)
                return .handled
            })
            .accessibilityHint(Text("Wort anklicken, um die Schreibweise zu ändern."))
    }

    private var attributed: AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for (index, item) in WordFix.words(in: text).enumerated() {
            result += AttributedString(String(text[cursor..<item.range.lowerBound]))
            var word = AttributedString(item.word)
            word.link = WordFix.url(forWordAt: index)
            word.underlineStyle = nil
            word.foregroundColor = Color.primary
            result += word
            cursor = item.range.upperBound
        }
        result += AttributedString(String(text[cursor...]))
        return result
    }
}

/// Kompaktes Popover „Wie schreibt man das Wort?“: Schreibweise und „Gehört als“ vorbelegt, zwei klare Wege.
struct WordFixPopover: View {
    let heard: String
    let onRemember: (String, String) -> Void
    let onOnce: (String) -> Void

    private enum Field: Hashable { case written, heard }

    @State private var written: String
    @State private var heardAs: String
    @State private var invalid = false
    @FocusState private var focus: Field?

    init(heard: String, onRemember: @escaping (String, String) -> Void, onOnce: @escaping (String) -> Void) {
        self.heard = heard
        self.onRemember = onRemember
        self.onOnce = onOnce
        _written = State(initialValue: heard)
        _heardAs = State(initialValue: heard)
    }

    private var trimmedWritten: String {
        written.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.WordFix.gap) {
            Text("Wie schreibt man das Wort?")
                .font(DS.Typo.sectionLabel)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: DS.WordFix.fieldGap) {
                Text("Schreibweise").font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                TextField("Schreibweise", text: $written)
                    .tellField()
                    .focused($focus, equals: .written)
                    .onSubmit { focus = .heard }
                    .accessibilityLabel("Schreibweise")
                Text("Gehört als").font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                TextField("Gehört als", text: $heardAs)
                    .tellField()
                    .focused($focus, equals: .heard)
                    .onSubmit { rememberAndApply() }
                    .accessibilityLabel("Gehört als")
            }
            if invalid {
                Label("Tell kann dieses Wort nicht merken. Eine Zeile, bis 64 Zeichen.", systemImage: "exclamationmark.circle")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: DS.Clip.gap) {
                Spacer(minLength: 0)
                Button("Nur diesmal ändern") { applyOnce() }
                    .buttonStyle(TellSecondaryButtonStyle())
                    .disabled(trimmedWritten.isEmpty)
                Button("Korrigieren und merken") { rememberAndApply() }
                    .buttonStyle(TellPrimaryButtonStyle())
                    .disabled(trimmedWritten.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.WordFix.padding)
        .frame(width: DS.WordFix.width)
        .background(DS.canvas)
        .onChange(of: written) { _, _ in invalid = false }
        .task { focus = .written }
    }

    private func rememberAndApply() {
        guard !trimmedWritten.isEmpty else { return }
        let form = heardAs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(trimmedWritten), form.isEmpty || LocalGlossaryStore.validTerm(form) else {
            invalid = true
            return
        }
        onRemember(trimmedWritten, form.isEmpty ? heard : form)
    }

    private func applyOnce() {
        guard !trimmedWritten.isEmpty else { return }
        onOnce(trimmedWritten)
    }
}
