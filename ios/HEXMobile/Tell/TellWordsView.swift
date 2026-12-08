import SwiftUI

/// Tab 3 (`Wörter`): Dictionary (custom terms + heard-as aliases, feeding Hex' `CustomVocabularySettings`
/// and `TellCore` postprocessing directly) + Tell Snippets (trigger → replacement text during dictation).
struct TellWordsView: View {
    enum Segment: String, CaseIterable, Identifiable {
        case dictionary = "Wörterbuch"
        case snippets = "Snippets"
        var id: Self { self }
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

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Ansicht", selection: $segment) {
                        ForEach(Segment.allCases) { item in
                            Text(item.rawValue).tag(item)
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
            .navigationTitle("Wörter")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Einstellungen")
                }
            }
            .alert(
                "Gehört als",
                isPresented: Binding(
                    get: { editingWord != nil },
                    set: { if !$0 { editingWord = nil } }
                ),
                presenting: editingWord
            ) { entry in
                TextField("z. B. super base", text: $aliasDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Abbrechen", role: .cancel) {}
                Button("Sichern") {
                    _ = companion.setAlias(heard: aliasDraft, written: entry.written)
                    aliasDraft = ""
                }
            } message: { entry in
                Text("Was Tell hört, wird zu „\(entry.written)“.")
            }
        }
    }

    private var dictionarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                HStack(spacing: 10) {
                    TextField("Neues Wort (z. B. Supabase, Figma)", text: $newWord)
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
                                    ? HexTheme.textFaint
                                    : HexTheme.textBase
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Wort hinzufügen")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            if companion.words.isEmpty {
                Text("Begriffe und Namen, die Tell beim Diktieren und Tippen exakt schreiben soll.")
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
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
                                    } else {
                                        Text("Antippen für „gehört als“…")
                                            .font(.caption)
                                            .foregroundStyle(HexTheme.textFaint)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                companion.removeWord(entry)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HexTheme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(HexTheme.surfaceSubtle, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(entry.written) entfernen")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }
            }

            Text("Speist direkt die Tell-Tastatur, Autokorrektur und Spracherkennung.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .padding(.horizontal, 6)
        }
    }

    private var snippetsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Neues Kürzel (z. B. mfg, termin)", text: $snippetTrigger)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { snippetTextFocused = true }

                    if !snippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        SettingsDivider(leading: 0)
                        TextField("Wird zu…", text: $snippetText, axis: .vertical)
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                            .lineLimit(2...5)
                            .focused($snippetTextFocused)
                            .submitLabel(.done)
                            .onSubmit(addSnippet)

                        HStack {
                            Spacer()
                            Button("Snippet sichern") {
                                addSnippet()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(HexTheme.bgContrast, in: Capsule())
                            .buttonStyle(.plain)
                            .disabled(snippetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .padding(16)
            }

            if companion.snippets.snippets.isEmpty {
                Text("Ein Kürzel, beim Diktieren gesprochen, wird automatisch zum vollen Text.")
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.horizontal, 6)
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
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(snippet.trigger) entfernen")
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
