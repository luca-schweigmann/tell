import SwiftUI
import UIKit

// 1.0.2: the pages that make Tell yours before the practice: the start settings, the
// „Mauritz-Moment“ (real feedback: the one name every app gets wrong), and on the last page
// what else Tell does on all four platforms.

/// Where the last page's overview can jump once onboarding ends.
enum OnboardingDestination: Equatable {
    case words
    case meetings
    case sync
}

/// The card onboarding's pages put their rows on.
private struct OnboardingCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))
    }
}

// MARK: - Start settings

/// Style and language (both work as they are) plus optional device sync by QR code. Nothing
/// here waits: Weiter and Skip both move on, and everything stays in Settings.
struct OnboardingPreferencesPage: View {
    @Bindable var dictation: DictationController
    let companion: TellCompanionStore
    let model: OnboardingModel
    let onNext: () -> Void
    @State private var showsSync = false

    var body: some View {
        VStack(spacing: 0) {
            OnboardingTopBar(model: model, onSkip: onNext)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 8) {
                        OnboardingTitle("So schreibt Tell")
                        Text("Passt schon so. Du kannst alles später in den Einstellungen ändern.")
                            .font(.body)
                            .foregroundStyle(HexTheme.textMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .onboardingStagger(1)

                    OnboardingCard {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Stil")
                                    .font(.body)
                                    .foregroundStyle(HexTheme.textBase)
                                Text(dictation.style.shortHint)
                                    .font(.footnote)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Menu {
                                ForEach(DictationStyle.allCases, id: \.self) { candidate in
                                    Button {
                                        dictation.setStyle(candidate)
                                    } label: {
                                        if dictation.style == candidate {
                                            Label(candidate.label, systemImage: "checkmark")
                                        } else {
                                            Text(candidate.label)
                                        }
                                    }
                                }
                            } label: {
                                SettingsMenuValue(value: dictation.style.label)
                            }
                            .accessibilityIdentifier("onboarding-style")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 56)

                        DictationLanguageRow(dictation: dictation)
                    }
                    .onboardingStagger(2)

                    OnboardingCard {
                        Button {
                            showsSync = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "qrcode")
                                    .font(.body)
                                    .foregroundStyle(HexTheme.textBase)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(companion.sync.isConnected ? "Geräte gekoppelt" : "Mit dem Desktop koppeln")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(HexTheme.textBase)
                                    Text("Optional · Mac, Windows, Linux · per QR-Code")
                                        .font(.footnote)
                                        .foregroundStyle(HexTheme.textMuted)
                                }
                                Spacer(minLength: 8)
                                if companion.sync.isConnected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.title3.weight(.medium))
                                        .foregroundStyle(HexTheme.success)
                                } else {
                                    OnboardingPill(title: "Koppeln")
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 64)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OnboardingPressStyle())
                        .accessibilityIdentifier("onboarding-sync")
                    }
                    .onboardingStagger(3)

                    Label {
                        Text("Musik bleibt unberührt: Tell öffnet das Mikrofon nur, während du diktierst, und gibt es sofort wieder frei.")
                    } icon: {
                        Image(systemName: "music.note")
                    }
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .onboardingStagger(4)
                }
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)

            OnboardingPrimaryButton(title: "Weiter", action: onNext)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .onboardingStagger(5)
        }
        .sheet(isPresented: $showsSync) {
            OnboardingSyncSheet(companion: companion)
        }
    }
}

/// Geräte-Sync from onboarding, in its own navigation so its `tell-mcp` link works too.
struct OnboardingSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    let companion: TellCompanionStore

    var body: some View {
        NavigationStack {
            TellDeviceSyncView(companion: companion)
                .navigationDestination(for: TellSettingsDestination.self) { destination in
                    if destination == .agents {
                        TellAgentsInfoView()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Fertig") { dismiss() }
                            .foregroundStyle(HexTheme.textBase)
                    }
                }
        }
        .tint(HexTheme.textBase)
    }
}

// MARK: - Der Mauritz-Moment

/// One word Tell should get right from the first dictation: a name, a brand, a term. „Merken“
/// saves it straight into `Wörter` (the same glossary as the keyboard and sync), with an
/// optional „gehört als“ (`Moritz` → `Mauritz`); then a field to try it right here.
/// Skippable at every point.
struct OnboardingWordPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let companion: TellCompanionStore
    let model: OnboardingModel
    let onNext: () -> Void

    private enum Field: Hashable { case term, heard, test }

    @State private var term = OnboardingFixture.current == .wordSaved ? "Mauritz" : ""
    @State private var heard = OnboardingFixture.current == .wordSaved ? "Moritz" : ""
    @State private var saved: String? = OnboardingFixture.current == .wordSaved ? "Mauritz" : nil
    @State private var alreadyKnown = false
    @State private var invalid = false
    @State private var testText = ""
    @FocusState private var focus: Field?

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var testMatches: Bool {
        guard let saved else { return false }
        return testText.localizedCaseInsensitiveContains(saved)
    }

    var body: some View {
        VStack(spacing: 0) {
            OnboardingTopBar(model: model, onSkip: saved == nil ? onNext : nil)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 8) {
                        Text("Wie heißt du? Oder welches Wort schreibt jede App falsch?")
                            .font(.title2.weight(.semibold))
                            .tracking(-0.3)
                            .foregroundStyle(HexTheme.textBase)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Tell merkt es sich für Diktat, Tastatur und alle gekoppelten Geräte.")
                            .font(.body)
                            .foregroundStyle(HexTheme.textMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .onboardingStagger(1)

                    OnboardingCard {
                        wordField(
                            title: "Richtig geschrieben",
                            prompt: "z. B. Mauritz",
                            text: $term,
                            field: .term,
                            capitalization: .words
                        )
                        Rectangle().fill(HexTheme.borderWeak).frame(height: 0.5).padding(.leading, 16)
                        wordField(
                            title: "Gehört als (optional)",
                            prompt: "z. B. Moritz",
                            text: $heard,
                            field: .heard,
                            capitalization: .never
                        )
                    }
                    .disabled(saved != nil)
                    .opacity(saved != nil ? 0.6 : 1)
                    .onboardingStagger(2)

                    if invalid {
                        note(icon: "exclamationmark.circle", "Ein Wort oder Name in einer Zeile, höchstens 64 Zeichen.")
                    }

                    if let saved {
                        confirmation(for: saved)
                            .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                }
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)

            Group {
                if saved == nil {
                    OnboardingPrimaryButton(title: "Merken", enabled: canSave, action: remember)
                        .accessibilityIdentifier("onboarding-word-remember")
                } else {
                    OnboardingPrimaryButton(title: "Weiter", action: onNext)
                        .accessibilityIdentifier("onboarding-word-next")
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
            .onboardingStagger(3)
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: saved)
        .animation(HexMotion.reducedFade, value: invalid)
        .animation(HexMotion.reducedFade, value: testMatches)
        .onChange(of: term) { _, _ in invalid = false }
    }

    private func wordField(
        title: LocalizedStringKey,
        prompt: LocalizedStringKey,
        text: Binding<String>,
        field: Field,
        capitalization: TextInputAutocapitalization
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
            TextField(prompt, text: text)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .textInputAutocapitalization(capitalization)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(field == .term ? .next : .done)
                .onSubmit {
                    if field == .term { focus = .heard } else if canSave { remember() }
                }
                .accessibilityIdentifier(field == .term ? "onboarding-word-term" : "onboarding-word-heard")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func confirmation(for saved: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(HexTheme.success)
                Text(alreadyKnown
                    ? "Kennt Tell schon. Probier es gleich aus. Alle Wörter findest du jederzeit im Tab Wörter."
                    : "Gemerkt. Probier es gleich aus. Alle Wörter findest du jederzeit im Tab Wörter.")
                    .font(.body)
                    .foregroundStyle(HexTheme.textBase)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)

            TextField("Tell-Taste, dann „\(saved)“ sagen", text: $testText, axis: .vertical)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .lineLimit(1...3)
                .focused($focus, equals: .test)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(TellTheme.surfaceSubtle, in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous))
                .accessibilityIdentifier("onboarding-word-test")

            if testMatches {
                note(icon: "sparkles", "„\(saved)“, genau so.")
            }
        }
        .padding(16)
        .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))
    }

    private func note(icon: String, _ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: icon)
        }
        .font(.subheadline)
        .foregroundStyle(HexTheme.textMuted)
        .padding(.horizontal, 4)
        .transition(.opacity)
    }

    private func remember() {
        guard saved == nil else { return }
        switch companion.rememberWord(term, heardAs: heard) {
        case .saved(let written):
            alreadyKnown = false
            saved = written
        case .alreadyKnown(let written):
            alreadyKnown = true
            saved = written
        case .invalid:
            invalid = true
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        guard !OnboardingFixture.isSnapshot else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focus = .test }
    }
}

// MARK: - What Tell does

/// The last page's compact overview: four things Tell does on iPhone, Mac, Windows and Linux,
/// three of them a tap away, and the one-line `tell-mcp` pointer for power users.
struct OnboardingCapabilities: View {
    let onOpen: (OnboardingDestination?) -> Void

    private struct Item: Identifiable {
        let id: String
        let icon: String
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
        let destination: OnboardingDestination?
    }

    private let items: [Item] = [
        Item(id: "dictate", icon: "waveform", title: "Diktieren überall",
             detail: "Tell-Taste in jeder App, auch am Desktop", destination: nil),
        Item(id: "words", icon: "character.book.closed", title: "Wörter & Snippets",
             detail: "Namen richtig, Textbausteine per Kurzwort", destination: .words),
        Item(id: "meetings", icon: "person.2", title: "Meetings & Clips",
             detail: "Aufnehmen, zusammenfassen, finden", destination: .meetings),
        Item(id: "sync", icon: "qrcode", title: "Geräte-Sync per QR-Code",
             detail: "Wörter, Snippets und Meetings überall", destination: .sync),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Was Tell alles kann")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .padding(.horizontal, 4)

            OnboardingCard {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Rectangle().fill(HexTheme.borderWeak).frame(height: 0.5).padding(.leading, 52)
                    }
                    if let destination = item.destination {
                        Button { onOpen(destination) } label: { row(item, chevron: true) }
                            .buttonStyle(OnboardingPressStyle())
                            .accessibilityIdentifier("onboarding-open-\(item.id)")
                    } else {
                        row(item, chevron: false)
                    }
                }
            }

            Text("Tipp für Mac, Windows und Linux: Mit `tell-mcp` verbindest du deine Diktate, Meetings und Wörter mit Coding-Agents.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private func row(_ item: Item, chevron: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.icon)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(HexTheme.textBase)
                Text(item.detail)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(HexTheme.textFaint)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
