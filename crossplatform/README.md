# Tell Cross-Platform PoC (Linux + Windows)

> **Heutiger Stand:** Tell für Linux ist als `0.3.0` veröffentlicht (`linux-v0.3.0`, 23.12.2026), mit `tell ui`, Meetings, Geräte-Sync
> und lokalem MCP-Server; nur Clips fehlen dort noch. Maßgeblich sind `linux/README.md` und `linux/RELEASE.md`. Der Text
> unten ist der Bericht zum Machbarkeitsnachweis samt damaligem Plan.
> Für Windows ist heute der [Microsoft Store (MSIX)](windows/packaging/SIGNPATH.md) der signierte Hauptweg.
> Setup und portable ZIP auf GitHub bleiben unsignierte Vorschauen.

## Geräteverlust bei blockiertem Schlüsselwechsel

Windows und Linux behalten den bisherigen Schlüssel, solange Pakete unlesbar sind. Versuche zunächst einen neuen Abgleich.
Musst du ein verlorenes Gerät sofort ausschließen, sichere die lokalen Daten der erreichbaren Geräte.
Änderungen, die nur auf dem Relay liegen, gehen beim Leeren verloren.

1. Öffne im Geräte-Sync **Erweitert** und bestätige **Sync-Tresor leeren** mit `LEEREN`. Tell trennt diesen Rechner und behält die lokale Bibliothek.
2. Wähle **Neuen Sync starten**. Sichere die neuen zwölf Wörter und kopple nur die verbliebenen Geräte mit dem neuen Tresor.

Das verlorene Gerät behält seine lokalen Kopien. Geräte mit den alten Wörtern können wieder in den alten Tresor schreiben.
Für Android gilt der [Ablauf mit separatem Entkoppeln](../android/README.md#geräte-sync).

## Historischer Machbarkeitsnachweis

Stand 29.11.2026, Branch `feat/tell-crossplatform-poc`. Nichts hier ist Teil von Tell macOS: `TellCore/`, `app/` und
`/Applications/Tell.app` bleiben unberührt. Dieser Ordner hält einen schlanken Rust-Kern (`tell-core-rs/`), die
Benchmark-Skripte (`bench/`) und den Plan für Linux und Windows 11.

## Ergebnis

Parakeet TDT 0.6B v3 läuft auf dem Factory PC (Ryzen 5 3600, Linux, nur CPU) über sherpa-onnx mit **RTF 0,053**:
ein 5-s-Diktat ist **0,34 s** nach dem Loslassen erkannt, 20–30 s in 1,3 s, 90 s in 5,1 s am Stück bzw. **0,9 s Rest**,
wenn wie in Tell macOS schon während der Aufnahme stückweise erkannt wird. Bestes Setup auf x86 ist **FP32 statt INT8**
mit **6 Threads (= physische Kerne)** und **30-s-Stücken**: schneller als INT8 und mit **WER 5,67 %** gleich gut wie
Tell macOS auf der Neural Engine (6,67 % auf denselben 10 Clips). Der Rust-Kern `tell` transkribiert damit real auf Linux
(identischer Text wie die Python-Messung), seine Nachbearbeitung trifft alle 375 Paritätsfälle von Tell macOS, und
`cargo test` ist auf macOS und Linux grün (96 Tests); Windows x64/ARM64 kompiliert (`cargo check`).

## Zweite Erkennung: Cohere Transcribe 2.0 Nano (optional, Stand 10.12.2026)

`tell-core-rs` kann neben Parakeet (Standard) **Cohere Transcribe 2.0 Nano** als ONNX rechnen, Feature `cohere-onnx`, ohne
Python und ohne PyTorch. Default-Features und bestehende Builds bleiben unverändert.

```sh
cargo build --release --manifest-path tell-core-rs/Cargo.toml --features sherpa,cohere-onnx
tell config set asr-engine cohere-nano     # zurück: parakeet
tell config set cohere-mode clean          # oder verbatim
tell config set cohere-language auto       # oder de, mehrere mit Komma: de,en
tell doctor                                # sagt, was für Cohere noch fehlt
```

Zwei Dinge liegen im Datenordner (Linux `~/.local/share/tell`, Windows `%APPDATA%\Tell`):

1. **ONNX Runtime** (getestet mit 1.32.0, offizielles Release von `microsoft/onnxruntime`): `runtime/libonnxruntime.so` bzw.
   `runtime\onnxruntime.dll`. Alternativ neben `tell`, über `ORT_DYLIB_PATH` oder (nur Linux) die Runtime der Distribution.
2. **Modell:** `models/cohere-transcribe-2.0-nano-onnx/`, das **entpackte** Bundle von
   `whisperian/cohere-transcribe-2.0-nano-onnx` (`config.json`, `frontend.f32`, `tokenizer.json`, `encoder/`, `cache_init/`,
   `decoder/` jeweils mit `model.onnx` und `model.onnx.data`). Das Repo liefert die Gewichte gepackt; das Entpacken ist ein
   einmaliger Einrichtungsschritt mit dessen `unpack.py` (braucht Python und numpy). Tell selbst lädt und entpackt nichts.

**Gemessen** (Boat `large`, AMD EPYC, 4 Threads, Ubuntu 24.04, ONNX Runtime 1.32.0, Median aus 3 Läufen, ein Prozess je Clip;
Audio: 4 FLEURS-Testclips DE/EN von Cohere, die 3–90-s-Clips daraus zusammengesetzt):

| Clip | Cohere ms (DE / EN) | Cohere Peak-RSS | Parakeet INT8 ms (DE / EN) | Parakeet Peak-RSS |
|---|---:|---:|---:|---:|
| 3 s | 113 / 96 | 498 MB | 124 / 127 | 837 MB |
| 10 s | 286 / 240 | 529 MB | 368 / 294 | 895 MB |
| 25 s | 578 / 520 | 528 MB | 723 / 714 | 1052 MB |
| 30 s | 679 / 610 | 569 MB | 888 / 840 | 1128 MB |
| 90 s | 1942 / 1802 | 773 MB | 2575 / 2552 | 1162 MB |

Modell laden: 0,33–0,44 s warm, 1,0–2,7 s mit geleertem Seiten-Cache (Parakeet warm 1,2 s). 20 min am Stück: 26,6 s,
883 MB, keine Lücke an den Stückgrenzen. Dienst mit geladenem Modell: 490 MB im Leerlauf, 552–575 MB nach Diktaten,
0 CPU-Ticks in 10 s. Der Rust-Text war auf allen 14 Clips zeichengleich mit `transcribe.py` (Python-Referenz). WER gegen die
FLEURS-Referenz auf diesen nur 4 Clips: Cohere 4,3 % DE / 7,9 % EN, Parakeet INT8 19,1 % / 12,7 %. Das ist **kein**
Ersatz für den Vergleich auf dem Real-Voice-Testset; Standard bleibt deshalb Parakeet.

Fehlt etwas, ist die Binärdatei ohne `cohere-onnx` gebaut oder lädt ein Graph nicht, nimmt Tell **Parakeet** und nennt den
Grund (`tell doctor`, `status --json`, Feld `fallback` bei `transcribe`).

**Lizenz:** Cohere Transcribe 2.0 Nano © Cohere Labs, [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0)
(`CohereLabs/cohere-transcribe-2.0-nano`). ONNX-Konvertierung: `whisperian/cohere-transcribe-2.0-nano-onnx`, INT8-Decoder aus
`Masterx/cohere-transcribe-2.0-nano-ONNX`, beide Apache 2.0. Wer das Modell weitergibt, legt `LICENSE` und `NOTICE.md` aus
dem Bundle bei.

## Messaufbau

- **Modell:** Parakeet TDT 0.6B v3 als sherpa-onnx-Export (`csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8`,
  Encoder-SHA256 `1afbe69c1ffdabee…`, auf allen drei Maschinen identisch) und FP32 (`csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3`).
  Unter Linux laden Installer und AppImage über [fetch-model.sh](linux/share/fetch-model.sh) den hier gemessenen
  INT8-Encoder `1afbe69c1ffdabee…` aus Revision `ed5d745623472f97cfc2e6c2916ee248798fc5a8`. Am 14.12.2026 wechselte
  der Modellzweig `main` auf `269c3819b33395c9…`. Ein Wechsel in Tell erfordert eine neue Messung.
  Unter Windows kommt Parakeet Ultra aus `windows/packaging/build-ultra-int8.py` zum Einsatz (6,2 statt 12,5 %
  Wortfehler auf 465 Diktaten, keine englischen Passagen). Die Tabellen unten stammen vom alten Encoder, der bei
  Pausen ganze Sätze ausließ.
  Ein offizielles FP16-Export für sherpa-onnx gibt es nicht (das HF-Repo `…-v3-fp16` ist leer); auf CPU wäre FP16 in
  ONNX Runtime ohnehin langsamer als INT8, weil x86 ohne AVX512-FP16 intern auf FP32 hochrechnet.
- **Laufzeit:** `sherpa-onnx` 2.0.3 (Python-Wheel, bündelt ONNX Runtime CPU), Greedy-Decoding, `provider=cpu`.
  Ein Prozess je Konfiguration (saubere RSS- und Kaltstartwerte), je Clip 3 Wiederholungen, Median.
- **Clips:** 10 eigene Luca-Clips aus `test400`/`test_long`, alle in `clean_ids.txt` (Privacy-Filter bestanden):
  4 kurz (3,6–5,6 s), 4 mittel (23,4–31,6 s), 2 lang (76 s, 103 s), zusammen 300,9 s. Liste: `bench/clips.txt`.
  **Abweichung vom Auftrag:** Die ursprünglich genannten 10 IDs (M1-Liste) sind bis auf `1794875904` nicht freigegeben
  (Privacy-Filter: lokale Profil-Begriffe bzw. Session-Flag). Sie haben den Mac nicht verlassen;
  stattdessen dieselben Längenklassen aus freigegebenen Clips, auf allen drei Maschinen identisch.
- **Textqualität:** WER (Normalisierung aus `bench/real/score.py`) gegen (a) Tell macOS selbst (Parakeet v3 über
  FluidAudio/CoreML auf der Neural Engine, `v31_stt` bzw. `tell51_test_long_stt`) = Paritätsmaß, und (b) die Silver-Referenz
  (superwhisper-Cloud `rawResult`).
- **Kaltstart** = Prozess lädt Modell (`OfflineRecognizer`), Datei liegt im Page-Cache (kein `drop_caches` ohne root).
  „1. Inferenz“ = erster Decode direkt danach (kürzester Clip, enthält Graph-/Allocator-Warm-up).
- **Last:** Mac Studio und mamac liefen parallel unter normaler Agent-Last (Mac Studio ~40 % CPU belegt, mamac ~38 % und
  RAM voll); die Mac-Werte sind daher eher pessimistisch. Der Factory PC war idle (Load 0,00).

## Messwerte

### Empfohlene Einstellung je Maschine (Median aus 3 Läufen je Clip)

„Rest“ = Wartezeit nach dem Loslassen beim 76-/103-s-Clip, wenn die früheren Stücke schon während der Aufnahme erkannt
wurden (= Dauer des letzten Stücks). „Kaltstart“ = Modell laden; „1. Inf.“ = erster Decode danach.

| Maschine | Einstellung | Kaltstart | 1. Inf. | kurz 3,6–5,6 s | mittel 23–32 s | lang 76/103 s am Stück | Rest lang | RTF | Peak-RSS | WER vs Tell-Mac | WER vs Silver |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **Ryzen 5 3600, Linux** | **FP32, 6 Thr., 30-s-Stücke** | 3,07 s | 258 ms | **338 ms** | 1274 ms | 5148 ms | **933 ms** | **0,053** | 3360 MB | **4,65 %** | **5,67 %** |
| Ryzen 5 3600, Linux | INT8, 6 Thr., 30-s-Stücke | 2,19 s | 234 ms | 317 ms | 1423 ms | 6075 ms | 1008 ms | 0,059 | 1813 MB | 8,46 % | 8,23 % |
| Ryzen 5 3600, Linux | Rust `tell transcribe`, FP32, 6 Thr. (ein Prozess je Clip) | ~3,1 s | – | 346 ms | 1379 ms | 5301 ms | – | 0,056 | 2836 MB | 4,65 % | 5,67 % |
| M1 Pro (mamac) | FP32, 4 Thr., 30-s-Stücke | 3,00 s | 590 ms | 412 ms | 1891 ms | 7692 ms | 1409 ms | 0,077 | 3266 MB | 4,65 % | 5,67 % |
| M1 Pro (mamac) | INT8, 4 Thr., 30-s-Stücke | 1,25 s | 187 ms | 220 ms | 987 ms | 4271 ms | 696 ms | 0,041 | 1981 MB | 11,28 % | 10,92 % |
| M4 Max (Mac Studio) | FP32, 8 Thr., 30-s-Stücke | 5,61 s¹ | 812 ms¹ | 109 ms | 394 ms | 1645 ms | 346 ms | 0,016 | 3425 MB | 4,65 % | 5,67 % |
| M4 Max (Mac Studio) | INT8, 8 Thr., 30-s-Stücke | 1,58 s | 77 ms | 100 ms | 428 ms | 1893 ms | 337 ms | 0,019 | 2659 MB | 11,14 % | 10,78 % |
| M4 Max (Mac Studio) | **Tell macOS heute** (FluidAudio/CoreML, Neural Engine) | – | – | **57 ms** | 196 ms | 428 ms² | – | – | – | 0 (Referenz) | 6,67 % |

¹ Mac Studio lief unter Agent-Last (≈ 40 % CPU belegt); Kaltstart und erste Inferenz schwanken dort stark (gleiche FP32-Konfiguration
ohne Stücke: 1,23 s / 155 ms im ersten, 4,43 s / 499 ms im zweiten Lauf). ² Tell macOS erkennt lange Aufnahmen schon während des Sprechens (`StreamCut`).

### Thread-Sweep (RTF, ganze Clips ohne Stücke, kleiner = schneller)

| Threads | Ryzen INT8 | Ryzen FP32 | M1 Pro INT8 | M1 Pro FP32 | M4 Max INT8 | M4 Max FP32 |
|---:|---:|---:|---:|---:|---:|---:|
| 2 | 0,115 | – | 0,072 | – | 0,044 | – |
| 4 | 0,079 | 0,073 | **0,048** | 0,085 | 0,026 | – |
| 6 | **0,071** | **0,063** | 0,058 | – | 0,021 | – |
| 8 | 0,083 | – | 0,074 | – | **0,019** | 0,015³ |
| 12 | 0,080 | 0,104 | – | – | 0,021 | – |

³ Wiederholung; der erste FP32-Lauf (0,050) fiel in eine Lastspitze. Der M1 Pro hat 6 P- + 2 E-Kerne und lief mit vollem RAM
(16 GB, ~3 GB komprimiert) unter Last: ab 6 Threads landen Threads auf E-Kernen bzw. konkurrieren mit anderen Prozessen.

### Schwache Hardware (Factory PC künstlich verknappt: `taskset -c 0,1` = 2 physische Kerne, `num_threads=2`, RAM-Kappe per `systemd-run --user --scope -p MemoryMax=… -p MemorySwapMax=0`)

| Einstellung | RAM-Kappe | Ergebnis | kurz | mittel | lang am Stück | Rest lang | RTF | Peak-RSS | CPU (Ø Kerne) | WER vs Silver |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| INT8, ganze Clips | keine | ok | 545 ms | 2466 ms | 13258 ms | – | 0,118 | 3114 MB | 1,94 | 10,92 % |
| INT8, ganze Clips | 4 GB | ok | 555 ms | 2476 ms | 13412 ms | – | 0,119 | 3087 MB | 1,93 | 10,92 % |
| INT8, ganze Clips | 2 GB | **OOM-Kill (Exit 137)** beim 103-s-Clip | – | – | – | – | – | – | – | – |
| INT8, 15-s-Stücke | 2 GB | ok | 572 ms | 2443 ms | 10316 ms | 1227 ms | 0,102 | 1476 MB | 1,97 | 11,06 % |
| FP32, 15-s-Stücke | 4 GB | ok | 668 ms | 2775 ms | 10600 ms | 1284 ms | 0,110 | 2933 MB | 1,96 | 11,77 % |
| FP32, 15-s-Stücke | 2 GB | **OOM-Kill (Exit 137)**: Gewichte allein 2,4 GB | – | – | – | – | – | – | – | – |

**Urteil 2-Kern-Laptop:** Tell läuft sauber, wenn (1) INT8 genommen wird, (2) lange Aufnahmen stückweise laufen
(sonst OOM unter 2 GB) und (3) wie auf dem Mac schon während der Aufnahme erkannt wird. Dann warten kurze Diktate
0,55–0,57 s und lange nur ~1,2 s auf Text (RTF 0,10 = zwei Kerne erkennen zehnmal schneller als gesprochen wird).
Das ist benutzbar, aber spürbar langsamer als Tell auf dem Mac (57 ms). Ohne Mitlauf-Erkennung wartet ein 25-s-Diktat 2,4 s.
Die 15-s-Stücke ohne Kontext kosten Genauigkeit (WER +2,8 bis +6,1 Punkte gegen 30-s-Stücke); das Streaming im Rust-Kern muss
deshalb `StreamCut` mit 2 s Kontext links/rechts übernehmen, nicht blind schneiden.

### Was die Zahlen zeigen

- **INT8 lohnt auf Zen 2 nicht.** Ohne VNNI (Ryzen 3000 hat nur AVX2/FMA) rechnet ONNX Runtime die INT8-MatMuls kaum
  schneller als FP32, verliert aber 2,6–5,0 WER-Punkte. Auf dem M1 Pro ist INT8 1,9× schneller als FP32 (RTF 0,041 vs.
  0,077), auf dem M4 Max nicht mehr (0,019 vs. 0,016); Qualität kostet es überall.
- **FP32 ist auf allen drei CPUs bitgleich** (WER 4,65 / 5,67 % überall), INT8 nicht (x86 8,2–10,9 %, ARM 10,8–11,3 %):
  quantisierte Kernel unterscheiden sich je ISA. FP32 ist damit der einzige Weg zu plattformgleicher Ausgabe.
- **SMT bremst:** Auf dem Ryzen sind 6 Threads (physische Kerne) besser als 8 oder 12.
- **Lange Clips am Stück kosten RAM:** ganze 103 s brauchen 3,1 GB (INT8) bzw. 4,6 GB (FP32); 30-s-Stücke senken das auf
  1,8 / 3,4 GB und sind gleichzeitig schneller (Attention wächst quadratisch) und auf diesen Clips sogar genauer.
- **Kaltstart 2–3 s** auf dem Ryzen: Modell einmal beim App-Start laden und warm halten, dazu ein Warm-up-Decode (die erste
  Inferenz kostet ~250 ms extra). `tell transcribe` als einzelner Prozess je Clip zahlt diese Kosten jedes Mal (Wand-Zeit 3,4 s
  für 5 s Audio); in der laufenden Tell-App fällt das nur einmal beim Start an.
- **Nur 10 Clips:** Dass FP32-ONNX (5,67 %) hier vor Tell macOS ANE (6,67 %) liegt, ist ein Hinweis, kein Beleg. Vor einer
  Modellentscheidung für den Mac müsste der volle test400-Lauf auf dem Mac laufen.

## Optimale ONNX-Einstellung

| Ziel | Modell | `num_threads` | Stücke | Warum |
|---|---|---|---|---|
| **x86-64 Desktop/Laptop ≥ 8 GB** (Ryzen, Intel ohne VNNI) | **FP32** | physische Kerne (Ryzen 5 3600: **6**) | **30 s**, Schnitt im leisesten 100-ms-Fenster der letzten 5 s | schnellstes und genauestes Setup; RSS 2,9–3,4 GB |
| x86-64 mit AVX-VNNI/AVX512-VNNI (Zen 4+, Intel 12. Gen+) | erst messen | physische Kerne | 30 s | INT8 könnte dort schneller sein; Qualitätsverlust bleibt |
| **≤ 4 GB RAM oder 2 Kerne** | **INT8** | = Kerne | 15–30 s + Mitlauf-Erkennung | FP32 passt nicht unter 2 GB |
| Windows/Linux auf ARM64 (Snapdragon X) | INT8 Standard, FP32 als Option „Genau“ | P-Kerne | 30 s | ARM-INT8-Kernel schnell (vgl. M1 Pro) |

Immer: `provider=cpu`, `decoding_method=greedy_search`, `model_type=nemo_transducer`, ein `OfflineRecognizer` für die ganze
Laufzeit, Warm-up nach dem Laden. In `tell-core-rs`: `num-threads` Standard 0 = physische Kerne, höchstens 8, Modellvariante wird am Ordnerinhalt erkannt
(FP32 gewinnt, wenn beide da sind), Stücke ≤ 30 s.

## Linux (Wayland/Hyprland) – Erkenntnisse

- **Hotkey:** Wayland erlaubt kein globales Tastatur-Abhören. Drei Backends, Auswahl automatisch (`tell doctor` zeigt sie):
  1. **Hyprland** (`HYPRLAND_INSTANCE_SIGNATURE` gesetzt): `bind`/`bindr` in der Hyprland-Config oder per
     `hyprctl keyword bind`, die `tell trigger down|up` an den laufenden Kern schickt (Unix-Socket). `bindr` liefert das
     Loslassen, damit geht Push-to-talk wie auf dem Mac.
  2. **Andere Wayland-Compositors** (GNOME 48+, KDE 6): geplant über das XDG-Portal
     `org.freedesktop.portal.GlobalShortcuts`, noch nicht angebunden; bis dahin `tell dictate toggle` auf eine Taste legen.
  3. **X11:** `XGrabKey` über `x11rb` im Dienst, Loslassen über den echten Tastenzustand (`QueryKeymap`). Kein
     `evdev`/`/dev/input` direkt: braucht `input`-Gruppe und ist ein Keylogger-Muster.
- **Einfügen:** `wl-copy` + `wtype -M ctrl v -m ctrl` (bzw. `ctrl+shift+v` in Terminals), vorher `wl-paste` sichern und
  nach dem Einfügen zurückschreiben (Clipboard-Restore-Guard, auch im Fehlerpfad). `wtype` nutzt
  `zwp_virtual_keyboard_v1`, das Hyprland, Sway und wlroots können, GNOME/KDE nicht: dort Fallback `ydotool` (braucht
  `/dev/uinput`, hier `root:root 0600`) oder nur Zwischenablage + Hinweis. Text wird immer vor dem Einfügen gesichert.
- **Mikrofon:** PipeWire über `pactl list sources` (Pulse-Kompatibilität); Bluetooth-Quellen tragen `bluez` im Namen.
  `avoid-bluetooth-mic=true` (Default) wählt nie automatisch ein BT-Mikro, weil HFP die Wiedergabe auf 16 kHz Mono zwingt.
- **Was auf dem Factory PC nicht live geprüft wurde:** Es lief keine grafische Hyprland-Sitzung (nur SSH, `tty`) und kein
  Mikrofon ist angeschlossen (`pactl` zeigt nur `auto_null.monitor`). Hotkey, `wtype`-Einfügen und Mikrofon sind deshalb nur
  über Unit-Tests mit gemocktem Command-Runner geprüft. Das ist auch Repo-Regel: keine synthetischen Tasten in echte Apps
  im Test. Der echte Klick-Test gehört in Lucas Checkliste an einer Hyprland-Sitzung.
- **GPU (Radeon RX 5600/5700, Navi 10, gfx1010):** nicht nutzbar, ehrlich CPU-only.
  ONNX Runtime hat keinen Vulkan-EP; der ROCm-EP ist entfernt, MIGraphX braucht ROCm, und gfx1010 steht nicht auf
  ROCms Support-Liste. Auf dem PC sind weder ROCm noch der RADV-Vulkan-Treiber (`vulkan-radeon`) installiert
  (`/usr/share/vulkan/icd.d` fehlt, nur `mesa` + `vulkan-icd-loader`). Der einzige realistische GPU-Weg wäre der
  WebGPU-EP über Dawn/Vulkan (RADV nachinstallieren, eigener ORT-Build). Bei RTF < 0,1 auf der CPU lohnt das für Diktate nicht.

## Rust-Kern `tell-core-rs/`

Details, CLI-Vertrag und Testbefehle: `tell-core-rs/README.md`. Die Desktop-Oberfläche samt App-Server liegt für Windows
und Linux gemeinsam in `tell-desktop/`; `windows/` und `linux/` hängen nur ihre Plattform an. Das ausgelieferte Linux-`tell`
baut die Crate `linux/`.

- **Postprocessor-Port** (`postprocess`, `context`, `term_snapper`, `text_kit`, `learning`): Aliase → Füllwörter → Schleifen →
  Kontext → Snapping wie `LocalPostprocess.process`. Test gegen das eingefrorene Swift-Orakel
  `TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json`: **375/375** (snap 227, disambiguate 67, loops 63, full 6,
  learn 12), Schwelle 0 Abweichungen.
- **Glossar und Snippets** im exakten Tell-macOS-Format (`glossary.json`, `snippets.json` mit `format: tell-snippets`, `rev`,
  Löschmarkern, 0600, atomar per `rename`); Swift-geschriebene Fixtures werden byte-identisch zurückgeschrieben.
- **`SafeRecorder`**: PCM geht blockweise sofort in eine WAV mit nach jedem Block gültigem Kopf; Text liegt vor dem Einfügen
  auf Platte; Absturz, ASR-Fehler, leeres Ergebnis und Einfügefehler lassen Audio und Text wiederherstellbar (`tell recover`).
  12 Tests, darunter simulierter Absturz per `drop`/`mem::forget` mitten in der Aufnahme.
- **Plattform-Traits** `GlobalHotkey`, `TextInjector`, `MicSource`, `AsrEngine`: Linux `WtypeInjector` (wl-copy + wtype mit
  Zwischenablage-Guard), `XdotoolInjector`, Hyprland-Bindung + Trigger-Socket, `pactl`-Mikrofone mit Bluetooth-Erkennung;
  Windows `WH_KEYBOARD_LL` + `SendInput(KEYEVENTF_UNICODE)` unter `cfg(windows)`; `SherpaOnnxEngine` (Feature `sherpa`).
- **Agent-CLI `tell` (D-014)**: `status`, `doctor`, `config list|get|set` (u. a. `avoid-bluetooth-mic=true`, `pre-roll`,
  `auto-learn`, `hud-anchor`), `trigger list|set` (`primary|secondary|appshot`), `mic list|set`, `dictionary list|add|remove`,
  `snippet list|add|remove`, `postprocess`, `transcribe`, `recover`; alle mit `--json`, Exit-Codes 0/1/2.
- **Verifiziert:** `cargo test` 96/96 grün auf macOS (arm64) und auf dem Factory PC (x86-64 Linux, Rust 1.100 isoliert
  unter `~/tell-poc/rust`); `cargo check --all-targets` grün für `x86_64-pc-windows-gnu`, `aarch64-pc-windows-msvc`,
  `x86_64-unknown-linux-gnu`; `cargo build --release --features sherpa` auf Linux (statisch, 41 MB) und echte Transkription
  aller 10 Clips: Text identisch mit der Python-Messung (WER 5,67 %), 0 leere Ergebnisse.
- **Offen:** Wayland-Portal-Hotkey nur erkannt, nicht gebunden. X11-Griff und Mehrformat-Zwischenablage laufen gegen echte
  Server (Xvfb mit XTEST, sway headless; `linux/live-check.sh`), warmes Mikrofon und Windows-Vorab-Erkennung nur in Tests;
  nichts davon an echter Hardware mit Mikrofon. Auto-Lernen unter Linux ohne Feldbeobachtung (nur `tell correct`).

## Windows-11-Umsetzungsplan

**Ziel:** dieselbe `tell`-Kern-Binary wie Linux, dazu eine Tauri-v2-Oberfläche (Tray, Pille/HUD, Einstellungen). Kein
Python, kein Dienst, ein Prozess (wie Tell 5.1 auf dem Mac).

| Baustein | Windows-Umsetzung | Anmerkung |
|---|---|---|
| Architekturen | `x86_64-pc-windows-msvc` und `aarch64-pc-windows-msvc` (Snapdragon X) | zwei MSIX/NSIS-Pakete, ein Code-Stand |
| ASR | sherpa-onnx C-API (statisch) mit ONNX Runtime **CPU** als Standard, INT8, `num_threads` = physische Kerne (siehe oben) | ORT liefert Windows-x64- und ARM64-Builds |
| GPU optional | ONNX Runtime **DirectML-EP** (DX12, läuft auf AMD/Intel/NVIDIA/Qualcomm) für lange Aufnahmen und Meetings; Diktate bleiben auf CPU, weil DirectML-Session-Aufbau und Kopien bei 5-s-Clips mehr kosten als sie sparen. Qualcomm-NPU über QNN-EP erst nach Messung | Vor Einführung auf einem echten Windows-Gerät messen; DirectML ist im Wartungsmodus, WinML/ORT-EP-Katalog ist der Nachfolger |
| Hotkey | `SetWindowsHookExW(WH_KEYBOARD_LL)` in einem eigenen Thread mit Message-Loop; Drücken/Loslassen der Trigger-Taste (z. B. rechte Alt/AltGr wie ⌥ rechts), Hook-Callback < 1 ms, sonst entfernt Windows den Hook (`LowLevelHooksTimeout`). Fallback `RegisterHotKey` für Kombinationen | in `tell-core-rs/src/platform/windows.rs` |
| Einfügen | `SendInput` mit `KEYEVENTF_UNICODE` (Text direkt, kein Clipboard) für kurze Texte; für lange Texte Clipboard (`CF_UNICODETEXT`) + `Ctrl+V` mit Restore-Guard. UIPI: in Fenster mit höherer Integrität (Admin-Apps) kommt nichts an, dann Text in Zwischenablage + Hinweis | Text vorher gesichert (SafeRecorder) |
| Mikrofon | WASAPI (über `cpal`), Bluetooth-Erkennung über `PKEY_Device_EnumeratorName` = `BTHENUM`/`BTHHFENUM`; `avoid-bluetooth-mic` wie Mac/Linux | |
| Audio-Sicherheit | `SafeRecorder` unverändert: PCM in `%LOCALAPPDATA%\Tell\recordings`, Text vor dem Einfügen | gleiche Tests |
| Daten | `%APPDATA%\Tell\data\glossary.json`, `snippets.json` im Mac-Format, `tell`-CLI identisch (D-014) | Agenten sprechen überall dieselbe CLI |
| UI | Tauri v2 (WebView2, auf Windows 11 vorinstalliert): Tray, randlose Pille oben mittig (`hud-anchor`), Einstellungen; Kern als Rust-Crate im selben Prozess, nicht als Sidecar | Tauri-Updater für Updates |
| Signierung | **Azure Trusted Signing** (Artifact Signing, ca. 10 $/Monat, SmartScreen-Reputation über Microsoft-Zertifikat) bevorzugt; Alternative OV-Zertifikat auf HSM/Token (seit 2023 Pflicht). EV bringt seit 2024 keinen SmartScreen-Vorteil mehr | `signtool` bzw. `trusted-signing-cli` im Release-Workflow |
| Paket | NSIS-Installer aus Tauri (pro User, kein Admin), später MSIX für Store/Intune | |
| CI | `cargo check --target x86_64-pc-windows-gnu` lokal (geht ohne Windows-SDK); echter Build + Tests auf `windows-latest` und `windows-11-arm` GitHub-Runnern | CI-Konfiguration braucht Lucas Go |

**Reihenfolge:** (1) Kern-CLI auf Windows x64 bauen, `tell transcribe` + Postprocess-Parität grün; (2) Hook + SendInput
in Notepad/Edge/VS Code/Terminal von Luca prüfen lassen (Checkliste); (3) Tauri-Pille + Tray; (4) Signierung + Installer;
(5) ARM64 messen (Snapdragon X Elite: erwartet ähnlich Ryzen, NPU später).

**Risiken:** Antivirus/Defender stuft Low-Level-Hooks + `SendInput` ohne Signatur als verdächtig ein (darum Signierung vor
erstem Test bei Dritten); UIPI bei Admin-Fenstern; Mikrofon-Datenschutzschalter (`Einstellungen → Datenschutz → Mikrofon`)
muss Desktop-Apps erlauben, `tell doctor` prüft das.

## Windows-Testplatz (VM) – Ist-Stand und Empfehlung

| Ort | Geprüft (nur lesend, 29.11.) | Folge |
|---|---|---|
| Factory PC | `qemu-system-x86_64` installiert, CPU meldet `svm`, Kernel hat `kvm-amd.ko` (`CONFIG_KVM_AMD=m`), aber **`/dev/kvm` fehlt** und `kvm_amd` ist nicht geladen; Docker 29.7.2 (nur Linux-Container) | ohne KVM emuliert QEMU (TCG) x86 in Software, Windows 11 wäre unbenutzbar langsam. KVM bräuchte `modprobe kvm_amd` mit sudo und, falls SVM im BIOS aus ist, eine BIOS-Änderung: beides außerhalb der Factory-PC-Grenzen (Boot/BIOS gehören dem PC-Chat) |
| Mac Studio (M4 Max, 64 GB) | `kern.hv_support = 1`; kein UTM, Parallels, QEMU oder VMware installiert; interne SSD nur 16 GiB frei, `Developer NVMe` 64 GiB, `MacStudio Storage` 109 GiB | Windows 11 ARM64 braucht ~64 GB Platte und 8 GB RAM, passt nur auf eine externe Platte |

**Empfehlung:** Den schnellsten und wartungsärmsten echten Windows-11-Testplatz gibt eine **Windows-11-ARM64-VM auf dem Mac
Studio**, mit **Parallels Desktop** (von Microsoft für Windows 11 auf Apple Silicon freigegeben; Zwischenablage, Mikrofon,
Tastatur-Hooks und Snapshots laufen ohne Bastelei; kostenpflichtig) oder kostenlos mit **UTM** (QEMU mit HVF-Beschleunigung;
Apples `Virtualization.framework` selbst startet keine Windows-Gäste). Die VM-Platte gehört auf `MacStudio Storage`. Darin lassen
sich der ARM64-Build nativ und der x64-Build unter Prism-Emulation funktional testen (Hook, `SendInput`, Tauri/WebView2,
Signatur, Installer), aber nicht x64-Leistung messen. Echte x64-Zahlen und automatische Tests liefern GitHub-Runner
`windows-latest` und `windows-11-arm` (CI-Konfiguration braucht Lucas Go). Der Factory PC kommt nur in Frage, wenn Luca selbst
SVM/KVM freischaltet; dann wäre er der einzige x64-Rechner mit echter Radeon-GPU für einen DirectML-Test.

## Reproduzieren

```sh
# auf der Zielmaschine (venv mit sherpa-onnx==2.0.3 numpy); --chunk-s 30 = empfohlene Stücke
python bench/bench_sherpa.py --model-dir models/v3-fp32 --threads 6 --chunk-s 30 --wav-dir wav --out out/fp32_t6_chunk30.json
# schwache Hardware: 2 Kerne + 2 GB
systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0 taskset -c 0,1 python bench/bench_sherpa.py --model-dir models/v3-int8 --threads 2 --chunk-s 15 --wav-dir wav --out out/weak.json
# echte Rust-Binary je Clip (Wand-Zeit inkl. Laden, Kind-RSS)
TELL_HOME=… python bench/run_rust_tell.py tell-core-rs/target/release/tell wav out/rust.jsonl
# auf dem Mac (e24-venv, hat jiwer)
python3 crossplatform/bench/score_poc.py <out-dir> …
```

Die WAVs und Hypothesen bleiben außerhalb von git (`$REAL_DATA/../crossplatform-poc/`, Gesamttabelle aller Läufe dort in
`score_all.md`). Auf dem Factory PC und dem mamac wurden WAVs und Hypothesen nach dem Lauf gelöscht; dort liegen nur noch
Modelle, venv und (PC) die isolierte Rust-Toolchain unter `~/tell-poc/` (PC 5,2 GB, mamac 3,1 GB), keine Prozesse laufen.

## Reihenfolge rund um den Launch am 08.12.2026

**Bis 08.12.** Mac und iOS stabilisieren. Auf dem Mac lässt sich die Identität der
signierten Sparkle-Updates prüfen. Auf dem iPhone bleiben Apple Speech und die
bewährte Warm-Session im Einsatz, mit TellCore-Nachbearbeitung und verschlüsseltem
Wörterbuchabgleich in Build 5. Parakeet auf dem iPhone bekommt eine eigene Messung
nach dem Launch, in der Haupt-App und mit Peak-Speicher incl. Erstladephase.

**Linux nach dem Launch.** Auf dem Ryzen ist INT8 eine Speicheroption. Es senkt
den gemessenen Peak von 3360 auf 1813 MB (gleicher Python-Benchmark), spart bei
kurzen Clips 21 ms und kostet bei mittleren 149 ms. Die WER gegen Silver steigt
um 2,56 Prozentpunkte. FP32 mit sechs Threads bleibt die Vergleichsbasis. Zuerst
den Recognizer im Rust-Prozess vorwärmen, danach den Mac-Weg für Vor-Erkennung
bei Sprechpausen übertragen. Ein vorerkanntes Ergebnis nur übernehmen, wenn
Audioende, Glossar und Modell zur finalen Aufnahme passen. Als zweiten Kandidaten
einzeln Encoder-Quantisierung bzw. Parakeet Redux testen. Median und p90 ab Key-up,
Peak-RSS und WER jeweils auf demselben Clip-Satz messen. Ziel für den Rust-Pfad
sind unter 250 ms bei kurzen Clips, unter 800 ms bei mittleren und unter 2800 MB
Peak-RSS bei höchstens +0,3 Prozentpunkten WER. Das sind Abnahmeziele, keine Messwerte.

**Hyprland auf dem Factory PC.** `gtk4-layer-shell` ist installiert, am 30.11.
lief keine grafische Hyprland-Instanz. Die Pille als nicht fokussierbare Layer-Shell
oben mittig anlegen. Pegel und Aufnahmezustand kommen aus dem Rust-Prozess, der
bereits den Trigger-Socket und die Audioaufnahme besitzt. `bind`/`bindr` liefern
Drücken und Loslassen. In einer echten Sitzung mit Mikrofon den Weg Hotkey →
Pegel → Erkennung → Einfügen in ein normales Textfeld und in ein Terminal prüfen.
Bei Fokusverlust oder abgelehntem Paste muss der Text im Verlauf bleiben.

**Windows nach dem Launch.** Rust-Kern mit einer Tauri-v2-Shell für Tray, Settings
und Pille verbinden. Zuerst den x64-Build auf einem Windows-GitHub-Runner samt
synthetischem Transkript- und Paritätstest fahren. Installer mit Authenticode
signieren und im Runner mit `Get-AuthenticodeSignature` prüfen. Die separate
Tauri-Updater-Signatur und einen Upgrade-Test vom vorherigen Installer beim
Release-Gate ergänzen. Hook, Unicode-Einfügen und Zwischenablage-Wiederherstellung
an einem Windows-11-Desktop in normalen und erhöhten Fenstern prüfen. ARM64
folgt mit eigenen Messwerten für CPU-Provider und Modell.

**Android nach dem Launch.** Kotlin-`InputMethodService` mit Mikrofontaste und
`InputConnection.commitText`. Parakeet TDT v3 INT8 über sherpa-onnx/JNI in
einem pro App vorgewärmten Recognizer ausprobieren. Modell-Download mit
Prüfsumme, Offline-Diktat und Wiederherstellung zunächst mit synthetischem
PCM im AVD auf einem CI-Runner testen. Mikrofonfreigabe in der Begleit-App
einholen und Dienste entsprechend den Android-Regeln starten. Reale
Latenz, Peak-Speicher, Unterbrechung, Passwortfelder und Wechsel der
Eingabe-App auf zwei ARM64-Geräten prüfen.

Grundlagen: [Hyprland-Bindings](https://wiki.hypr.land/Configuring/Binds/),
[Tauri Windows Signing](https://v2.tauri.app/distribute/sign/windows/),
[Androids Mikrofon-Dienstregeln](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start),
[Parakeet TDT v3 INT8 für sherpa-onnx](https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8).
