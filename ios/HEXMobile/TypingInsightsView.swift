import SwiftUI

/// What Learn how I type has gathered so far, with a way to erase it.
struct TypingInsightsView: View {
    @State private var snapshot = TypingJournalSnapshot()
    @State private var disabledFixes: Set<String> = []
    @State private var confirmingDelete = false
    @State private var unreadable = false
    @State private var deleteFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(summary)
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)

            if unreadable {
                Button("Try again", action: reload)
                    .frame(minHeight: 44)
            }

            if !dictationFixes.isEmpty {
                section("Dictation fixes Tell learned") {
                    ForEach(dictationFixes) { fix in
                        Toggle(isOn: isApplied(fix)) {
                            HStack {
                                Text("\(fix.heard) → \(fix.meant)")
                                    .font(.subheadline)
                                    .foregroundStyle(HexTheme.textBase)
                                Spacer()
                                Text("\(fix.count)×")
                                    .font(.footnote)
                                    .foregroundStyle(HexTheme.textMuted)
                            }
                        }
                        .tint(nil)
                    }
                }
            }

            if !snapshot.dictationOutcomes.isEmpty {
                section("Dictation") {
                    row(String(localized: "Kept as is"), detail: share(of: .kept))
                    row(String(localized: "Edited"), detail: share(of: .edited))
                }
            }

            let typingFixes = snapshot.learnedTypingFixes
            if !typingFixes.isEmpty {
                section("Words you fix most") {
                    ForEach(typingFixes.prefix(5)) { fix in
                        row("\(fix.typed) → \(fix.final)", detail: "\(fix.count)×")
                    }
                    NavigationLink {
                        TypingCorrectionsView()
                    } label: {
                        HStack {
                            Text("Show and edit all")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(HexTheme.textBase)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(HexTheme.textMuted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("typing-corrections-open")
                }
            }

            if !missedKeys.isEmpty {
                section("Where you tap off-center") {
                    ForEach(missedKeys, id: \.key) { item in
                        row(item.key.uppercased(), detail: item.direction)
                    }
                }
            }

            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Text("Delete what Tell learned")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(!unreadable && snapshot.isEmpty && disabledFixes.isEmpty)
            .confirmationDialog("Delete what Tell learned?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive) {
                    Task {
                        deleteFailed = await !TypingJournal.delete()
                        reload()
                    }
                }
            }
            .alert("Couldn't delete everything. Try again.", isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            }
        }
        .onAppear(perform: reload)
    }

    private var summary: String {
        if unreadable {
            return String(localized: "Tell couldn’t read your corrections.")
        }
        if snapshot.isEmpty {
            return String(localized: "Nothing learned yet")
        }
        let taps = snapshot.tapCount
        let fixes = snapshot.corrections.filter(\.teaches).count
        let dictations = snapshot.dictationOutcomes.count
        return dictations == 1
            ? String(localized: "\(taps) taps, \(fixes) typing fixes and 1 dictation learned")
            : String(localized: "\(taps) taps, \(fixes) typing fixes and \(dictations) dictations learned")
    }

    /// Learned fixes, most used first; each can be switched off.
    private var dictationFixes: [DictationLearnedFix] {
        Array(snapshot.learnedDictationFixes
            .sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
            .prefix(12))
    }

    private func isApplied(_ fix: DictationLearnedFix) -> Binding<Bool> {
        Binding(
            get: { !disabledFixes.contains(fix.id) },
            set: { applied in
                if applied {
                    disabledFixes.remove(fix.id)
                } else {
                    disabledFixes.insert(fix.id)
                }
                TypingJournalSettings().disabledDictationFixes = disabledFixes
            }
        )
    }

    private func share(of outcome: DictationOutcome) -> String {
        let total = snapshot.dictationOutcomes.count
        guard total > 0 else { return "–" }
        let percent = (Double(snapshot.count(of: outcome)) / Double(total) * 100).rounded()
        return "\(Int(percent))%"
    }

    private var missedKeys: [(key: String, direction: String)] {
        snapshot.keys
            .filter { $0.value.count >= 20 }
            .map { (key: $0.key, offset: $0.value.meanOffset) }
            .filter { hypot($0.offset.dx, $0.offset.dy) >= 0.12 }
            .sorted { hypot($0.offset.dx, $0.offset.dy) > hypot($1.offset.dx, $1.offset.dy) }
            .prefix(4)
            .map { item in
                let right = abs(item.offset.dx) < 0.08 ? nil : item.offset.dx > 0
                let low = abs(item.offset.dy) < 0.08 ? nil : item.offset.dy > 0
                return (key: item.key, direction: Self.direction(low: low, right: right))
            }
    }

    /// "low and right": where taps land from the key's centre, empty when they're centred.
    private static func direction(low: Bool?, right: Bool?) -> String {
        switch (low, right) {
        case (true?, true?): String(localized: "low and right")
        case (true?, false?): String(localized: "low and left")
        case (false?, true?): String(localized: "high and right")
        case (false?, false?): String(localized: "high and left")
        case (true?, nil): String(localized: "low")
        case (false?, nil): String(localized: "high")
        case (nil, true?): String(localized: "right")
        case (nil, false?): String(localized: "left")
        case (nil, nil): ""
        }
    }

    private func reload() {
        let stored = TypingJournal.read()
        unreadable = stored == nil
        snapshot = stored ?? TypingJournalSnapshot()
        disabledFixes = TypingJournalSettings().disabledDictationFixes
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
            content()
        }
    }

    private func row(_ title: String, detail: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
            Spacer()
            Text(detail)
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
        }
    }
}
