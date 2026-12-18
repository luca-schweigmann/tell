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
