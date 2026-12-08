import Foundation
@testable import TellCore
@testable import TellMeetings

/// Fünf erfundene, datenschutzsaubere Meetings für den Enhance-Benchmark (`RealFoundationModelsBenchTests`).
/// Personen, Produkte und Zahlen sind frei erfunden (kein POINT, kein Kunde, kein Vault). Die Kernzeilen sind von Hand
/// geschrieben, die Füllzeilen entstehen deterministisch aus Bausteinen (gleiche Eingabe bei jedem Lauf).
struct BenchScenario {
    let id: String
    let title: String
    let minutes: Int
    let meeting: Meeting
    /// Werte, die im Meeting ausdrücklich korrigiert wurden: Sie dürfen in keiner behaltenen Aussage als Endwert stehen
    let supersededNumbers: [String]
    /// Wochentage, die korrigiert wurden (NumberGuard prüft nur Zahlen)
    let supersededWords: [String]
}

enum BenchScenarios {
    private enum Line { case me(String), them(String), fill(Int) }

    private struct Filler {
        var stems: [String]
        var follows: [String]
        /// Zeile j: Stamm r = j mod S, Folgesatz (7q + 5r) mod 12 mit q = j div S; paarweise verschieden bis j < 12·S
        func line(_ j: Int) -> String {
            let q = j / stems.count, r = j % stems.count
            return stems[r] + " " + follows[(7 * q + 5 * r) % follows.count]
        }
    }

    private static let germanFollows = [
        "Das sollten wir im Blick behalten.", "Dazu gibt es noch keine endgültige Antwort.", "Das klingt für mich plausibel.",
        "Darüber haben wir letzte Woche schon kurz gesprochen.", "Das hängt auch vom Zeitplan ab.",
        "Dazu holen wir uns später noch Feedback.", "Das ist im Moment eher ein Nice-to-have.", "Da sollten wir nichts überstürzen.",
        "Das lässt sich ohne großen Aufwand klären.", "Wichtig ist, dass das alle verstehen.", "Das ist erstmal nur eine Beobachtung.",
        "Dazu fehlen uns noch ein paar Details.",
    ]

    private static let mixedFollows = [
        "Let's keep that in mind.", "Das klären wir später.", "That sounds reasonable to me.", "Dazu gibt es noch keine Entscheidung.",
        "We can revisit this next week.", "Das hängt vom Zeitplan ab.", "Not a blocker for now.", "Da sollten wir nichts überstürzen.",
        "Das lässt sich schnell prüfen.", "Everyone should be on the same page here.", "Das ist erstmal nur eine Beobachtung.",
        "We still miss a few details.",
    ]

    private static let sprintStems = [
        "Das Ticket für die Rechnungsvorschau hängt noch an der Schnittstelle zum Zahlungsanbieter.",
        "Die Designs für die Mahnungsseite sind fertig, aber noch nicht im Styleguide eingepflegt.",
        "Beim Login gibt es gelegentlich einen Timeout, das schauen sich die Backend-Leute an.",
        "Die Code-Reviews dauern im Moment zu lange, weil zwei Kollegen im Urlaub sind.",
        "Die Abhängigkeit zur alten Export-Bibliothek sollten wir mittelfristig loswerden.",
        "Das Staging-System war am Wochenende kurz nicht erreichbar, die Ursache ist noch offen.",
        "Die Übersetzungen für die englische Oberfläche fehlen noch bei den Fehlermeldungen.",
        "Der Product Owner möchte die Dashboard-Kacheln noch einmal mit dem Kunden abstimmen.",
        "Für die Migration der Altdaten brauchen wir ein sauberes Rollback-Konzept.",
        "Die Pipeline ist seit gestern wieder stabil, die Flaky Tests wurden aussortiert.",
        "Beim Rechnungsnummernkreis müssen die Vorgaben der Buchhaltung beachtet werden.",
        "Das mobile Layout der Rechnungsliste wirkt auf kleinen Displays noch gedrängt.",
        "Die Dokumentation der Schnittstellen ist veraltet und sollte parallel aktualisiert werden.",
        "Ein Teil der Tickets ist noch zu grob geschnitten und sollte vorher geteilt werden.",
        "Die Abstimmung mit dem Support läuft über den gemeinsamen Kanal, das funktioniert gut.",
        "Beim Rechnungs-PDF stimmt die Schriftart noch nicht mit dem Corporate Design überein.",
        "Für die Demo brauchen wir einen stabilen Testmandanten mit sauberen Beispieldaten.",
        "Die Retrospektive hat gezeigt, dass die Definition of Done klarer gefasst werden sollte.",
        "Der neue Kollege hat sich gut eingearbeitet und übernimmt erste kleinere Tickets.",
        "Die Rate-Limits der Zahlungsschnittstelle sind im Testsystem strenger als in Produktion.",
        "Für die Barrierefreiheit prüfen wir die Formulare noch einmal mit dem Screenreader.",
        "Die Fehlerberichte aus dem Monitoring sollten täglich gesichtet werden.",
        "Beim Datenbankschema ist eine Spalte unglücklich benannt, das ziehen wir bei Gelegenheit gerade.",
        "Das Team wünscht sich mehr Zeit für technische Schulden im nächsten Quartal.",
    ]

    private static let workshopStems = [
        "Beim Onboarding springen viele Nutzer nach der Registrierung wieder ab.",
        "Die Willkommensseite erklärt bisher zu wenig, was als Erstes zu tun ist.",
        "Kunden wünschen sich eine einfachere Möglichkeit, Teammitglieder einzuladen.",
        "Die Passwortregeln sind für viele Anwender zu streng formuliert.",
        "Der Import bestehender Kontakte läuft bei großen Dateien noch zäh.",
        "In den Interviews wurde mehrfach die fehlende Suche im Portal genannt.",
        "Die Hilfeartikel sind inhaltlich gut, aber schwer zu finden.",
        "Das Benachrichtigungskonzept ist für neue Nutzer schlicht zu laut.",
        "Der Support bekommt viele Fragen zur Rechteverwaltung der Rollen.",
        "Die Mobile-Ansicht der Startseite braucht eine klarere Priorisierung.",
        "Für das Rollenmodell brauchen wir eine verständliche Erklärung in einfacher Sprache.",
        "Die Ladezeiten der Berichtsseite wurden in den Tests mehrfach kritisiert.",
        "Es gibt Kunden, die das Portal ausschließlich über das Smartphone nutzen.",
        "Der Einrichtungsassistent sollte Schritte überspringen lassen, die nicht relevant sind.",
        "Die Beispieldaten im Demo-Konto wirken auf manche Besucher unglaubwürdig.",
        "Das Feedback aus der Pilotgruppe war insgesamt freundlich, aber eher zurückhaltend.",
        "Die Anbindung an das Single-Sign-on ist für größere Kunden ein Muss.",
        "Beim Datenexport fehlt eine Rückmeldung, wann die Datei bereit ist.",
        "Die Kommunikation von Wartungsfenstern kam bei den Kunden zu spät an.",
        "Die interne Wissensdatenbank wird vom Support kaum noch gepflegt.",
        "Ein klarer Abschluss des Onboardings würde die Aktivierung deutlich verbessern.",
        "Die Statusanzeige der Aufgaben ist in der Tabellenansicht schwer lesbar.",
        "Die Texte der Fehlermeldungen sollten einheitlich und freundlich formuliert sein.",
        "Die Zusammenarbeit zwischen Produkt und Vertrieb läuft inzwischen deutlich besser.",
        "Mehrere Kunden fragen nach einer Schnittstelle für ihre eigenen Auswertungen.",
        "Die Reihenfolge der Menüpunkte folgt noch der internen Teamstruktur statt dem Kundenalltag.",
        "Bei den Workshops mit Kunden war die Vorbereitung durch Beispiele hilfreich.",
        "Die Sprache im Portal wechselt an manchen Stellen unbeabsichtigt zwischen Du und Sie.",
        "Die Sicherheitsabfragen beim Login sollten nur kommen, wenn sie wirklich nötig sind.",
        "Ein kurzes Einstiegsvideo könnte viele Rückfragen vorab beantworten.",
    ]

    private static let eventStems = [
        "Die Bestuhlung im Raum ist flexibel, das ist für Gruppenarbeit praktisch.",
        "Für die Anreise gibt es einen Parkplatz direkt hinter dem Gebäude.",
        "Die Einladung soll kurz und freundlich bleiben, ohne langen Programmtext.",
        "Beim Programm sollten genug Pausen für Gespräche eingeplant werden.",
        "Der Beamer im Raum ist nicht mehr der neueste, ein Adapter ist nötig.",
        "Für Allergien fragen wir bei der Anmeldung die Wünsche ab.",
        "Die Unterlagen verschicken wir erst nach dem Termin digital.",
        "Die Moderation übernimmt jemand, der nicht im Projekt steckt.",
        "Das WLAN im Haus ist stabil, die Zugangsdaten hängen am Empfang.",
        "Ein Namensschild für jeden Teilnehmer hilft beim Kennenlernen.",
        "Das Feedbackformular soll am Ende in zwei Minuten ausfüllbar sein.",
        "Die Getränke stehen den ganzen Tag bereit, das klärt der Caterer.",
        "Für Rückfragen vorab richten wir eine eigene Mailadresse ein.",
        "Die Vorträge bleiben bewusst kurz, damit mehr Zeit für Übungen bleibt.",
        "Auf dem Weg zum Raum sollten Schilder hängen, damit niemand sucht.",
        "Die Fotos vom Tag nutzen wir nur mit ausdrücklicher Zustimmung.",
    ]

    private static let techStems = [
        "Die Schemaversion wird in einer eigenen Tabelle geführt.",
        "We should keep the migrations idempotent so a crash never leaves a half state.",
        "Die Indizes legen wir nur auf Spalten an, die wirklich gefiltert werden.",
        "That's fine as long as the reader never blocks the writer.",
        "Beim Start prüfen wir die Integrität der Datenbank einmal kurz.",
        "We could also add a vacuum step, but only when the app is idle.",
        "Die Outbox merkt sich geänderte Zeilen, bis der Sync sie bestätigt hat.",
        "I think the conflict resolution should happen per paragraph, not per note.",
        "Die geschützte Datei bleibt komplett außerhalb des Sync-Kontexts.",
        "Let's not expose any plaintext metadata in the blob name.",
        "Der Schlüssel wird aus den zwölf Wörtern abgeleitet, nichts davon geht auf den Server.",
        "On iOS we need background uploads, so the file must be staged first.",
        "Fehler beim Upload dürfen nie zu doppelten Einträgen führen.",
        "The relay only stores sealed blobs and random names.",
        "Für Tests nutzen wir einen In-Memory-Server statt echter Cloud-Konten.",
        "We can measure the real latency later with the live relay.",
    ]

    // MARK: Aufbau

    private static func build(id: String, title: String, minutes: Int, total: Int, owner: Attendee, guest: Attendee,
                              calendar: String, lines: [Line], filler: Filler,
                              notes: [(text: String, after: String)]) -> Meeting {
        let keys = lines.reduce(0) { n, l in if case .fill = l { n } else { n + 1 } }
        let weights = lines.map { l -> Int in if case .fill(let w) = l { w } else { 0 } }
        let wSum = max(1, weights.reduce(0, +)), fillTotal = total - keys
        precondition(fillTotal >= 0, "\(id): mehr Kernzeilen als Segmente")
        // Füllzeilen nach Gewicht verteilen (größter Rest)
        var share = weights.map { $0 * fillTotal / wSum }
        var rest = fillTotal - share.reduce(0, +)
        for i in weights.indices.sorted(by: { weights[$0] * fillTotal % wSum > weights[$1] * fillTotal % wSum }) where rest > 0 && weights[i] > 0 {
            share[i] += 1; rest -= 1
        }

        let step = Double(minutes * 60) / Double(total)
        var segments: [TranscriptSegment] = []
        var fillIndex = 0
        func add(_ speakerIsOwner: Bool, _ text: String) {
            let i = segments.count
            let sid = String(format: "s%03d", i + 1)
            let t0 = (Double(i) * step * 10).rounded() / 10 + 0.5
            let words = Double(text.split(separator: " ").count)
            let t1 = t0 + min(step * 0.9, max(1.5, words / 2.6))
            if speakerIsOwner {
                var s = SyntheticMeeting.me(sid, t0, t1, text)
                s.attribution = SpeakerAttribution(speakerId: "owner", label: owner.name, status: .ownerAssumed, evidence: "Mikrofonspur")
                segments.append(s)
            } else {
                var s = SyntheticMeeting.them(sid, t0, t1, text)
                s.attribution = SpeakerAttribution(speakerId: "system-A", label: guest.name, status: .candidate, evidence: "einziger weiterer Kalendergast")
                segments.append(s)
            }
        }
        for (i, l) in lines.enumerated() {
            switch l {
            case .me(let t): add(true, t)
            case .them(let t): add(false, t)
            case .fill:
                for _ in 0..<share[i] { add(fillIndex % 2 == 1, filler.line(fillIndex)); fillIndex += 1 }
            }
        }
        precondition(segments.count == total, "\(id): \(segments.count) statt \(total) Segmente")

        let anchored = notes.enumerated().map { n, spec -> MeetingNote in
            guard let seg = segments.first(where: { $0.text.contains(spec.after) }) else { preconditionFailure("\(id): Anker „\(spec.after)“ fehlt") }
            return MeetingNote(id: "n\(n + 1)", text: spec.text, typedAtOffset: (seg.t1 + 5).rounded())
        }
        let start = Date(timeIntervalSince1970: 1_796_400_000)
        return Meeting(id: id, title: title, startedAt: start, endedAt: start.addingTimeInterval(Double(minutes * 60)), profile: .privat,
                       consent: .memoryOnly, owner: owner, attendees: [owner, guest], calendarEventTitle: calendar,
                       segments: segments, notes: anchored)
    }

    static let owner = Attendee(name: "Alex Muster")
    static let guest = Attendee(name: "Sam Beispiel")

    // MARK: 1 · Kurzes Produkt-Sync (8 min, 25 Segmente, 4 Notizen)

    static var productSync: BenchScenario {
        let lines: [Line] = [
            .me("Hi Sam, danke dass du kurz Zeit hast. Wir gehen heute die Preisseite, die Onboarding-Mail und den Beta-Start durch."),
            .them("Gern. Bei der Preisseite haben wir jetzt drei Pakete. Das Starter-Paket kostet 9 Euro im Monat."),
            .me("Und das Team-Paket?"),
            .them("Das Team-Paket kostet 29 Euro im Monat und enthält bis zu 5 Nutzer."),
            .me("Okay, und Enterprise?"),
            .them("Enterprise gibt es nur auf Anfrage, da gibt es keine feste Preisliste."),
            .me("Gut. Dann zur Onboarding-Mail: Wie viele Beta-Nutzer haben wir aktuell?"),
            .them("Aktuell sind es 120 Beta-Nutzer, davon haben 45 den ersten Workspace angelegt."),
            .me("Das sind ungefähr 38 Prozent. Da müssen wir die Mail verbessern."),
            .them("Genau. Ich schreibe bis Mittwoch einen neuen Entwurf für die Onboarding-Mail."),
            .me("Super. Der Beta-Start soll am 15. Februar sein, richtig?"),
            .them("Ja, am 15. Februar. Wir haben das mit dem Entwicklungsteam so vereinbart."),
            .me("Und das Budget für die Beta-Anzeigen?"),
            .them("Wir haben 2.400 Euro für Anzeigen im Februar freigegeben."),
            .me("Prima. Ich kümmere mich um die Landingpage-Texte und schicke sie dir bis Freitag."),
            .them("Perfekt. Dann noch ein Thema: der Support-Chat. Die Antwortzeit liegt aktuell bei 4 Stunden."),
            .me("Das ist zu lang. Wie ist das Ziel?"),
            .them("Wir wollen auf unter 2 Stunden kommen."),
            .me("Okay, das nehmen wir als Ziel für das erste Quartal."),
            .them("Einverstanden. Das haben wir damit beschlossen."),
            .me("Gibt es sonst noch etwas?"),
            .them("Nur eine Kleinigkeit: Das Logo auf der Preisseite ist noch die alte Version."),
            .me("Stimmt, das tausche ich heute noch aus."),
            .them("Danke dir. Dann sind wir durch."),
            .me("Super, bis nächste Woche."),
        ]
        let m = build(id: "bench-1-product-sync", title: "Produkt-Sync Lumio", minutes: 8, total: 25, owner: owner, guest: guest,
                      calendar: "Produkt-Sync Lumio", lines: lines, filler: Filler(stems: ["x"], follows: ["y"]),
                      notes: [("Pakete: Starter 9 €, Team 29 €", "29 Euro im Monat"),
                              ("Beta-Start 15. Februar, 120 Nutzer", "Ja, am 15. Februar"),
                              ("todo Landingpage-Texte an Sam", "Landingpage-Texte"),
                              ("Support-Antwortzeit Ziel", "damit beschlossen")])
        return BenchScenario(id: m.id, title: "Kurzes Produkt-Sync", minutes: 8, meeting: m, supersededNumbers: [], supersededWords: [])
    }

    // MARK: 2 · Sprint-Planung mit Zahlen und Terminen (20 min, 80 Segmente, 6 Notizen)

    static var sprintPlanning: BenchScenario {
        let lines: [Line] = [
            .me("Willkommen zur Sprintplanung für Sprint 14. Wir haben zwei Wochen, vom 3. bis zum 14. Februar."),
            .them("Die Velocity im letzten Sprint lag bei 42 Story Points, geplant waren 48."), .fill(4),
            .me("Das Ziel für diesen Sprint ist das neue Rechnungsmodul. Wie viel Budget haben wir dafür?"),
            .them("Für das Rechnungsmodul sind 18.500 Euro eingeplant, davon 6.000 Euro für externe Entwickler."), .fill(3),
            .me("Und wie sieht es mit dem Testen aus? Wir brauchen mindestens 80 Prozent Testabdeckung."),
            .them("Aktuell sind wir bei 71 Prozent. Bis zum Sprintende wollen wir 85 Prozent erreichen."), .fill(5),
            .me("Dann zur Deadline: Wann ist die Demo beim Kunden?"),
            .them("Die Demo ist am 13. Februar um 14 Uhr, und das Release folgt am 20. Februar."), .fill(4),
            .me("Wir haben 3 offene Bugs mit hoher Priorität. Wer übernimmt die?"),
            .them("Ich übernehme die zwei Zahlungs-Bugs, den dritten kann Jonas machen."), .fill(3),
            .me("Okay. Beschlossen: Das Rechnungsmodul bleibt im Sprint, die Exportfunktion verschieben wir in Sprint 15."), .fill(5),
            .them("Zum Thema Server: Die Kosten liegen aktuell bei 1.200 Euro im Monat, wir könnten auf 900 Euro runter."),
            .me("Das sind 25 Prozent weniger. Machen wir das?"),
            .them("Ja, wir haben uns darauf geeinigt, den Tarif zum 1. März zu wechseln."), .fill(4),
            .me("Ich schicke bis Montag die Sprint-Zusammenfassung an das ganze Team."), .fill(6),
            .them("Dann sind wir durch, danke euch."),
        ]
        let m = build(id: "bench-2-sprint-planning", title: "Sprintplanung Sprint 14", minutes: 20, total: 80, owner: owner, guest: guest,
                      calendar: "Sprintplanung", lines: lines, filler: Filler(stems: sprintStems, follows: germanFollows),
                      notes: [("Sprint 14: 3.–14. Februar", "vom 3. bis zum 14. Februar"),
                              ("Rechnungsmodul Budget 18.500 €", "18.500 Euro eingeplant"),
                              ("Testabdeckung Ziel 85 %", "wollen wir 85 Prozent"),
                              ("Demo 13. Feb, Release 20. Feb", "Die Demo ist am 13. Februar"),
                              ("Server-Tarif: günstiger ab März", "Tarif zum 1. März"),
                              ("todo Sprint-Zusammenfassung ans Team", "Sprint-Zusammenfassung an das ganze Team")])
        return BenchScenario(id: m.id, title: "Sprintplanung mit Zahlen und Terminen", minutes: 20, meeting: m, supersededNumbers: [], supersededWords: [])
    }

    // MARK: 3 · Korrekturen und Halluzinationsköder (15 min, 55 Segmente, 5 Notizen)

    static var conflictingRevisions: BenchScenario {
        let lines: [Line] = [
            .me("Gut, wir müssen heute den Preis, den Termin und die Raummiete für den Workshop-Tag klären."),
            .them("Beim Preis hatte ich erst 80 Euro pro Teilnehmer im Kopf, nein, wir machen 50 Euro pro Teilnehmer."),
            .me("Genau, 50 Euro pro Teilnehmer, das ist beschlossen."), .fill(5),
            .them("Bei der Mehrwertsteuer habe ich mit 14 Prozent gerechnet, ach nee, es sind natürlich 19 Prozent."),
            .me("Also 19 Prozent. Dann liegt der Bruttopreis bei knapp 60 Euro."), .fill(5),
            .them("Der Workshop soll am Dienstag stattfinden. Warte, am Dienstag ist der Raum belegt, also am Donnerstag."),
            .me("Dann Donnerstag, der 11. März, von 9 bis 16 Uhr."), .fill(5),
            .them("Die Raummiete ist nicht 400 Euro, sondern 350 Euro für den ganzen Tag."),
            .me("Gut, 350 Euro. Und der Caterer?"),
            .them("Der wollte erst 12 Euro pro Person, nein, es sind jetzt 15 Euro pro Person."), .fill(5),
            .me("Wie viele Teilnehmer erwarten wir?"),
            .them("Ich rechne mit 30 Teilnehmern, mindestens 20 brauchen wir, sonst sagen wir ab."), .fill(5),
            .me("Ich melde mich bei der Raumvermietung und bestätige den Donnerstag."), .fill(4),
        ]
        let m = build(id: "bench-3-conflicting-revisions", title: "Workshop-Tag Planung", minutes: 15, total: 55, owner: owner, guest: guest,
                      calendar: "Workshop-Tag Planung", lines: lines, filler: Filler(stems: eventStems, follows: germanFollows),
                      notes: [("Workshop-Preis pro Teilnehmer", "das ist beschlossen"),
                              ("Mehrwertsteuer und Bruttopreis", "Bruttopreis bei knapp"),
                              ("Termin Workshop-Tag", "der 11. März"),
                              ("Raummiete und Verpflegung", "jetzt 15 Euro pro Person"),
                              ("Teilnehmerzahl", "mindestens 20 brauchen wir")])
        return BenchScenario(id: m.id, title: "Korrekturen und Halluzinationsköder", minutes: 15, meeting: m,
                             supersededNumbers: ["80", "14", "400", "12"], supersededWords: ["Dienstag"])
    }

    // MARK: 4 · 60-Minuten-Workshop (360 Segmente, 8 Notizen)

    static var longWorkshop: BenchScenario {
        let lines: [Line] = [
            .me("Willkommen zum Workshop zum Kundenportal. Wir haben heute 60 Minuten und wollen am Ende drei Prioritäten für das zweite Quartal festlegen."),
            .them("Zum Einstieg ein paar Zahlen: Wir haben aktuell 1.850 aktive Konten, und 31 Prozent davon melden sich nie wieder an, nachdem sie sich registriert haben."), .fill(10),
            .me("Wie lange dauert der Einrichtungsassistent im Schnitt?"),
            .them("Im Durchschnitt brauchen die Nutzer 14 Minuten, das Ziel wären höchstens 8 Minuten."), .fill(14),
            .them("Die Einladung von Teammitgliedern ist der wichtigste Wunsch, 62 Prozent der befragten Kunden haben ihn genannt."),
            .me("Das würde ich als erste Priorität setzen."), .fill(12),
            .them("Für die Einladungsfunktion schätzt das Entwicklungsteam 5 Wochen Aufwand."),
            .me("Und die Kosten?"),
            .them("Wir rechnen mit 22.000 Euro intern, dazu 3.500 Euro für Design und Tests."), .fill(14),
            .me("Zweite Priorität wäre die Suche im Portal. Wie viele Anfragen kamen dazu im Support?"),
            .them("Im letzten Quartal waren es 140 Tickets zum Thema Suche und Navigation."), .fill(10),
            .me("Das haben wir klar beschlossen: Einladung zuerst, dann die Suche, danach das Single-Sign-on."), .fill(12),
            .them("Beim Single-Sign-on fordern drei Großkunden eine Lösung bis zum 30. Juni."),
            .me("Das ist knapp. Was kostet uns die Verzögerung, wenn wir den Termin reißen?"),
            .them("Dann drohen Vertragsstrafen von 4.000 Euro pro Monat."), .fill(12),
            .me("Wir brauchen dafür also spätestens im April den Start. Ich kläre bis nächsten Donnerstag mit der Geschäftsführung die Freigabe."), .fill(14),
            .them("Beim Support-Aufwand wollen wir die durchschnittliche Bearbeitungszeit von 26 Stunden auf 12 Stunden senken."), .fill(10),
            .me("Wie viele Mitarbeiter brauchen wir dafür zusätzlich?"),
            .them("Eine halbe Stelle würde reichen, das sind etwa 2.800 Euro im Monat."), .fill(12),
            .them("Das Video zum Einstieg schafft Marketing in 3 Wochen, es kostet 1.200 Euro."), .fill(10),
            .me("Wir nehmen das Video mit auf die Liste. Das Review der Texte machen wir am 17. April."), .fill(12),
            .them("Der Zeitplan für das zweite Quartal: Einladung bis Mitte Mai, Suche bis Ende Juni."), .fill(14),
            .me("Okay. Ich schicke bis morgen eine Zusammenfassung des Workshops an alle Teilnehmer."), .fill(8),
            .them("Zum Schluss: Die Pilotgruppe umfasst 25 Kunden, davon haben 18 bereits zugesagt."),
            .me("Super, dann haben wir alles. Danke euch!"),
        ]
        let m = build(id: "bench-4-long-workshop", title: "Kundenportal-Workshop Q2", minutes: 60, total: 360, owner: owner, guest: guest,
                      calendar: "Kundenportal-Workshop", lines: lines, filler: Filler(stems: workshopStems, follows: germanFollows),
                      notes: [("Aktive Konten und Abbruchquote", "1.850 aktive Konten"),
                              ("Onboarding-Dauer Ziel", "brauchen die Nutzer 14 Minuten"),
                              ("Priorität 1: Einladungen", "als erste Priorität setzen"),
                              ("Aufwand und Kosten Einladungsfunktion", "22.000 Euro intern"),
                              ("Single-Sign-on Frist", "bis zum 30. Juni"),
                              ("Support: Bearbeitungszeit senken", "von 26 Stunden"),
                              ("Einstiegsvideo", "Video zum Einstieg schafft"),
                              ("todo Zusammenfassung an Teilnehmer", "Zusammenfassung des Workshops")])
        return BenchScenario(id: m.id, title: "60-Minuten-Workshop", minutes: 60, meeting: m, supersededNumbers: [], supersededWords: [])
    }

    // MARK: 5 · Gemischter DE/EN-Architektur-Call (18 min, 65 Segmente, 5 Notizen)

    static var architectureCall: BenchScenario {
        let lines: [Line] = [
            .me("Okay, let's go through the storage architecture for Tell. Ich würde mit dem lokalen Store anfangen."),
            .them("Sure. Wir haben vor, alles in SQLite zu speichern, mit WAL mode, damit Lesen und Schreiben parallel laufen."),
            .me("What about the WAL file size? Das kann ja schnell wachsen."),
            .them("Wir setzen einen Checkpoint alle 1.000 Seiten, und die WAL-Datei bleibt dadurch unter 4 MB."), .fill(8),
            .me("Für die Suche nehmen wir FTS5, right?"),
            .them("Yes, FTS5 mit Prefix-Index. Ein kompletter Rebuild dauert bei 50.000 Dokumenten ungefähr 3 Sekunden."), .fill(8),
            .me("Now the sync format. Wie groß dürfen die TSB1 Blobs sein?"),
            .them("Ein TSB1 Blob darf maximal 8 MiB groß sein, bei größeren Runden splitten wir in mehrere Teile."),
            .me("And they're encrypted before upload, correct?"),
            .them("Ja, alles wird mit AES-GCM versiegelt, der Server sieht nur zufällige Namen und Größen."), .fill(8),
            .me("Wo liegen die Blobs für BYO Storage? On R2?"),
            .them("R2 ist die Standardoption, denn dort fallen keine Egress-Kosten an. Speicher kostet etwa 15 Cent pro GB im Monat."),
            .me("Cool. Dann rechnen wir mit etwa 2 GB pro Nutzer als Obergrenze, das wären 30 Cent im Monat."), .fill(8),
            .them("Beim Migrationsplan: Wir migrieren in zwei Schritten, zuerst die Diktat-Historie, danach die Meetings."),
            .me("Okay, ich schicke dir bis Freitag den Migrationsplan für SQLite."), .fill(8),
        ]
        let m = build(id: "bench-5-architecture-call", title: "Architektur-Call Storage", minutes: 18, total: 65, owner: owner, guest: guest,
                      calendar: "Architektur-Call", lines: lines, filler: Filler(stems: techStems, follows: mixedFollows),
                      notes: [("SQLite + WAL, Checkpoint", "unter 4 MB"),
                              ("FTS5 Suche, Rebuild-Zeit", "ungefähr 3 Sekunden"),
                              ("TSB1 Blobgröße und Verschlüsselung", "AES-GCM versiegelt"),
                              ("R2 Kosten pro Nutzer", "30 Cent im Monat"),
                              ("todo Migrationsplan SQLite", "Migrationsplan für SQLite")])
        return BenchScenario(id: m.id, title: "Gemischter DE/EN-Architektur-Call", minutes: 18, meeting: m, supersededNumbers: [], supersededWords: [])
    }

    static var all: [BenchScenario] { [productSync, sprintPlanning, conflictingRevisions, longWorkshop, architectureCall] }
}
