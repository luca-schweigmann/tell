import Foundation
import TellMCP
import TellMeetings

enum SettingsTarget: Hashable {
    case permissions, login, sounds, history, sync, dictationSync, updates, support
    case profiles, profileSync, fileTranscription
    case dictationKey, microphone, language, fillers, learn, keepInClipboard
    case shotKey, shotTarget, videoKey, localVideos, localMeetings, muteDictation
    case agents, access(AgentAccess.Area), connect
    case advanced(AdvancedTopic)

    var tab: SettingsTab {
        switch self {
        case .permissions, .login, .sounds, .history, .sync, .dictationSync, .updates, .support: .general
        case .profiles, .profileSync, .fileTranscription: .dictation
        case .dictationKey, .microphone, .language, .fillers, .learn, .keepInClipboard: .dictation
        case .shotKey, .shotTarget, .videoKey, .localVideos, .localMeetings, .muteDictation: .capture
        case .agents, .access, .connect: .agents
        case .advanced: .advanced
        }
    }

    /// Zeile, die nach dem Sprung leuchtet. Der Diktat-Abgleich steht im Sync-Fenster hinter der Sync-Zeile.
    var anchor: SettingsTarget {
        self == .dictationSync ? .sync : self
    }
}

struct SettingsSearchIndex {
    struct Hit: Identifiable {
        let id: SettingsTarget
        let title: String
        let summary: String
        private let heading: String
        private let terms: String
        /// Ganze Wörter, damit „CLI“ den Terminal-Befehl vor „Clipboard“ findet
        private let tokens: Set<String>

        init(_ id: SettingsTarget, _ title: String, _ summary: String, _ aliases: String = "") {
            self.id = id
            self.title = title
            self.summary = summary
            heading = MeetingSearch.fold(title)
            terms = MeetingSearch.fold([title, aliases, summary, id.tab.title].joined(separator: " "))
            tokens = Set(CommandSearchIndex.terms(terms))
        }

        func namesWholeWords(_ words: [String]) -> Bool { words.allSatisfy(tokens.contains) }

        func score(_ words: [String]) -> Int? {
            guard words.allSatisfy(terms.contains) else { return nil }
            let query = words.joined(separator: " ")
            if heading == query || MeetingSearch.fold(id.tab.title) + " " + heading == query { return 3 }
            if heading.hasPrefix(words[0]) { return 2 }
            return words.allSatisfy(heading.contains) ? 1 : 0
        }
    }

    static let entries: [Hit] = [
        Hit(.permissions, "Mikrofon, Tastatur und Bildschirm erlauben", "Fehlende Rechte erteilen", "Berechtigungen Bedienungshilfen Freigabe"),
        Hit(.login, "Beim Anmelden starten", "Tell automatisch öffnen", "Autostart Anmeldeobjekte Login"),
        Hit(.sounds, "Töne abspielen", "Start und Stopp hören", "Sound Bestätigungstöne Toene"),
        Hit(.history, "Verlauf speichern", "Für Inkognito ausschalten", "Diktate Historie Text Ton löschen"),
        Hit(.sync, "Mit iPhone und anderen Geräten abgleichen", "Geräte verbinden und verwalten", "Sync synchronisieren Abgleich Geräte-Sync Handy Laptop"),
        Hit(.dictationSync, "Diktate zwischen iPhone und Mac abgleichen", "Text vom Handy für Agents auf dem Mac",
            "Diktat-Sync Diktatsync Handy Laptop Agents TellSync Relay nur Text teilen synchronisieren"),
        Hit(.updates, "Updates", "Nach neuen Versionen suchen", "Aktualisieren"),
        Hit(.support, "Tell unterstützen", "Kaffee spendieren", "Spenden"),
        Hit(.profiles, "Diktierprofile", "Erkennung, Wörter und Ziel je App oder Website",
            "Profil Modus Modi Mode Modes Superwhisper Auto-Switch automatisch wechseln App Website Domain Kurztaste Control Option Ziel Programm einfügen"),
        Hit(.profileSync, "Diktierprofile mit dem iPhone abgleichen", "Diktierprofile auf allen Geräten gleich",
            "Profil-Sync Profilsync Modus synchronisieren"),
        Hit(.fileTranscription, "Audio- und Videodateien transkribieren", "Datei in den Verlauf ziehen",
            "Datei Dateien MP3 M4A WAV MOV MP4 Aufnahme Import importieren Sprachmemo Podcast neu verarbeiten"),
        Hit(.dictationKey, "Taste zum Diktieren", "Mit Esc die Aufnahme abbrechen", "Hotkey Tastenkürzel Shortcut Escape"),
        Hit(.microphone, "Mikrofon", "Eingang wählen oder testen", "Audio Pegel Mic Bluetooth"),
        Hit(.language, "Sprache", "Eine oder mehrere Diktiersprachen wählen", "Language Deutsch Englisch"),
        Hit(.fillers, "Füllwörter weglassen", "Mit Cohere bereinigt oder wörtlich diktieren", "Schreibweise Fuellwoerter"),
        Hit(.learn, "Aus meinen Korrekturen lernen", "Eigene Wörter übernehmen", "Automatisch lernen"),
        Hit(.keepInClipboard, "Diktat in Zwischenablage behalten", "Diktierten Text mit ⌘V noch einmal einfügen", "Clipboard Kopieren Kopie Diktate auch kopieren Raycast"),
        Hit(.shotKey, "Taste für App-Shots", "Fenster mit Kommentar aufnehmen", "Hotkey Screenshot Bildschirmaufnahme Appshot Ziel T3 Code"),
        Hit(.shotTarget, "App-Shot geht an", "Bild und Text an einen Agent senden oder in die Zwischenablage kopieren", "T3 Code"),
        Hit(.videoKey, "Taste für Videos", "Videoaufnahme starten", "Hotkey Tastenkürzel Clips"),
        Hit(.localVideos, "Neue Videos nur auf diesem Mac", "Videos lokal behalten", "Teilen Schutz Clips"),
        Hit(.localMeetings, "Neue Meetings nur auf diesem Mac", "Meetings lokal behalten", "Teilen Schutz Besprechung"),
        Hit(.muteDictation, "Diktate nicht im Meeting mitschreiben", "Mikrofonspur beim Diktieren stummschalten", "Meetings stumm"),
        Hit(.agents, "KI-Agents dürfen Tell lesen", "Zugriff für Programme erlauben", "Agent verbinden Codex Claude Cursor API Diktate Meetings Videos Wörter"),
        Hit(.access(.dictations), "Diktate", "Agents den Verlauf lesen lassen"),
        Hit(.access(.meetings), "Meetings", "Zugriff auf Besprechungen erlauben"),
        Hit(.access(.captures), "App-Shots und Videos", "Auswählen, welche App-Shots und Videos KI-Agents sehen dürfen"),
        Hit(.access(.words), "Wörter", "Zugriff auf Wörter und Textbausteine erlauben"),
        Hit(.connect, "Agent verbinden", "Befehl kopieren oder direkt verbinden", "Claude Code Cursor Codex API"),
    ] + AdvancedTopic.allCases.map { Hit(.advanced($0), $0.title, $0.summary, $0.searchTerms) }

    static func search(_ query: String) -> [Hit] {
        let words = CommandSearchIndex.terms(query)
        guard !words.isEmpty else { return [] }
        // Gleichstand: zuerst ganze Wörter, dann die Reihenfolge der Einträge (derselbe Begriff, derselbe erste Treffer)
        let ranked = entries.enumerated().compactMap { index, hit in
            hit.score(words).map { (hit: hit, score: $0, whole: hit.namesWholeWords(words), index: index) }
        }
        return ranked.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.whole != b.whole { return a.whole }
            return a.index < b.index
        }
        .map(\.hit)
    }
}

private extension AdvancedTopic {
    var searchTerms: String {
        switch self {
        case .keys:
            "So reagiert die Taste zum Absenden Umschalttaste Eingabetaste beim Diktieren stoppen sendet ab Shift Enter Toggle Hotkey"
        case .recognition:
            "Cohere Parakeet neues Modell laden Sprache Füllwörter weglassen Wörterbuch Woerterbuch eigene Wörter genauer erkennen Text glätten Apple Intelligence Text neben dem Cursor beachten AirPods-Ton schützen Bluetooth"
        case .capture:
            "Bild mitschicken Screenshot Fenster Bildschirm Bild zeigt beim Sprechen zeichnen markierte Stelle vergrößert anhängen Mauszeiger markieren Adresse und Datei mitschicken auf Klicks zoomen"
        case .privacy:
            "Datenschutz lokal nur auf diesem Gerät ausgeschlossene Apps geschützte Wörter lokale Etiketten Passwort"
        case .look:
            "Pille HUD Platz der Aufnahme-Anzeige Position Bildschirm in der Menüleiste zeigen Töne Klang Pfeil ins Textfeld"
        case .developer:
            "Befehl tell im Terminal CLI MCP-Konfiguration JSON Hermes Antigravity Webhook Webhooks Ereignisse signiert Secret testen lokale HTTP-API HTTP API REST Schnittstelle Server Port Token Tokens Scopes Rechte Bearer Streamable"
        }
    }
}
