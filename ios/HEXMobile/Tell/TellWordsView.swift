import SwiftUI

/// Tab 3 (`Wörter`): Dictionary (custom terms + heard-as aliases, feeding Hex' `CustomVocabularySettings`
/// and `TellCore` postprocessing directly) + Tell Snippets (trigger → replacement text during dictation).
struct TellWordsView: View {
    enum Segment: String, CaseIterable, Identifiable {
        case dictionary = "dictionary"
        case snippets = "snippets"
        var id: Self { self }

        var title: String {
            switch self {
            case .dictionary: String(localized: "Dictionary")
            case .snippets: String(localized: "Snippets")
            }
        }
    }

    @Bindable var companion: TellCompanionStore
    let onOpenSettings: () -> Void

    @State private var segment = Segment.dictionary
    @State private var newWord = ""
    @State private var editingWord: TellWordEntry?
    @State private var aliasDraft = ""
    @State private var snippetTrigger = ""
    @State private var snippetText = ""
    @FocusState private var snippetTextFocused: Bool
    @FocusState private var newWordFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("View", selection: $segment) {
                        ForEach(Segment.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch segment {
                    case .dictionary:
                        dictionarySection
                    case .snippets:
                        snippetsSection
                    }
                }
                .frame(maxWidth: 540)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .containerRelativeFrame(.horizontal)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("Words")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .alert(
                "Heard as",
                isPresented: Binding(
                    get: { editingWord != nil },
                    set: { if !$0 { editingWord = nil } }
                ),
                presenting: editingWord
            ) { entry in
                TextField("e.g. super base", text: $aliasDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    _ = companion.setAlias(heard: aliasDraft, written: entry.written)
                    aliasDraft = ""
                }
            } message: { entry in
                Text(String(format: String(localized: "What Tell hears becomes “%@”."), entry.written))
            }
        }
    }

    private var dictionarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                HStack(spacing: 10) {
                    TextField(
                        "New word (e.g. Gnocchi, Tapas)",
                        text: $newWord,
                        prompt: Text("New word (e.g. Gnocchi, Tapas)").foregroundStyle(HexTheme.textMuted)
                    )
                        .focused($newWordFocused)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(addWord)

                    Button {
                        addWord()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(
                                newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? HexTheme.textMuted
                                    : HexTheme.textBase
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Add word")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            if companion.words.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(LocalizedStringKey(TellIntroCopy.wordsEmptyTitleKey))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textBase)
                        Text(LocalizedStringKey(TellIntroCopy.wordsEmptyDetailKey))
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Button {
                        newWordFocused = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.footnote.weight(.semibold))
                            Text(LocalizedStringKey(TellIntroCopy.wordsEmptyActionKey))
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(HexTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("words-empty-add")
                }
                .accessibilityIdentifier("words-empty")
                .padding(.horizontal, 6)
            } else {
                SettingsCard {
                    ForEach(Array(companion.words.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { SettingsDivider() }
                        HStack(spacing: 12) {
                            Button {
                                aliasDraft = ""
                                editingWord = entry
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.written)
                                        .font(.body)
                                        .foregroundStyle(HexTheme.textBase)
                                    if let heard = entry.heardText {
                                        Text(heard)
                                            .font(.footnote)
                                            .foregroundStyle(HexTheme.textMuted)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(entry.heardText == nil ? String(localized: "Adds what Tell hears instead.") : "")

                            Button {
                                companion.removeWord(entry)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HexTheme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(HexTheme.surfaceSubtle, in: Circle())
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                            .accessibilityLabel(Text(String(format: String(localized: "Remove %@"), entry.written)))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }
            }

            if !companion.words.isEmpty {
                Text("Tell writes these words exactly like this, when you dictate and when you type. Tap a word to add what Tell hears instead.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.horizontal, 6)
            }

            SettingsCard { HexWordsRows() }
        }
    }

    private var snippetsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("New shortcut (e.g. mfg, termin)", text: $snippetTrigger)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { snippetTextFocused = true }

                    if !snippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        SettingsDivider(leading: 0)
                        TextField("Becomes…", text: $snippetText, axis: .vertical)
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                            .lineLimit(2...5)
                            .focused($snippetTextFocused)
                            .submitLabel(.done)
                            .onSubmit(addSnippet)

                        HStack {
                            Spacer()
                            Button("Save snippet") {
                                addSnippet()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(HexTheme.bgContrast, in: Capsule())
                            .contentShape(Rectangle())
                            .buttonStyle(.plain)
                            .disabled(snippetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .padding(16)
            }

            if companion.snippets.snippets.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("A shortcut spoken while dictating becomes the full text automatically.")
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textMuted)
                    Text("For example, say “my address” and Tell writes out the whole address.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .accessibilityIdentifier("snippets-empty")
            } else {
                SettingsCard {
                    ForEach(Array(companion.snippets.snippets.enumerated()), id: \.element.id) { index, snippet in
                        if index > 0 { SettingsDivider() }
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snippet.trigger)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(HexTheme.textBase)
                                Text(snippet.text)
                                    .font(.footnote)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                companion.removeSnippet(snippet)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HexTheme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(HexTheme.surfaceSubtle, in: Circle())
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                            .accessibilityLabel(Text(String(format: String(localized: "Remove %@"), snippet.trigger)))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }
        }
    }

    private func addWord() {
        if companion.addTerm(newWord) {
            newWord = ""
        }
    }

    private func addSnippet() {
        if companion.addSnippet(trigger: snippetTrigger, text: snippetText) {
            snippetTrigger = ""
            snippetText = ""
        }
    }
}
