# Tell für iPhone: App-Store-Paket

App `6840612391`, Bundle `app.usetell.Tell`, Hauptsprache `de-DE`. Im Store ist 1.0.3, 1.0.6 (32) liegt seit 14.12.2026 bei der Prüfung.

## Eine Version veröffentlichen (erst nach Lucas Go), Beispiel 1.0.6

Texte, Review Notes und das signierte Paket liegen bereit. `$IPA` ist der Export des Release-Archivs; vorher
muss `ios/scripts/check-release-audio.sh` darauf grün sein.

```sh
cd ios/AppStore
APP=6840612391
asc builds upload --app $APP --ipa "$IPA" --wait
# Beschreibung und Screenshots bleiben wie in 1.0.3, neu sind „Was ist neu“ und die Review Notes.
asc versions create --app $APP --version 1.0.6 --platform IOS --copy-metadata-from 1.0.3 --exclude-fields whatsNew
asc metadata plan --app $APP --version 1.0.6 --platform IOS --dir ./asc --include localizations,review-information
asc metadata approve --review-dir .asc/metadata/review --all
asc metadata apply --app $APP --version 1.0.6 --platform IOS --dir ./asc \
  --include localizations,review-information --review-dir .asc/metadata/review --confirm
asc versions attach-build --app $APP --version 1.0.6 --platform IOS --build-number 32
asc validate --app $APP --version 1.0.6
```

Danach im Web prüfen, ob die Screenshots übernommen sind und die Telefonnummer beim Review-Kontakt steht, und
einreichen. App-Datenschutz, Altersfreigabe, Kategorien und Preis ändern sich mit 1.0.6 nicht.

## Dateien

| Datei | Inhalt |
|---|---|
| `asc/app-info/de-DE.json` | Name, Untertitel, Datenschutz-URL |
| `asc/version/1.0.6/de-DE.json` | „Was ist neu“, Beschreibung, Werbetext, Keywords, Support- und Marketing-URL |
| `asc/version/1.0.0/de-DE.json` | dasselbe für die erste Version |
| `asc/categories.json` | Produktivität, zweite Kategorie Dienstprogramme |
| `asc/age-rating.json` | Alle Fragen „nein“ bzw. `NONE` (4+) |
| `asc/review-information.json` | Kein Demo-Konto; der Review-Kontakt steht nur in App Store Connect, Notes = englischer Teil von `review-notes.txt` |
| `review-notes.txt` | Review Notes auf Englisch und Deutsch |

Längen (geprüft mit `asc metadata validate --check-urls`, 0 Fehler): Name 23/30, Untertitel 29/30,
Werbetext 159/170, Keywords 95/100 Bytes, Beschreibung 1.933/4.000, „Was ist neu“ 749/4.000, Review Notes 2.807/4.000.
Support (`/support`) und Datenschutz (`/datenschutz`, mit Abschnitt „Tell auf dem iPhone“) antworten live mit 200.

Das ASC-Feld für Review Notes fasst 4.000 Zeichen, beide Sprachen zusammen sind länger. Deshalb geht nur
der englische Teil nach ASC; ändert sich `review-notes.txt`, `notes` in `review-information.json` mitziehen.

## Erstrelease 1.0.0 (erledigt, zum Nachschlagen)

```sh
cd ios/AppStore
APP=6840612391; VID=03a381df-7cf1-4431-b465-c1228ba56db2
: "${COPYRIGHT:?© Jahr und Name, wie in App Store Connect}"

# 1. ASC-Version heißt "1.0", der Build "1.0.0". Angleichen, sonst findet ASC den Build nicht.
asc versions update --version-id $VID --version 1.0.0 --copyright "$COPYRIGHT"

# 2. Texte, Kategorien, Altersfreigabe, Review-Infos
asc metadata plan  --app $APP --version 1.0.0 --platform IOS --dir ./asc \
  --include localizations,categories,age-rating,review-information
asc metadata approve --review-dir .asc/metadata/review --all
asc metadata apply --app $APP --version 1.0.0 --platform IOS --dir ./asc \
  --include localizations,categories,age-rating,review-information \
  --review-dir .asc/metadata/review --confirm

# 3. Rechte, Preis, Verfügbarkeit, Build
asc apps update --id $APP --content-rights DOES_NOT_USE_THIRD_PARTY_CONTENT
asc pricing schedule create --app $APP --free --base-territory DEU
asc pricing availability create --app $APP --all-territories --available true --available-in-new-territories true
asc versions attach-build --version-id $VID --build-number 24

# 4. Kontrolle
asc validate --app $APP --version-id $VID
```

Ein read-only `asc metadata plan` gegen die heutige Version `1.0` ergibt 40 neue Felder und eine Änderung:
der heutige Name mit Gedankenstrich wird zu „Tell: Diktat & Tastatur“.

Content Rights „keine Inhalte Dritter“: Die Sprachmodelle (Parakeet, CC-BY-4.0) sind Software-Bausteine, kein
angezeigter Inhalt; der Lizenzhinweis steht in der App unter „Lizenzen & Hinweise“.

## App-Datenschutz in ASC

Nur im Web eintragen und veröffentlichen, die API kann es nicht.

**„Erfassen Sie oder Ihre Drittanbieter Daten von dieser App?“ → Ja**, genau diese zwei Typen:

| Datentyp | Was es ist | Zweck | Mit Identität verknüpft | Tracking |
|---|---|---|---|---|
| Kennungen › Nutzer-ID | Zufällige Tresor-ID des Geräte-Sync und ihr Prüfwert | App-Funktionalität | Nein | Nein |
| Sonstige Daten › Andere Datentypen | Name, Größe, Prüfsumme und Zeit jedes verschlüsselten Sync-Pakets | App-Funktionalität | Nein | Nein |

Ergebnis im Store: **„Nicht mit dir verknüpfte Daten“** mit diesen zwei Einträgen, **kein Tracking**.
Beide entstehen erst, wenn jemand den Geräte-Sync einschaltet (standardmäßig aus). Apple zählt sie als
erfasst, weil das Relay `sync.usetell.app` sie speichert. Der Inhalt ist auf dem iPhone mit CryptoKit
verschlüsselt, das Relay hat keinen Schlüssel.

Nicht erfasst: Audio, Diktate, Tippdaten, Kalender, Transkripte und Zusammenfassungen (bleiben auf dem
iPhone), Modell-Download von Hugging Face (Dateiabruf ohne Nutzerinhalt), Werbung, Analyse, Absturz-SDKs
(keine in der App). Speichert das Relay je IP-Adressen, ändert sich dieses Label.

Export-Compliance: `ITSAppUsesNonExemptEncryption = false` stimmt, die App verschlüsselt nur mit CryptoKit
(Verschlüsselung des Betriebssystems).

## PrivacyInfo-Audit

Abgeglichen mit Apples Required-Reason-APIs über alle Quellen, die in das jeweilige Target kompiliert werden
(`project.yml`), inklusive `TellCore` und FluidAudio 0.18.3 (bringt kein eigenes Manifest mit, wird statisch
gelinkt und ist damit über App und Tastatur abgedeckt).

| API-Kategorie | Wo im Code | HEXMobile | HEXKeyboard | HEXWidgets |
|---|---|---|---|---|
| UserDefaults `CA92.1`, `1C8F.1` (App Group) | Einstellungen, App Group `group.app.usetell.tell` | ✓ | ✓ | nicht genutzt |
| FileTimestamp `C617.1` | `contentModificationDate`/`creationDate` im Spool und Verlauf, `fstat` in `TypingDecoder`/`HexWordList` | ✓ | ✓ | nicht genutzt |
| SystemBootTime `35F9.1` | `systemUptime` (Tasten-Timing, Live-Vorschau), `mach_absolute_time` in `TellMeetings` | ✓ | ✓ | nicht genutzt |
| DiskSpace `E174.1` | `volumeAvailableCapacityForImportantUsage` vor Modell-Download und Aufnahme | ✓ | ✓ | nicht genutzt |
| ActiveKeyboards `3EC4.1`, `54BD.1` | `activeInputModes` (Einrichtung, Tastatur) | ✓ | ✓ | nicht genutzt |

Ergebnis: **vollständig, keine Änderung nötig.** Die Widgets kompilieren nur `HEXWidgets`, `HEXActivity`,
`HexTheme.swift` und `TellMark.swift`, dort steht keine dieser APIs; ihr leeres Manifest ist richtig. Alle drei
Manifeste setzen `NSPrivacyTracking = false` ohne Tracking-Domains und landen im gebauten `Tell.app` und
seinen beiden `.appex`.

## Was noch fehlt

| Punkt | Wer | Stand |
|---|---|---|
| Screenshots iPhone 6,9″ | erledigt | `screenshots/de-DE/` (1320×2868, RGB ohne Alpha), in ASC im Set `APP_IPHONE_67` |
| Review-Infos mit Telefonnummer | Luca im ASC-Web | ASC lehnt das Anlegen ohne `contactPhone` ab; Kontakt dort eintragen, englische Notes aus `review-information.json` |
| App-Datenschutz veröffentlichen | Luca im ASC-Web | Antworten siehe oben |
| Schritte 1 bis 3 | erledigt (05.12.2026) | Version 1.0.0, Texte, Kategorien, Altersfreigabe, Rechte, Gratis, 175 Länder, Build 24 |
