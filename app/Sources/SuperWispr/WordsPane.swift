import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TellCore
import TellMeetings

// MARK: - Wörter (T11: Wörterbuch und Snippets, eine ruhige Liste, keine Technik auf der Fläche)

enum WordsSegment: String, CaseIterable, Identifiable {
    case dictionary, snippets
    var id: String { rawValue }
    var title: String { self == .dictionary ? "Wörterbuch" : "Snippets" }
}

/// Ein Wort im Wörterbuch: Schreibweise plus alles, was Tell dafür gehört hat (Korrekturen).
/// Ein Begriff, der Ziel einer Korrektur ist, erscheint genau einmal (keine Dopplung, keine Chips).
struct WordEntry: Identifiable, Equatable {
    let term: String
    /// Korrekturen auf diesen Begriff (gehört → Schreibweise, Schreibweise wie im Glossar)
    var heard: [LocalGlossaryData.Alias]
    /// steht als Begriff im Glossar (sonst nur als Korrektur-Ziel)
    let isTerm: Bool
    let id: String

    init(term: String, heard: [LocalGlossaryData.Alias], isTerm: Bool) {
        self.term = term
        self.heard = heard
        self.isTerm = isTerm
        id = WordList.key(term)
    }

    /// Unterzeile, z. B. `gehört als: graph ql` (nil ohne Korrektur)
    var heardLine: String? { heard.isEmpty ? nil : "gehört als: " + heard.map(\.heard).joined(separator: ", ") }
}

enum WordList {
    /// Vergleichsform: Groß/Klein und Akzente egal („Graphql“ = „GraphQL“)
    static func key(_ s: String) -> String { MeetingSearch.fold(s.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// Begriffe und Korrekturen zu einer Liste: je Schreibweise genau ein Eintrag, alphabetisch.
    static func entries(_ g: LocalGlossaryData) -> [WordEntry] {
        var byKey: [String: WordEntry] = [:]
        var order: [String] = []
        for term in g.terms {
            let entry = WordEntry(term: term, heard: [], isTerm: true)
            guard !entry.id.isEmpty else { continue }
            if byKey.updateValue(entry, forKey: entry.id) == nil { order.append(entry.id) }
        }
        for alias in g.aliasList {
            let entry = WordEntry(term: alias.fixed, heard: [], isTerm: false)
            guard !entry.id.isEmpty else { continue }
            if byKey[entry.id] == nil { order.append(entry.id) }
            byKey[entry.id, default: entry].heard.append(alias)
        }
        return order.compactMap { byKey[$0] }
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
    }
}

struct WordsPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var newTerm = ""
    @State private var newHeard = ""
    @State private var newTrigger = ""
    @State private var newSnippetText = ""
    @State private var note: String?
    @State private var noteIsWarning = false
    @State private var flash: String?
    /// Nach dem Hinzufügen steht der Cursor wieder im ersten Feld, bereit für den nächsten Eintrag
    @State private var editing: Snippet?
    @FocusState private var firstField: Bool

    private var glossary: LocalGlossaryData { state.localGlossary }
    private var entries: [WordEntry] { state.wordEntries }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: MainSection.words.title) {
                HStack(spacing: 8) {
                    Picker("Ansicht", selection: $state.wordsSegment) {
                        ForEach(WordsSegment.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    WordsMoreMenu(state: state, settings: settings, export: exportFile, import: importFile)
                }
            }
            Group {
                switch state.wordsSegment {
                case .dictionary: dictionary
                case .snippets: snippetList
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .task {
            await state.reloadLocalGlossary(); state.reloadSnippets()
            // Genauer erkennen ist an, das Zusatzmodell fehlt: lädt von selbst (statt eines Laden-Knopfs)
            if settings.vocabularyBoost, !state.ctcModelAvailable, state.ctcDownloadProgress == nil, !state.previewLocalGlossary {
                state.onDownloadCtcModel()
            }
        }
        .onChange(of: state.wordsSegment) { _, _ in say(nil) }
    }

    // MARK: Wörterbuch

    private var dictionary: some View {
        VStack(alignment: .leading, spacing: 0) {
            WordsInputBar(addLabel: "Begriff hinzufügen", canAdd: !trimmed(newTerm).isEmpty, onAdd: add) {
                TextField("Begriff", text: $newTerm, prompt: Text("z. B. Gnocchi oder ein Name"))
                    .focused($firstField)
                    .onSubmit(add)
                WordsInputDivider()
                TextField("Gehört als", text: $newHeard, prompt: Text("gehört als (optional)"))
                    .frame(width: 170)
                    .onSubmit(add)
            }
            noteLine
            WordsList(ids: entries.map(\.id), highlight: $state.wordsHighlight, flash: $flash) {
                if entries.isEmpty {
                    WordsEmpty(symbol: "character.book.closed", title: "Noch keine Wörter", text: Self.emptyDictionaryCopy)
                }
                ForEach(entries) { e in
                    WordsRow(title: e.term, subtitle: e.heardLine, highlighted: flash == e.id,
                             removeLabel: "„\(e.term)“ entfernen") { remove(e) }
                        .id(e.id)
                }
            }
            if let note = Self.learnedNote(autoLearn: settings.autoLearn, hasEntries: !entries.isEmpty) {
                Text(note)
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
                    .padding(.horizontal, DS.pageHorizontal)
                    .padding(.top, DS.Clip.gap)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: Snippets

    private var snippetList: some View {
        VStack(alignment: .leading, spacing: 0) {
            WordsInputBar(addLabel: "Snippet hinzufügen", canAdd: !trimmed(newTrigger).isEmpty && !trimmed(newSnippetText).isEmpty,
                          onAdd: addSnippet) {
                TextField("Auslöser", text: $newTrigger, prompt: Text("Du sagst, z. B. Signatur"))
                    .focused($firstField)
                    .frame(width: 170)
                    .onSubmit(addSnippet)
                WordsInputDivider()
                TextField("Text", text: $newSnippetText, prompt: Text("Tell fügt ein, z. B. Viele Grüße"))
                    .onSubmit(addSnippet)
            }
            noteLine
            WordsList(ids: state.snippets.map(\.id), highlight: $state.wordsHighlight, flash: $flash) {
                if state.snippets.isEmpty {
                    WordsEmpty(symbol: "text.quote", title: "Noch keine Snippets", text: Self.emptySnippetsCopy)
                }
                ForEach(state.snippets) { sn in
                    WordsRow(title: sn.trigger, subtitle: Self.preview(sn.text), subtitleHelp: sn.text, highlighted: flash == sn.id,
                             removeLabel: "Snippet „\(sn.trigger)“ löschen", onEdit: { edit(sn) }) { removeSnippet(sn) }
                        .id(sn.id)
                }
            }
        }
    }

    @ViewBuilder private var noteLine: some View {
        if let note {
            Text(note)
                .font(DS.Typo.rowSubtitle)
                .foregroundStyle(noteIsWarning ? DS.warning : DS.detail)
                .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
                .padding(.horizontal, DS.pageHorizontal + 4)
                .padding(.top, 6)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: Aktionen

    private func trimmed(_ t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func say(_ text: String?, warning: Bool = false) { note = text; noteIsWarning = warning }

    /// Begriff, optional mit „gehört als“ (dann als Korrektur, der Begriff kommt mit)
    private func add() {
        let t = trimmed(newTerm), h = trimmed(newHeard)
        guard !t.isEmpty else { return }
        Task {
            let ok = h.isEmpty ? await state.addGlossaryTerm(t) : await state.setGlossaryAlias(heard: h, fixed: t)
            if ok { newTerm = ""; newHeard = ""; firstField = true; say(nil); flash = WordList.key(t) }
            else if h.isEmpty, entries.contains(where: { $0.id == WordList.key(t) }) { say("„\(t)“ steht schon drin.") }
            else { say("„\(t)“ ließ sich nicht speichern.", warning: true) }
        }
    }

    /// Eintrag samt allen Korrekturen darauf entfernen (erst die Korrekturen, dann der Begriff)
    private func remove(_ e: WordEntry) {
        Task {
            var ok = true
            for a in e.heard { ok = await state.forgetGlossaryAlias(heard: a.heard, fixed: a.fixed) && ok }
            if e.isTerm, state.localGlossary.terms.contains(e.term) { ok = await state.removeGlossaryTerm(e.term) && ok }
            if !ok { say("„\(e.term)“ ließ sich nicht ganz entfernen.", warning: true) }
        }
    }

    private func addSnippet() {
        let t = trimmed(newTrigger), body = trimmed(newSnippetText)
        guard !t.isEmpty, !body.isEmpty else { return }
        switch state.addSnippet(trigger: t, text: body) {
        case .added, .updated:
            // anderer Auslöser: der alte Eintrag ist damit ersetzt
            if let old = editing, let now = state.snippets.first(where: { $0.trigger == t }), now.id != old.id { removeSnippet(old) }
            editing = nil; newTrigger = ""; newSnippetText = ""; firstField = true; say(nil)
        case .invalid(let why): say(why, warning: true)
        }
    }

    /// Klick auf ein Snippet holt es zum Ändern in die Eingabezeile. Was dort schon getippt ist, bleibt.
    private func edit(_ sn: Snippet) {
        guard editing != nil || (trimmed(newTrigger).isEmpty && trimmed(newSnippetText).isEmpty) else { return }
        editing = sn; newTrigger = sn.trigger; newSnippetText = sn.text; firstField = true
        say("Ändern und mit Return sichern.")
    }

    private func removeSnippet(_ sn: Snippet) {
        guard state.removeSnippet(sn) else { say("„\(sn.trigger)“ ließ sich nicht löschen.", warning: true); return }
        // stand es gerade zum Ändern oben, würde Return es wieder anlegen
        if editing?.id == sn.id { editing = nil; newTrigger = ""; newSnippetText = ""; say(nil) }
    }

    /// Export: Wörterbuch als Datei, die Snippets daneben (ohne Wörter nur die Snippets). Mitnehmen ohne Cloud.
    private func exportFile() {
        let hasGlossary = !glossary.isEmpty, hasSnippets = !state.snippets.isEmpty
        guard hasGlossary || hasSnippets else { say("Noch nichts zum Exportieren."); return }
        let panel = NSSavePanel()
        panel.title = hasGlossary ? "Wörterbuch exportieren" : "Snippets exportieren"
        panel.nameFieldStringValue = hasGlossary ? "Wörterbuch.json" : "Snippets.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var ok = true, second: URL?
        if hasGlossary { ok = state.exportGlossary(to: url) }
        if hasSnippets {
            let target = hasGlossary ? Self.besides(url) : url
            if hasGlossary { second = target }
            ok = ok && state.exportSnippets(to: target)
        }
        guard ok else { say("Die Datei ließ sich nicht schreiben.", warning: true); return }
        say("Exportiert: " + Self.exportNote(terms: hasGlossary ? glossary.terms.count : nil, aliases: glossary.aliases.count,
                                             snippets: hasSnippets ? state.snippets.count : nil)
            + (second.map { " Die Snippets liegen daneben in „\($0.lastPathComponent)“." } ?? ""))
    }

    /// Zweite Datei neben der gewählten, nie über eine vorhandene: Nach ihr hat niemand gefragt.
    static func besides(_ url: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        let dir = url.deletingLastPathComponent(), base = url.deletingPathExtension().lastPathComponent + " Snippets"
        var out = dir.appendingPathComponent("\(base).json"), n = 2
        while exists(out.path) { out = dir.appendingPathComponent("\(base) \(n).json"); n += 1 }
        return out
    }

    /// Import: eine oder beide Dateien, die Art erkennt Tell am Inhalt.
    private func importFile() {
        let panel = NSOpenPanel()
        panel.title = "Wörter oder Snippets importieren"
        panel.prompt = "Importieren"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task {
            var notes: [String] = []
            for url in urls {
                if let data = try? Data(contentsOf: url), let file = SnippetStore.parse(data) {
                    notes.append(Self.snippetImportNote(state.importSnippets(file)))
                } else if let r = await state.importGlossary(from: url) {
                    notes.append(Self.importNote(r))
                } else {
                    say("„\(url.lastPathComponent)“ enthält weder Wörter noch Snippets.", warning: true); return
                }
            }
            say(notes.joined(separator: " "))
        }
    }

    // MARK: Texte (rein, vom Selftest geprüft)

    static let emptyDictionaryCopy = "Wie heißt jemand, den du oft erwähnst? Bring Tell die richtige Schreibweise bei."
    static let emptySnippetsCopy = "Ein Wort für einen ganzen Text. Sage „Meine Adresse“ und Tell setzt sie ein."
    static let snippetHint = emptySnippetsCopy

    /// Gelerntes bleibt in der Liste sichtbar und löschbar, auch wenn automatisches Lernen aus ist.
    static func learnedNote(autoLearn: Bool, hasEntries: Bool) -> String? {
        guard hasEntries, !autoLearn else { return nil }
        return "Automatisches Lernen ist aus. Gemerkte Wörter bleiben hier sichtbar und lassen sich jederzeit löschen."
    }

    /// Eine Zeile Vorschau (Zeilenumbrüche als Leerzeichen)
    nonisolated static func preview(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression)
    }

    static func exportNote(terms: Int?, aliases: Int, snippets: Int?) -> String {
        var parts: [String] = []
        if let terms { parts.append(summary(terms: terms, aliases: aliases)) }
        if let snippets { parts.append("\(snippets) \(snippets == 1 ? "Snippet" : "Snippets")") }
        return parts.joined(separator: " und ") + "."
    }

    static func snippetImportNote(_ r: SnippetStore.MergeResult) -> String {
        if r.isEmpty { return "Keine neuen Snippets." }
        let n = r.added + r.updated
        return "Snippets: \(n) übernommen" + (r.removed > 0 ? ", \(r.removed) gelöscht." : ".")
    }

    static func summary(terms: Int, aliases: Int) -> String {
        "\(terms) \(terms == 1 ? "Begriff" : "Begriffe"), \(aliases) \(aliases == 1 ? "Korrektur" : "Korrekturen")"
    }

    static func importNote(_ r: LocalGlossaryStore.MergeResult) -> String {
        var text = r.isEmpty ? "Nichts Neues in der Datei." : "Übernommen: \(summary(terms: r.terms, aliases: r.aliases))."
        if r.skippedAliases > 0 { text += " Korrekturen lernt Tell selbst." }
        return text
    }

    /// Titel des stillen Menüpunkts fürs genauere Erkennen eigener Wörter (lädt einmalig ein Zusatzmodell)
    static func precisionTitle(downloading: Double?) -> String {
        "Eigene Wörter genauer erkennen" + (downloading.map { " (lädt \(AppState.percent($0)))" } ?? "")
    }
}

/// `…` im Wörter-Kopf: Import, Export und ein stiller Schalter fürs genauere Erkennen (ohne Technikwort)
struct WordsMoreMenu: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    let export: () -> Void
    let `import`: () -> Void

    var body: some View {
        MoreMenuButton(help: "Importieren, Exportieren und Erkennung") {
            [
                .init(title: "Importieren …", action: `import`),
                .init(title: "Exportieren …", enabled: !(state.localGlossary.isEmpty && state.snippets.isEmpty), action: export),
            ] + (settings.asrEngine == .parakeet ? [   // ohne Wirkung bei Cohere
                .separator,
                .init(title: WordsPane.precisionTitle(downloading: state.ctcDownloadProgress), checked: settings.vocabularyBoost) {
                    settings.vocabularyBoost.toggle()
                },
            ] : [])
        }
    }
}

/// Eingabezeile oben (Things „Neues To-do“): eingelassenes Feld, Return fügt hinzu, `+` am Ende.
struct WordsInputBar<Fields: View>: View {
    let addLabel: String
    let canAdd: Bool
    let onAdd: () -> Void
    @ViewBuilder var fields: Fields

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(DS.detail)
            fields
                .textFieldStyle(.plain)
                .font(DS.Typo.rowTitle)
                .labelsHidden()
            Button(action: onAdd) {
                Image(systemName: "return").font(.system(size: 11.5, weight: .medium))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(canAdd ? Color.primary.opacity(0.7) : DS.detail.opacity(0.35))
            .disabled(!canAdd)
            .help(addLabel)
            .accessibilityLabel(addLabel)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.inset))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
        .frame(maxWidth: DS.contentMaxWidth)
        .padding(.horizontal, DS.pageHorizontal)
        .frame(maxWidth: .infinity)
    }
}

struct WordsInputDivider: View {
    var body: some View { Rectangle().fill(DS.hairline).frame(width: 1, height: 18) }
}

/// Liste unter dem Eingabefeld: springt zum Eintrag aus der Suche und hinterlegt ihn kurz
struct WordsList<Rows: View>: View {
    let ids: [String]
    @Binding var highlight: String?
    @Binding var flash: String?
    @ViewBuilder var rows: Rows

    var body: some View {
        ScrollViewReader { proxy in
            TellScrollView {
                LazyVStack(alignment: .leading, spacing: 0) { rows }
                    .frame(maxWidth: DS.contentMaxWidth)
                    .padding(.horizontal, DS.pageHorizontal - 8)
                    .padding(.top, 10)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
            }
            .onAppear { reveal(highlight, proxy) }
            .onChange(of: highlight) { _, id in reveal(id, proxy) }
            .onChange(of: flash) { _, id in
                guard let id else { return }
                Task {
                    try? await Task.sleep(for: .seconds(1.6))
                    if flash == id { withAnimation(DS.Motion.respecting(.easeOut(duration: 0.25))) { flash = nil } }
                }
            }
        }
    }

    private func reveal(_ id: String?, _ proxy: ScrollViewProxy) {
        guard let id else { return }
        highlight = nil
        guard ids.contains(id) else { return }
        proxy.scrollTo(id, anchor: .center)
        flash = id
    }
}

/// Rahmenlose Zeile: Titel primär, darunter höchstens eine sekundäre Zeile; Löschen erscheint beim Überfahren.
struct WordsRow: View {
    let title: String
    var subtitle: String?
    var subtitleHelp: String?
    var highlighted = false
    let removeLabel: String
    var onEdit: (() -> Void)?
    let onRemove: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 10) {
            if let onEdit {
                Button(action: onEdit) { label }.buttonStyle(.plain)
            } else { label }
            RemoveButton(label: removeLabel, action: onRemove)
                .opacity(hover ? 1 : 0)
                .allowsHitTesting(hover)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: DS.rowMinHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(highlighted ? DS.sidebarSelection : (hover ? DS.rowHover : Color.clear)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .contextMenu {
            if let onEdit { Button("Ändern", action: onEdit) }
            Button(removeLabel, action: onRemove)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Entfernen", onRemove)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(DS.Typo.rowTitle.weight(.medium)).lineLimit(1).truncationMode(.middle)
            if let subtitle {
                Text(subtitle).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail).lineLimit(1).truncationMode(.tail)
                    .help(subtitleHelp ?? subtitle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Ruhiger Leerzustand der Wörter-Listen
struct WordsEmpty: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(DS.detail)
            Text(title).font(.system(size: 13, weight: .medium))
            Text(text).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}
