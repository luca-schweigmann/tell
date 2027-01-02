import SwiftUI

/// Every typing fix Learn how I type gathered: find one, change the word it goes to, or delete it.
struct TypingCorrectionsView: View {
    @State private var fixes: [TypingLearnedFix] = []
    @State private var unreadable = false
    @State private var query = ""
    @State private var editing: TypingLearnedFix?
    @State private var input = ""
    @State private var failure = TypingFixChange.failed
    @State private var showsFailure = false

    var body: some View {
        let shown = Self.matching(query, in: fixes)
        List {
            Section {
                ForEach(shown) { fix in
                    Button {
                        input = fix.final
                        editing = fix
                    } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: "\(fix.typed) → \(fix.final)")
                                .foregroundStyle(HexTheme.textBase)
                            Spacer(minLength: 0)
                            Text(verbatim: "\(fix.count)×")
                                .font(.footnote)
                                .foregroundStyle(HexTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("typing-correction-row")
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Delete", systemImage: "trash", role: .destructive) { change(fix, to: nil) }
                            .tint(HexTheme.danger)
                            .accessibilityIdentifier("typing-correction-delete")
                    }
                }
            } footer: {
                if !shown.isEmpty {
                    Text("Tap a correction to change it. Tell never replaces real words by itself, it only suggests yours.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .overlay {
            if unreadable {
                ContentUnavailableView {
                    Text("Tell couldn’t read your corrections.")
                } actions: {
                    Button("Try again", action: reload)
                }
            } else if fixes.isEmpty {
                ContentUnavailableView { Text("Nothing learned yet") }
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Typing corrections")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onAppear(perform: reload)
        .alert(
            "Edit correction",
            isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }),
            presenting: editing
        ) { fix in
            TextField("Becomes…", text: $input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                // Read on tap: an alert keeps the action it opened with.
                if let target = fix.target(from: input) { change(fix, to: target) }
            }
            .disabled([nil, fix.final].contains(fix.target(from: input)))
            .accessibilityIdentifier("typing-correction-save")
        } message: { fix in
            Text("One word Tell writes for “\(fix.typed)”.")
        }
        .alert(
            Text(failure == .missing ? "This correction no longer exists." : "Couldn't save the change. Check free storage and try again."),
            isPresented: $showsFailure
        ) {
            Button("OK", role: .cancel) {}
        }
    }

    /// The fixes with `query` on either side, ignoring case, accents and which apostrophe it has.
    static func matching(_ query: String, in fixes: [TypingLearnedFix]) -> [TypingLearnedFix] {
        let query = TypingLearning.straight(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !query.isEmpty else { return fixes }
        return fixes.filter { $0.typed.localizedStandardContains(query) || $0.id.final.localizedStandardContains(query) }
    }

    private func change(_ fix: TypingLearnedFix, to target: String?) {
        Task {
            let result = await TypingJournal.change(fix, to: target)
            reload()
            if result != .saved {
                failure = result
                showsFailure = true
            }
        }
    }

    private func reload() {
        let snapshot = TypingJournal.read()
        unreadable = snapshot == nil
        fixes = snapshot?.learnedTypingFixes ?? []
    }
}
