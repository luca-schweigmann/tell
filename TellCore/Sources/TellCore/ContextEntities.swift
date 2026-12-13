import Foundation

/// Geschlossene Klassen für unmarkierte Einzelwörter und Rücknahmen.
/// Ein Eintrag allein ist kein Beleg und löst keine Ersetzung aus.
public enum ContextEntities {
    public static let givenNames: Set<String> = Set("""
    Alex Alexander Alexandra Anna Anne Ben Benjamin Chris Christian Christina Daniel David Elias Emma
    Felix Finn Florian Hanna Hannah Jan Jonas Julia Kai Katharina Laura Lea Lena Leon Lia Lisa Luca
    Lukas Luis Marie Maria Max Maximilian Mia Michael Nils Nina Paul Peter Sarah Sophie Stefan Sven
    Thomas Tim Tobias Tom
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    public static let apps: Set<String> = ["Slack", "Mail", "Teams", "Telegram", "WhatsApp", "Signal", "Outlook", "Notion"]

    /// Freie Namen nur nach Anrede, im Adresskopf oder im Chat-Titel.
    public static func acceptsAddressedName(_ word: String) -> Bool {
        givenNames.contains(word) || (!TermSnapper.commonWords.contains(word.lowercased())
            && !addressNoise.contains(word))
    }

    private static let addressNoise: Set<String> = [
        "Alle", "Allerseits", "Zusammen", "Hallo", "Liebe", "Lieber", "Guten", "Morgen", "Abend", "Viele",
        "Kollegen", "Kolleginnen", "Freunde", "Damen", "Herren", "Montag", "Dienstag", "Mittwoch", "Donnerstag",
        "Freitag", "Samstag", "Sonntag", "Heute", "Gestern", "Betreff", "Posteingang", "Entwurf", "Nachricht",
        "Bearbeiten", "Ansicht", "Einstellungen", "Suche", "Chat", "Gruppe", "Unbekannt", "Support", "Service"
    ]
}
