import SwiftUI

/// Tap a word in a result to fix how it is spelled: once, or for good in `Wörter`.
enum TellWordFix {
    /// The words of `text` with their ranges, in reading order.
    static func words(in text: String) -> [(range: Range<String.Index>, word: String)] {
        var result: [(range: Range<String.Index>, word: String)] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
            if let word { result.append((range, word)) }
        }
        return result
    }

    /// `text` with only its `index`th word replaced; everything around it (punctuation, spacing) stays.
    static func replacingWord(at index: Int, in text: String, with written: String) -> String {
        let written = written.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = words(in: text)
        guard !written.isEmpty, all.indices.contains(index) else { return text }
        var copy = text
        copy.replaceSubrange(all[index].range, with: written)
        return copy
    }

    static let scheme = "tell-word"

    static func url(forWordAt index: Int) -> URL? {
        URL(string: "\(scheme)://\(index)")
    }

    static func wordIndex(from url: URL) -> Int? {
        guard url.scheme == scheme, let host = url.host() else { return nil }
        return Int(host)
    }
}

/// A result whose words can each be tapped. Looks like plain text; a tap hands the word's index on.
struct TellTappableWordsText: View {
    let text: String
    let onTap: (Int) -> Void

    var body: some View {
        Text(attributed)
            .tint(HexTheme.textBase)
            .environment(\.openURL, OpenURLAction { url in
                guard let index = TellWordFix.wordIndex(from: url) else { return .systemAction }
                onTap(index)
                return .handled
            })
            .accessibilityHint(Text("Tap a word to fix how it is spelled."))
    }

    private var attributed: AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for (index, item) in TellWordFix.words(in: text).enumerated() {
            result += AttributedString(String(text[cursor..<item.range.lowerBound]))
            var word = AttributedString(item.word)
            word.link = TellWordFix.url(forWordAt: index)
            word.underlineStyle = nil
            word.foregroundColor = HexTheme.textBase
            result += word
            cursor = item.range.upperBound
        }
        result += AttributedString(String(text[cursor...]))
        return result
    }
}

/// „Wie schreibt man den Namen?“ with „Gehört als …“ already filled in. „Korrigieren und merken“ fixes the sentence
/// and saves the word to `Wörter`; „Nur diesmal ändern“ fixes only this sentence.
struct TellWordFixSheet: View {
    @Environment(\.dismiss) private var dismiss
    let companion: TellCompanionStore
    let heard: String
    let onApply: (String) -> Void

    private enum Field: Hashable { case written, heard }

    @State private var written: String
    @State private var heardAs: String
    @State private var invalid = false
    @State private var savedTrigger = 0
    @FocusState private var focus: Field?

    init(companion: TellCompanionStore, heard: String, onApply: @escaping (String) -> Void) {
        self.companion = companion
        self.heard = heard
        self.onApply = onApply
        _written = State(initialValue: heard)
        _heardAs = State(initialValue: heard)
    }

    private var trimmedWritten: String {
        written.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    field("Spelled", text: $written, field: .written, capitalization: .words)
                    Rectangle()
                        .fill(HexTheme.borderWeak)
                        .frame(height: 0.5)
                        .padding(.leading, 16)
                    field("Heard as", text: $heardAs, field: .heard, capitalization: .never)
                }
                .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))

                if invalid {
                    Label("Tell can't keep this word. One line, up to 64 characters.", systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .padding(.horizontal, 4)
                }

                Spacer(minLength: 0)

                OnboardingGlassPrimaryButton(
                    title: "Correct and remember",
                    enabled: !trimmedWritten.isEmpty,
                    action: rememberAndApply
                )
                .accessibilityIdentifier("word-fix-remember")

                OnboardingQuietButton(title: "Just this once") {
                    guard !trimmedWritten.isEmpty else { return }
                    onApply(trimmedWritten)
                    dismiss()
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("word-fix-once")
            }
            .padding(.horizontal, HexTheme.pageMargin)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("How do you spell the name?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(HexTheme.textMuted)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: savedTrigger) { _, _ in TellMomentFeedback.haptics }
        .onChange(of: written) { _, _ in invalid = false }
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { focus = .written }
        }
    }

    private func field(
        _ label: LocalizedStringKey,
        text: Binding<String>,
        field: Field,
        capitalization: TextInputAutocapitalization
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
            TextField(label, text: text)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .textInputAutocapitalization(capitalization)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(field == .written ? .next : .done)
                .onSubmit {
                    if field == .written { focus = .heard } else { rememberAndApply() }
                }
                .accessibilityIdentifier(field == .written ? "word-fix-written" : "word-fix-heard")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func rememberAndApply() {
        guard !trimmedWritten.isEmpty else { return }
        let heardForm = heardAs.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = heardForm.caseInsensitiveCompare(trimmedWritten) == .orderedSame ? "" : heardForm
        switch companion.rememberWord(trimmedWritten, heardAs: alias) {
        case .saved(let word), .alreadyKnown(let word):
            savedTrigger += 1
            onApply(word)
            dismiss()
        case .invalid:
            invalid = true
        }
    }
}
