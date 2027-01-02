# Tell Meeting-Schnittstellen v1.1

Die Rust-Adapter für Windows und Linux teilen sich Parser, Freigabeprüfung und JSON-Ausgabe. Auf macOS bietet `tell-mcp serve --http` die Meeting-Operationen über REST und Streamable HTTP an. Das bestehende macOS-stdio-Protokoll bleibt unverändert. Die [Einrichtung](../docs/open-interfaces-api-mcp-webhooks.md) beschreibt den Umfang pro Plattform.

## Zugriff

Unter Windows und Linux lauscht HTTP nur auf dem bestehenden IPv4-Loopback-Port der Oberfläche. Jeder Aufruf braucht `Authorization: Bearer <token>`, auch der Healthcheck. Der Sitzungsschlüssel der Oberfläche gilt hier nicht. MCP verwendet JSON-RPC 2.0 über stdio. Beide Adapter lesen die lokale Auswahl `sharedMeetings` und das Journal neu.

Nur ein Standard-Meeting mit passender ID und zulässigem Profil ist sichtbar. Ein fehlendes Sync-Profil ist für das ältere Standardformat zulässig. Explizit erlaubt sind `privat` und `genai`. Fehlt das lokale Datenschutzfeld, ist die Datei unlesbar oder ist das Profil unbekannt, bleibt das Meeting gesperrt. Die Prüfung gilt vor Listenbildung, Suche, Status, direktem Zugriff und Markieren. Sie gilt auch für alte Freigaben. Geschützte und fehlende IDs haben dieselbe Antwort.

## Operationen

| HTTP | MCP-Tool | Ergebnis |
|---|---|---|
| GET /v1/health | | `{ok:true}` |
| GET /v1/status | get_recording_status | `{recording,processing}` über sichtbare Meetings |
| GET /v1/meetings?folder=…&tag=… | list_meetings | `{meetings:[Kopf]}`, neueste zuerst |
| GET /v1/meetings/{id} | get_meeting | Kopf mit `notes`, `agent_notes`, `attendees`, `segments` und `markers` |
| GET /v1/meetings/{id}/transcript | get_transcript | `{id,segments:[{segment_id,ts_sec,end_sec,speaker,text}]}` |
| GET /v1/meetings/search?q=… | search_meetings | `{count,hits:[{meeting_id,field,ts_sec,quote}]}` |
| POST /v1/meetings/{id}/markers | add_meeting_marker | `{ok:true}` |
| PATCH /v1/meetings/{id} | update_meeting | `{ok:true,id}`, nur über HTTP mit Token |
| POST /v1/meetings/import | import_meeting | `{ok:true,id}`, nur über HTTP mit Token |

Der Kopf enthält `id`, `title`, `source` (`capture` oder `import`), `privacy` (`standard`), `started` (Unix-Sekunden), `duration_sec`, `finished`, `phase` und `ready_at_ms`. Alte Journale ohne Phase melden `null`. Nur `ready` hat einen Fertigzeitpunkt. Positionen zählen ab Aufnahmestart. Vorhandene `segment_id` bleiben unverändert. Fehlt eine ID, verwenden Swift beim Import und Rust beim Lesen die Position ab eins mit mindestens drei Stellen (`s001`, `s002`, …). Die Suche benötigt mindestens ein Wort und liefert höchstens 50 Treffer. Alle Wörter müssen im selben Feld vorkommen.

Für MCP stehen `id` und `q` in `arguments`. Ein Marker benötigt `ts_sec` zwischen null und Meetingdauer sowie `text` mit 1 bis 500 Zeichen. HTTP erhält beide Felder als JSON. Die ID stammt dort ausschließlich aus dem Pfad. Während der Aufnahme oder Verarbeitung antwortet Tell mit 409. Bei abgeschlossenen Meetings ergibt eine Zeit außerhalb der Dauer 400. Erneutes Einfügen desselben Texts an derselben Stelle ist idempotent.

HTTP nutzt 400 für fehlerhafte Eingaben, 401 für ungültige oder fehlende Tokens, 403 für fremden Host oder Origin, 404 für unbekannte oder gesperrte Ressourcen und 409 für Schreibkonflikte. MCP antwortet mit `structuredContent` und JSON-Text, bei fachlichen Fehlern mit `isError`. `resources/list` und `resources/read` bieten `tell://meetings`, `tell://meetings/{id}` und `tell://meetings/{id}/transcript` als JSON. Nicht sichtbare Ressourcen liefern -32002.

## macOS über HTTP

Jeder Aufruf erfordert ein gültiges Bearer-Token. `GET /v1/health` ergänzt `ok` um die Serverversion `version` und die sortierte Liste `scopes`. Das Token kann die lokale Auswahl nur einschränken. Der Hauptschalter und der jeweilige Bereich müssen offen sein. Bei Einzelauswahl gilt zusätzlich die Freigabe des Eintrags. Explizite Ausschlüsse, Geräteschutz, Inkognito und unlesbare Freigabedateien sperren den Zugriff. Die Meeting-Profile `privat` und `genai` sind zulässig. Die App zeigt `point` und `kunde` als lokal an. Offene Schutz- oder Löschaufträge sperren die betroffenen IDs.

- `read:meetings` erlaubt Status, Meeting-Leseoperationen und die drei Ressourcenformen oben. `write:markers` erlaubt das Einfügen eines wichtigen Moments im verschlüsselten Journal. Nur Highlights erscheinen als Marker. Die laufende Mac-App meldet die Verarbeitung über eine Dateisperre. Die Phase während der Verarbeitung ist `transcribing`.
- `write:meetings` erlaubt Änderungen an Meeting-Metadaten, Agent-Notizen und den Import. Es erteilt keine Leserechte.
- `read:dictations` erlaubt `GET /v1/dictations?q=…&limit=…` mit der Antwort von `tell_search_dictations`. Beide Parameter sind optional. Das Limit ist 1 bis 50, standardmäßig 10. App-Shots bleiben ausgenommen.
- `read:vocabulary` erlaubt `GET /v1/vocabulary` mit `terms` und `aliases` sowie `GET /v1/snippets` mit `count`, `withheld` und `snippets`.
- `read:clips` erlaubt `GET /v1/clips` und `GET /v1/clips/{id}` mit den strukturierten Ergebnissen von `tell_list_clips` und `tell_get_clip`. Das Profilsiegel bleibt Pflicht.
- `mcp` ist zusätzlich für `POST /mcp` erforderlich. Die Tool-Liste enthält nur zugelassene Operationen, einschließlich der passenden nativen `tell_*`-Tools. Die bereichsübergreifende Suche `tell_search` braucht Leserechte für Meetings, Diktate und Clips.

Der zustandslose [Streamable-HTTP-Transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) akzeptiert pro POST ein JSON-RPC-2.0-Objekt als `application/json`. Anfragen liefern JSON, angenommene Benachrichtigungen HTTP 202 ohne Body. GET auf `/mcp` liefert 405. Es gibt keine SSE-Verbindung. Fehlende Scopes liefern 403. Gesperrte und unbekannte Meetings ergeben denselben JSON-RPC-Fehler `-32002` mit `not_found` ohne ID.

Der Listener erwartet HTTP/1.1 mit genau seiner numerischen Adresse samt Port als Host. Ein Origin muss dem eigenen Origin entsprechen. Keine CORS-Freigabe. Maximal 8 KiB Header und 64 KiB Body, eine Anfrage je Verbindung, höchstens 16 gleichzeitige Verbindungen mit jeweils zehn Sekunden Zeit. Doppelte Header und Transfer-Encoding sind unzulässig. Der Server lehnt Anfragen mit `Expect` ab (HTTP 400). Fehler bei der Autorisierung haben keinen Body.

## Agent-Writeback

Die optionalen Filter `folder` und `tag` gelten gemeinsam für `list_meetings` und die REST-Liste. Der Vergleich ignoriert Groß- und Kleinschreibung. Der Kopf enthält `folders` und `tags`. Tell bereinigt Leerzeichen und behält bei Wiederholungen die erste Schreibweise. Das Detail enthält bei Kalenderbezug `calendar_event_title`, `calendar_event_id` und bei Serien `recurring_series_id`. Ein Teilnehmer hat `name` sowie optional `email`, `company` und `role`.

Beide Schreiboperationen brauchen `write:meetings`. Für MCP kommt `mcp` hinzu. Weder `read:meetings` noch `write:markers` erteilen diese Rechte. Erfolg liefert HTTP 200 mit `{"ok":true,"id":"…"}`. Fehlende Rechte liefern 403. Für eine gesperrte oder fehlende ID liefert REST 404 mit leerem Body und MCP den JSON-RPC-Fehler -32002.

* `PATCH /v1/meetings/{id}` oder `update_meeting` mit zusätzlicher `id` in den Argumenten ändert ein sichtbares, abgeschlossenes Meeting. Erlaubt sind `title`, `folders`, `tags`, `attendees` und `agent_notes`. Übergebene Teilnehmer, Ordner und Tags ersetzen die jeweilige Liste. Während der Aufnahme oder Verarbeitung gilt 409. Menschliche Notizen, Transkript, Datenschutzprofil und Freigaben sind schreibgeschützt.
* `POST /v1/meetings/import` oder `import_meeting` braucht den freigegebenen gesamten Meeting-Bereich, `external_source_id` und `title`. Tell erzeugt ein Standard-Meeting mit `source: "import"`. Dieselbe externe ID liefert die bestehende ID ohne erneutes Schreiben. Verwende einen Quellpräfix, etwa `granola-42`. Das aktuelle Profil und alle Sperren gelten auch beim erneuten Import. Geschützte Wörter und unbekannte Eingabefelder führen zu 400. Zusätzlich zu den PATCH-Feldern akzeptiert der Import die Kalenderfelder, `started` in Unix-Sekunden, `duration_sec` und `segments` mit `ts_sec`, `end_sec`, `text` sowie optional `speaker` und `segment_id`. Ohne Segment-ID vergibt Tell fortlaufend `s001`, `s002` usw.

Jeder Eintrag in `agent_notes` enthält `agent_id` und `markdown`. Optional sind `id`, `template_id`, `title` und `segment_refs`. Ohne ID nutzt Tell eine stabile ID aus Agent und Vorlage. Nur das ursprüngliche Token darf diesen Eintrag unter derselben `agent_id` ersetzen. Tell speichert die Token-ID intern. Ältere Notizen ohne Eigentümer bleiben schreibgeschützt. Auch für eine neue Notiz darf ein anderes Token im selben Meeting die belegte `agent_id` nicht verwenden. Mit `tell-mcp token create --scopes write:meetings,mcp --agent-id ben` bindest du das Token zusätzlich an genau diese Kennung. Ungebundene Tokens dürfen explizit vergebene Kennungen in keinem Meeting nutzen. Verstöße führen zu HTTP 403. Tell setzt `updated_at` selbst. Jeder Beleg muss auf eine vorhandene `segment_id` im selben Meeting zeigen. Ein ungültiger Beleg verwirft die gesamte Änderung.

Ein Meeting erlaubt bis zu 32 Ordner, 32 Tags, 100 Teilnehmer und 32 Agent-Notizen. Für die gespeicherten JSON-Objekte der Notizen gelten 16 KiB pro Eintrag und 128 KiB insgesamt, einschließlich Metadaten. Tell prüft die Grenzen auch nach mehreren Änderungen. Bei Überschreitung lehnt Tell die ganze Änderung ab (REST 400). Das HTTP-Limit von 64 KiB je Anfrage gilt zusätzlich.

### Windows und Linux

Die Rust-Adapter bieten beide Schreiboperationen über HTTP (`/v1` und `/mcp`) mit denselben Feldern, Grenzen und Besitzregeln. Über stdio gibt es kein Token und deshalb keine dieser Operationen. Abweichungen:

* Statt des ganzen Meeting-Bereichs gilt für den Import der eigene Schalter „Meetings von Agents importieren lassen“ (`meetingImport` in `mcp-access.json`, standardmäßig aus). Ausgeschaltet antwortet Tell mit 404. Nur der Mensch schaltet ihn ein. Fenster und Server lesen die Datei gleich: Ein fehlendes Feld wie `sharedMeetings` gibt nichts frei und lässt den Import unberührt. Hat ein bekanntes Feld den falschen Typ, ist nichts freigegeben und der Import aus.
* Ein Import ist zunächst nicht freigegeben. Lesen und `update_meeting` gelingen erst nach „Für KI-Agents freigeben“ an diesem Meeting. Notizen und Metadaten lassen sich schon beim Import mitgeben.
* `POST /v1/meetings/{id}/notes` und `tell_add_note` legen eine einzelne Notiz ohne Belege an. Geschützte Wörter, Größen und Besitz prüfen sie wie `update_meeting`.
* Überschreiten vorhandene Agent-Notizen eines Meetings schon 128 KiB, weil eine ältere Fassung sie zuließ, nimmt Tell Kürzungen und Wiederholungen an, aber kein Wachstum.
* Weder Import noch Änderung erzeugen ein Webhook-Ereignis, auch kein `meeting.created`.
* Eine REST-Ablehnung enthält eine kurze Meldung als JSON. Sie ist für fehlende, gesperrte und nicht freigegebene Meetings dieselbe. Je Anfrage gelten 128 KiB statt 64 KiB.
* Bei gesetzter Agent-Sperre gilt 503 vor jeder anderen Prüfung.
* Agent-Notizen, Ordner, Tags und Teilnehmer bleiben auf dem Gerät. Titel und Transkript eines Imports gehen wie bei jedem Standard-Meeting in den Geräte-Sync.
* Löscht der Mensch einen Import, legt ein erneuter Aufruf mit derselben `external_source_id` ihn wieder an.

## Verarbeitung und lokale Hinweise

Die Aufnahme beginnt in `recording`. Beim Stopp sichert Tell in `finalizing_audio` die Spuren und verarbeitet sie in `transcribing`. Die Oberfläche zeigt die aktuelle Stufe. Die terminale Phase beschreibt die gesicherte Fassung.

- `ready` bedeutet, dass das vollständige Transkript gespeichert ist.
- `partial_recovery` zeigt geretteten Text mit Lücken. Das Meeting ist beendet und nimmt Marker an. Für Standard-Meetings bleiben Sync und Export möglich. Die Spurwarnung bleibt sichtbar.
- `failed_retryable` signalisiert, dass kein Text gerettet wurde. Unter Windows bleibt `finished` dann falsch.

macOS und Windows erzeugen `meeting.completed` nach dem dauerhaften Speichern des Aufnahmeendes und des Verarbeitungsergebnisses. Bei Lücken oder fehlendem Text folgt `meeting.failed`. Nur vollständiger Text löst `transcript.ready` aus. Die Zustellreihenfolge ist offen.

Windows schreibt `lifecycle` und die offenen `pending_notices` zusammen mit dem Meeting. Jeder Eintrag enthält `phase`, `changed_at_ms` in Unix-Millisekunden und eine `notice_id`. Das Bestätigen entfernt nur diese ID. Ein Neustart schließt unterbrochene Phasen einmalig als unvollständig ab. macOS hält den jüngsten Abschlusshinweis und seinen Lesestatus im verschlüsselten Journal. Der Zeitpunkt bleibt beim Bestätigen unverändert. Die lokale Inbox funktioniert unabhängig von der Zustellung der [Webhooks](events-v1.md).

## iPhone über TellSync

1. iPhone und Mac mit demselben Tresor und HTTPS-Relay koppeln. Für neue Diktate auf beiden Geräten
   „Diktate per TellSync teilen (nur Text)“ aktivieren. Standard-Meetings nutzen den bestehenden Geräte-Sync.
2. In Tell auf dem Mac die gewünschten Agent-Bereiche und Einträge freigeben und ein Token mit den oben
   genannten Scopes erstellen. Die Sync-Freigabe allein erteilt keinen API-Zugriff.
3. Die Mac-App synchronisieren lassen oder `tell-mcp serve --http --sync` im selben Benutzerkonto starten.
   `--sync` steht direkt nach `--http`. Der Leser verwendet den vorhandenen Kopplungsschlüssel und das
   konfigurierte Relay. `TELL_RELAY_URL` überschreibt die Relay-Adresse. WSS signalisiert Änderungen,
   zusätzlich prüft der Leser alle 15 Sekunden. Er veröffentlicht keine eigenen Sync-Änderungen.
   Für Meetings braucht der Prozess Zugriff auf den Journalschlüssel im macOS-Anmeldeschlüsselbund.
   macOS kann beim ersten Zugriff um Freigabe bitten. Vor dem unbeaufsichtigten Betrieb die
   Meeting-Abfrage einmal im angemeldeten Benutzerkonto prüfen.

Nach lokalem Import lesen `GET /v1/dictations`, `GET /v1/meetings` und die Tools `tell_search_dictations`,
`tell_list_meetings` und `tell_search` über `POST /mcp` denselben Bestand. Konfigurierte Mac-Webhooks
erhalten die freigegebenen Ereignisse. Der [Diktat-Tresor](tsb1.md#optionaler-diktat-tresor) nutzt das
Relay. Der Mac nimmt darüber auch Diktate der Quelle `android` an. Der iPhone-Client sendet Diktate und importiert keinen Mac-Diktatverlauf.

Nur neue, in der Tell-App begonnene und gespeicherte Standard-Diktate dürfen das iPhone verlassen.
Bei Tastaturaufträgen lässt sich die Ziel-App nicht verlässlich nachweisen. Diese Aufträge und
wiederhergestellte Aufnahmen bleiben deshalb ausgeschlossen. Für Passwortfelder, ausgeschlossene Apps,
Inkognito, Geräteschutz, lokale Meetings einschließlich POINT und Kunde sowie unlesbare Freigaben
bleibt die Übertragung gesperrt. Es werden keine Audiodaten übertragen.

## Direkter iPhone-Webhook

Der [optionale HTTPS-Webhook](events-v1.md#direktversand-vom-iphone) läuft unabhängig von TellSync
und dem Mac. Beide Schalter sind anfangs aus. Bei aktiviertem Direktversand erhält der konfigurierte
Empfänger freigegebenen Text im Ereignis. Er benötigt dafür keinen Zugriff auf die Mac-API.
Wer beide Wege am selben Empfänger nutzt, erhält getrennte Ereignisse vom iPhone und vom Mac.
