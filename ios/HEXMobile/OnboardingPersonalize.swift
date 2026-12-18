import SwiftUI

/// Destination routing kept for `ContentView` compatibility after onboarding completes.
enum OnboardingDestination: Equatable {
    case words
    case meetings
    case sync
}

/// Compact 2-field sheet opened from the practice step's quiet chip ("Wort falsch geschrieben? Merken").
/// Saves a word and optional "heard as" alias straight into `TellCompanionStore`.
struct OnboardingWordCorrectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let companion: TellCompanionStore

    private enum Field: Hashable { case term, heard }

    @State private var term = ""
    @State private var heard = ""
    @State private var invalid = false
    @State private var savedTrigger = 0
    @FocusState private var focus: Field?

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    fieldRow(
                        label: LocalizedStringKey(OnboardingCopy.correctSpellingLabelKey),
                        prompt: LocalizedStringKey(OnboardingCopy.correctSpellingPromptKey),
                        text: $term,
                        field: .term,
                        capitalization: .words
                    )
                    Rectangle()
                        .fill(HexTheme.borderWeak)
                        .frame(height: 0.5)
                        .padding(.leading, 16)
                    fieldRow(
                        label: LocalizedStringKey(OnboardingCopy.heardAsLabelKey),
                        prompt: LocalizedStringKey(OnboardingCopy.heardAsPromptKey),
                        text: $heard,
                        field: .heard,
                        capitalization: .never
                    )
                }
                .background(
                    HexTheme.bgBase,
                    in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous)
                )

                if invalid {
                    Label(LocalizedStringKey(OnboardingCopy.invalidWordHintKey), systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .padding(.horizontal, 4)
                }

                Spacer(minLength: 0)

                OnboardingGlassPrimaryButton(
                    title: LocalizedStringKey(OnboardingCopy.rememberKey),
                    enabled: canSave,
                    action: save
                )
                .accessibilityIdentifier("onboarding-correction-save")
            }
            .padding(.horizontal, HexTheme.pageMargin)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle(LocalizedStringKey(OnboardingCopy.correctionSheetTitleKey))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringKey(OnboardingCopy.cancelKey)) {
                        dismiss()
                    }
                    .foregroundStyle(HexTheme.textMuted)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: savedTrigger) { _, _ in TellMomentFeedback.haptics }
        .onChange(of: term) { _, _ in invalid = false }
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { focus = .term }
        }
    }

    private func fieldRow(
        label: LocalizedStringKey,
        prompt: LocalizedStringKey,
        text: Binding<String>,
        field: Field,
        capitalization: TextInputAutocapitalization
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
            TextField(prompt, text: text, prompt: Text(prompt).foregroundStyle(HexTheme.textMuted))
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .textInputAutocapitalization(capitalization)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(field == .term ? .next : .done)
                .onSubmit {
                    if field == .term {
                        focus = .heard
                    } else if canSave {
                        save()
                    }
                }
                .accessibilityIdentifier(field == .term ? "onboarding-correction-term" : "onboarding-correction-heard")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func save() {
        switch companion.rememberWord(term, heardAs: heard) {
        case .saved, .alreadyKnown:
            savedTrigger += 1
            dismiss()
        case .invalid:
            invalid = true
        }
    }
}
