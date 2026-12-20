import Foundation
import TellMCP
import TellMeetings

enum SettingsTarget: Hashable {
    case permissions, login, sounds, history, sync, updates, support
    case dictationKey, microphone, language, fillers, learn, keepInClipboard
    case shotKey, shotTarget, videoKey, localVideos, localMeetings, muteDictation
    case agents, access(AgentAccess.Area), connect
    case advanced(AdvancedTopic)

    var tab: SettingsTab {
        switch self {
        case .permissions, .login, .sounds, .history, .sync, .updates, .support: .general
        case .dictationKey, .microphone, .language, .fillers, .learn, .keepInClipboard: .dictation
        case .shotKey, .shotTarget, .videoKey, .localVideos, .localMeetings, .muteDictation: .capture
        case .agents, .access, .connect: .agents
        case .advanced: .advanced
        }
    }
}

struct SettingsSearchIndex {
    struct Hit: Identifiable {
        let id: SettingsTarget
        let title: String
        let summary: String
        private let heading: String
        private let terms: String

        init(_ id: SettingsTarget, _ title: String, _ summary: String, _ aliases: String = "") {
            self.id = id
            self.title = title
            self.summary = summary
            heading = MeetingSearch.fold(title)
            terms = MeetingSearch.fold([title, aliases, summary, id.tab.title].joined(separator: " "))
        }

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
        Hit(.sync, "Mit iPhone und anderen Geräten abgleichen", "Geräte verbinden und verwalten", "Sync synchronisieren Abgleich"),
        Hit(.updates, "Updates", "Nach neuen Versionen suchen", "Aktualisieren"),
        Hit(.support, "Tell unterstützen", "Kaffee spendieren", "Spenden"),
        Hit(.dictationKey, "Taste zum Diktieren", "Mit Esc die Aufnahme abbrechen", "Hotkey Tastenkürzel Shortcut Escape"),
        Hit(.microphone, "Mikrofon", "Eingang wählen oder testen", "Audio Pegel Mic Bluetooth"),
        Hit(.language, "Sprache", "Diktatsprache für Cohere wählen", "Language Deutsch Englisch"),
        Hit(.fillers, "Füllwörter weglassen", "Mit Cohere bereinigt oder wörtlich diktieren", "Schreibweise Fuellwoerter"),
        Hit(.learn, "Aus meinen Korrekturen lernen", "Eigene Wörter übernehmen", "Automatisch lernen"),
        Hit(.keepInClipboard, "Diktat in Zwischenablage behalten", "Diktierten Text mit ⌘V noch einmal einfügen", "Clipboard Kopieren Kopie Diktate auch kopieren Raycast"),
        Hit(.shotKey, "Taste für App-Shots", "Fenster mit Kommentar aufnehmen", "Hotkey Screenshot Bildschirmaufnahme Appshot Ziel T3 Code"),
        Hit(.shotTarget, "App-Shot geht an", "Ziel für Bild und Text wählen", "T3 Code Agent Zwischenablage senden"),
        Hit(.videoKey, "Taste für Videos", "Videoaufnahme starten", "Hotkey Tastenkürzel Clips"),
        Hit(.localVideos, "Neue Videos nur auf diesem Mac", "Videos lokal behalten", "Teilen Schutz Clips"),
        Hit(.localMeetings, "Neue Meetings nur auf diesem Mac", "Meetings lokal behalten", "Teilen Schutz Besprechung"),
        Hit(.muteDictation, "Diktate nicht im Meeting mitschreiben", "Mikrofonspur beim Diktieren stummschalten", "Meetings stumm"),
        Hit(.agents, "KI-Agents dürfen Tell lesen", "Zugriff für Programme erlauben", "Agent verbinden Codex Claude Cursor API Diktate Meetings Videos Wörter"),
        Hit(.access(.dictations), "Diktate", "Agents den Verlauf lesen lassen"),
        Hit(.access(.meetings), "Meetings", "Zugriff auf Besprechungen erlauben"),
        Hit(.access(.captures), "App-Shots und Videos", "Zugriff auf Aufnahmen erlauben"),
        Hit(.access(.words), "Wörter", "Zugriff auf Wörter und Textbausteine erlauben"),
        Hit(.connect, "Agent verbinden", "Befehl kopieren oder direkt verbinden", "Claude Code Cursor Codex API"),
    ] + AdvancedTopic.allCases.map { Hit(.advanced($0), $0.title, $0.summary, $0.searchTerms) }

    static func search(_ query: String) -> [Hit] {
        let words = CommandSearchIndex.terms(query)
        guard !words.isEmpty else { return [] }
        return entries.compactMap { hit in hit.score(words).map { (hit, $0) } }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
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
            "Befehl tell im Terminal CLI MCP-Konfiguration JSON Hermes Antigravity Webhook"
        }
    }
}
