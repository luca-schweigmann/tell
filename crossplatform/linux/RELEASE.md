# Linux-Release freigeben

Kandidat bauen und prüfen (ohne Schlüssel, lokal, Linux x86_64 mit podman):

```sh
crossplatform/linux/release.sh --verify <commit>        # zweimal von null bauen, Bytes vergleichen -> dist/
crossplatform/linux/release-check.sh crossplatform/linux/dist --public <Ordner mit dem öffentlichen Stand>
```

`dist/release.json` hält Commit, Werkzeuge, Modell-Revision mit allen vier SHA-256 und die Artefakt-Summen fest. Danach nur
noch diese Schritte, jeder braucht Lucas Go. Dateinamen sind fest, die Downloads laufen über R2 `tell-downloads` und den
Worker `downloads-worker` (Standard `Cache-Control: public, max-age=3600`).

1. **Signieren (Mac, Sparkle-Schlüssel):** `sign_update -p dist/manifest.json > dist/manifest.json.sig`, genau die
   `manifest.json` aus `dist/`, Byte für Byte. Gegenprobe: Signatur mit `app/sparkle-public-key.txt` prüfen (Ed25519 über
   die Datei), sonst lehnt jede installierte Version das Update ab (`bad_signature`).
2. **Hochladen, immer dieselben Bytes an beide Stellen:** 0.1.0 lag mit zwei verschiedenen Builds im Netz
   (`tell-linux-x86_64.tar.gz` ≠ `updates/linux-x86_64/tell-linux-x86_64.tar.gz`). Reihenfolge, damit kein Client ein
   Manifest zu einem fremden Archiv bekommt:
   1. `tell-linux-x86_64.tar.gz` und `Tell-linux-x86_64.AppImage` an die Wurzel (Website-Download).
   2. `updates/linux-x86_64/tell-linux-x86_64.tar.gz`.
   3. Zuletzt `updates/linux-x86_64/manifest.json` und `manifest.json.sig`.
   Alle mit `Cache-Control: no-cache` hochladen (oder Cache leeren), sonst liefert der Rand bis zu einer Stunde altes
   Archiv mit neuem Manifest: das Update scheitert dann an `bad_hash`.
3. **Nach dem Hochladen prüfen:** öffentliche Dateien laden und `sha256sum -c dist/SHA256SUMS` (beide Tarball-Pfade müssen
   dieselbe Summe haben), Manifest-Summe = Tarball, dann `release-check.sh` mit `--public` auf die geladenen Dateien.
4. **Bestehende 0.1.0-Installationen:** `tell update` holt 0.1.1 über das signierte Manifest; das Modell bleibt (gleiche
   Summen). Wer 0.1.0 frisch nicht installieren konnte, braucht den neuen Download; das öffentliche 0.1.0-AppImage hatte
   gar keinen Modell-Download.

## 0.1.1 veröffentlicht (15.12.2026)

Gebaut aus `2ce0386ea17519717538a3dad6ebbc249bc494d4` mit `release.sh --verify` (zwei Bauten bytegleich), geprüft mit
`release-check.sh` (frisches Ubuntu 24.04, echter Modell-Download, Update von 0.1.0 mit Testschlüssel, öffentliches 0.1.0 zum
Vergleich). Wiederherstellen: `release.sh --verify 2ce0386` liefert dieselben Summen.

```
841856540cdb6b54f944755c5eb7d33d1c805b81e1977409486e11a37479ce6c  tell-linux-x86_64.tar.gz
135d6323dd7103f6b3a3557a516bcd746fe8ec199e9887fc8fd595efa373bdd5  Tell-linux-x86_64.AppImage
5d175244015fed45d9cb5864abeecf66395ed7a0f9556af6a2f854df445742d4  manifest.json
```

Modell: `csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8` an `ed5d745623472f97cfc2e6c2916ee248798fc5a8`, Encoder
`1afbe69c…` (auf `main` liegt seit 14.12.2026 `269c3819…`, daran scheitert das öffentliche 0.1.0).

Signiert am Mac Studio (`sign_update -p`, Keychain), gegen `app/sparkle-public-key.txt` geprüft:
`manifest.json.sig` = `P2tZV8+aZ+uzacFoKCcCyCLwCBgsZIVsCLaWUu+7JS3AvGcKF8yhr9P0n0w09kmwxr9KtRIS9HArAi8+LpGBAA==`.
Hochgeladen in obiger Reihenfolge mit `Cache-Control: no-cache`; alle fünf 0.1.0-Objekte vorher gesichert
(Mac Studio `~/Developer/agent-scratch/tell-linux-0.1.1-release/backup/`, Rückweg `upload.sh` daneben). Danach öffentlich
geladen: `sha256sum -c` grün, beide Tarball-Pfade identisch, Signatur gültig, `release-check.sh --public` gegen 0.1.0 grün,
und ein echtes öffentliches 0.1.0 holt per `tell update` 0.1.1 vom Live-Kanal.

## 0.2.0 veröffentlicht (18.12.2026)

Gebaut aus `2e3eaa7bca53ad28a58b8780afb2750d217c85df` mit `release.sh --verify` (zwei Bauten bytegleich), geprüft mit
`release-check.sh` (frisches Ubuntu 24.04, echter Modell-Download, Update von 0.1.1 mit Testschlüssel, AppImage) und
130/130 Chrome-UI-E2E-Checks.

```
063ab515661c621bdbbb95f1db7218e371b7a675d9dcf474dec26762ccf06de6  tell-linux-x86_64.tar.gz
61c4d1368232c220dddf07bf46b4b5af9e24fb8ef530078cbf4015c52c69a82b  Tell-linux-x86_64.AppImage
23fe3afd2f36ae8c80c66143f7ddf69ae340eac5dd5d7d778ddd3a1a2b717929  manifest.json
```

Signiert am Mac Studio (`sign_update -p`, Keychain), doppelt gegen `app/sparkle-public-key.txt` geprüft:
`manifest.json.sig` = `tljFkzIfNkR+R+zLf0gB6ci3GbBkGJ3JJEc/fgCVVn+40Ip1ig6/7pLueztbN2ccsVmybfnkUUNQqdPYcLoCCA==`.
Hochgeladen in obiger Reihenfolge mit `Cache-Control: no-cache`; alle fünf 0.1.1-Objekte vorher gesichert
(Mac Studio `~/Developer/agent-scratch/tell-linux-0.2.0-release/backup/`, Rückweg `upload.sh` daneben). Live-Readback
aller fünf Endpunkte grün, `tell update --json` gegen den öffentlichen Kanal liefert `ok: true, version: 0.2.0`.

## 0.2.1 veröffentlicht (19.12.2026)

Reproduzierbar mit `release.sh --verify` gebaut (zwei Bauten bytegleich), geprüft mit `release-check.sh`
(frisches Ubuntu 24.04, Update von 0.2.0 mit Testschlüssel, AppImage) und 134/134 Chrome-UI-E2E-Checks.

```
868b4e682de292ece9f41fad63a8e55c3402eca4856165ccd1d45e24fc8a9f05  tell-linux-x86_64.tar.gz
794f907f73b85d2607016227a6f664a62da15844211e6e79b21c9d4a84402046  Tell-linux-x86_64.AppImage
fa200df72fc788408e37053606a9a23c4e3b4655388e29df3e1d78d8fd455d81  manifest.json
```

Ed25519-Signatur (`sign_update --verify` und `openssl` gegen `app/sparkle-public-key.txt` geprüft, inkl. Negativprobe):
`manifest.json.sig` = `0YEZgLtLANWOVRZpICGz2qYEMy5UDW5AKdbZLODyTyF7HImgSWuLQPmv+qZNmFl6SCkdB6LmN7Y85SOGU1lPBg==` (SHA-256 `551bb8c613911a25ea4bcea3093f35c2ce4a97250a540564d2f514e40b2e59e3`).
Live-Readback aller fünf Endpunkte mit `Cache-Control: no-cache` byteidentisch grün; 0.2.0-Backup für Rollback gesichert.

## 0.2.2 veröffentlicht (20.12.2026)

Gebaut aus `cb95784f5cd641511103c5103fa67ef55c9c7e9e` mit `release.sh --verify` (zwei Bauten bytegleich laut `release.json`).
Neu: erste Diktatprobe beim Einrichten, ab 30 Sekunden Diktat bricht Esc erst beim zweiten Druck ab (X11 und Hyprland).

```
d3c180807f66acf4bbe2001848bfb395767d700215cb4798e68096567df132e5  tell-linux-x86_64.tar.gz
496f6cc336d6635b7b7a146598063bc44bbfd5ae23c1e011377fac5dd62dc772  Tell-linux-x86_64.AppImage
5015e63cd1188215117ee9a6a9bc2a36cf02c6ad093ecfc4ff2e5eb4da017dc1  manifest.json
```

`manifest.json.sig` = `45EkhGUARFrdFZMriesdYPwhIcVXUhzAcDVlE7vx5mTi8jp0ezjWoI8k9jR5/Nglkg3CSifc1gMgygsO21WYCA==`.
Am 22.12.2026 nachgeprüft: Signatur gültig gegen `app/sparkle-public-key.txt`, alle fünf öffentlichen Dateien byteidentisch
mit dem GitHub-Release `v0.2.2`. Eintrag nachgetragen, ein Protokoll von `release-check.sh` liegt hier nicht vor.

## 0.3.0 veröffentlicht (23.12.2026)

Tell Linux V2, Funktionsstand von Tell für Windows 0.6.0 und Mac 5.11.0. Clips gibt es unter Linux noch nicht.

- **Diktat:** Unter X11 und Hyprland fügt Tell nur ein, wenn die Fenster-ID beim Start und beim Einfügen lesbar und noch
  dieselbe ist (ist keine Fenster-ID lesbar, greift diese Prüfung nicht); sonst bleibt der Text im Verlauf und auf der
  Rettungskarte. Sway, GNOME und KDE unter Wayland haben diese Prüfung noch nicht. Tastenmodi (antippen, halten,
  automatisch), Inkognito, Diktierprofile je App, ausgeschlossene und geschützte Apps.
- **Oberfläche (`tell ui`):** dieselbe wie unter Windows, mit Rettungskarte, Suche, Agents, MCP, Webhooks und Sperre für den
  Agent-Zugriff.
- **Geräte-Sync:** Ende-zu-Ende verschlüsselt über ein HTTPS-Relay, Schlüssel im Schlüsselbund (Secret Service). Ohne
  Schlüsselbund liegt er in einer Datei nur für den Benutzer, und die Oberfläche sagt das. Der Abgleich läuft, solange
  `tell ui` läuft.
- **Meetings:** Mikrofon und Call-Ton als zwei getrennte Spuren über PipeWire. Die Aufnahme startet erst, wenn du bestätigst,
  dass alle einverstanden sind (§ 201 StGB). „Nur Text“ hält den Ton im Arbeitsspeicher.

Release-Commit: `b77c2e46cdf073db2f565b793d6c083e089ea109`.

```
37e3ab4e940b93e5ce464da4fe20cb9d88ba26f4996fc57cb9cc601534f7110e  tell-linux-x86_64.tar.gz (16.419.034 Bytes)
cfebc21dafb876b502666fb494925804df59ec32822db9580f2f68c81ae3df06  Tell-linux-x86_64.AppImage (15.849.976 Bytes)
c2086192b627a4102d359ced6217f0e67aa210111efeef0d8383928d1c9be0bc  manifest.json
```

`manifest.json.sig` = `nn03EZtv5BS6r28y9sKMuopB2bObOmx+fcJLdwgOSTiK3FH/OsCyhkMnwg3bDxq8t+88Rpwi+hbZst1qzdvmDA==`.
Am 23.12.2026 live auf R2 geprüft: alle fünf öffentlichen Dateien haben diese Summen, beide Tarball-Pfade sind identisch, die
Signatur ist gültig gegen `app/sparkle-public-key.txt` (inkl. Negativprobe). Ein öffentliches 0.2.2 aus dem GitHub-Release
`v0.2.2` holt in frischem Ubuntu 24.04 per `tell update --json` 0.3.0 vom Live-Kanal; Wörterbuch und Modell bleiben erhalten.

Auch `updates/linux-x86_64/SHA256SUMS` und `updates/linux-x86_64/release.json` wurden am 23.12.2026 auf 0.3.0 nachgezogen.

**Tag:** Das GitHub-Release [`linux-v0.3.0`](https://github.com/luca-schweigmann/tell/releases/tag/linux-v0.3.0) ist seit dem
23.12.2026 öffentlich (Pre-Release, sechs Dateien inkl. `manifest.json.sig`). Der Tag zeigt auf den Public-Sync-Commit
`e617d0ba0c262d92d4329d4867100f38b1a99417`. `v0.3.0` bleibt unberührt bei Windows (08.12.2026).
