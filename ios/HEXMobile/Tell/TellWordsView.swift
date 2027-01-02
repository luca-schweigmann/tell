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
    @State private var showsFile = false
    @State private var showsReplacements = false
    @State private var newWord = ""
    @State private var editingWord: TellWordEntry?
    @State private var aliasDraft = ""
    @State private var snippetTrigger = ""
    @State private var snippetText = ""
    @State private var snippetRejection: TellSnippetBook.Rejection?
    @FocusState private var snippetTextFocused: Bool
    @FocusState private var newWordFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Picker("View", selection: $segment) {
                    ForEach(Segment.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                switch segment {
                case .dictionary:
                    dictionarySection
                case .snippets:
                    snippetsSection
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(12)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .navigationDestination(isPresented: $showsReplacements) {
                SettingsPageScaffold(title: "Word replacements") { WordReplacementsPage() }
            }
            .navigationDestination(isPresented: $showsFile) {
                SettingsPageScaffold(title: "Share or import words") { WordsFilePage() }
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

    @ViewBuilder
    private var dictionarySection: some View {
        Section {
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
            if let problem = companion.glossaryProblem {
                problemText(problem, unreadable: "Tell kann deine Wörter gerade nicht lesen. Sie bleiben gespeichert, neue kommen erst dazu, wenn das wieder geht.")
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("words-problem")
            }
        }

        let words = companion.words
        if words.isEmpty {
            if companion.glossaryProblem != .unreadable {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Names, terms and abbreviations: Tell writes them right from now on.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textBase)
                        Text("You can also tap a word in History at any time.")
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
                            Text("Add your first word")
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
                .listRowBackground(Color.clear)
            }
        } else {
            Section {
                ForEach(words) { entry in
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
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            companion.removeWord(entry)
                        }
                        .accessibilityLabel(Text(String(format: String(localized: "Remove %@"), entry.written)))
                    }
                }
            } footer: {
                Text("Tap a word to add what Tell hears instead.")
            }
        }

        Section {
            HexWordsRows(showsReplacements: $showsReplacements, showsFile: $showsFile)
                .listRowInsets(EdgeInsets())
        }
    }

    @ViewBuilder
    private var snippetsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                TextField("New shortcut (e.g. mfg, termin)", text: $snippetTrigger)
                    .font(.body)
                    .foregroundStyle(HexTheme.textBase)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit { snippetTextFocused = true }
                    .onChange(of: snippetTrigger) { snippetRejection = nil }

                if let snippetRejection {
                    Text(snippetRejection == .duplicate ? "Already in the list" : "Too long")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                        .accessibilityIdentifier("snippet-rejected")
                }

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
            if let problem = companion.snippetsProblem {
                problemText(problem, unreadable: "Tell kann deine Snippets gerade nicht lesen. Sie bleiben gespeichert, neue kommen erst dazu, wenn das wieder geht.")
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("snippets-problem")
            }
        }

        if companion.snippets.snippets.isEmpty {
            if companion.snippetsProblem != .unreadable {
                Text("A shortcut spoken while dictating becomes the full text automatically.")
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("snippets-empty")
                    .listRowBackground(Color.clear)
            }
        } else {
            Section {
                ForEach(companion.snippets.snippets) { snippet in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snippet.trigger)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                        Text(snippet.text)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("snippet-row")
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            companion.removeSnippet(snippet)
                            if snippetRejection != nil {
                                snippetRejection = companion.snippets.rejection(trigger: snippetTrigger)
                            }
                        }
                        .accessibilityLabel(Text(String(format: String(localized: "Remove %@"), snippet.trigger)))
                    }
                }
            }
        }
    }

    private func problemText(_ problem: TellCompanionStore.StorageProblem, unreadable: String) -> some View {
        Text(problem == .unreadable
            ? unreadable
            : String(localized: "Couldn't save the change. Check free storage and try again."))
            .font(.footnote)
            .foregroundStyle(HexTheme.danger)
            .fixedSize(horizontal: false, vertical: true)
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
        } else {
            snippetRejection = companion.snippets.rejection(trigger: snippetTrigger)
        }
    }
}
