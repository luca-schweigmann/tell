# Parakeet unter Linux messen

Der Test startet für jedes Vergleichspaar zwei getrennte Tell-Dienste. Jeder Dienst erhält einen
eigenen Datenordner. Die JSONL-Dateien enthalten die erkannten Texte. Verwende nur öffentliche
Testclips. Der Test braucht weder Mikrofon noch Desktop.

Starte die Befehle in Bash. Auf Core Linux war `voice-mlrun` nicht installiert. Der lokale
Ersatz für diesen Lauf sperrt weitere Modellläufe desselben Kontos, die diese Sperre verwenden.

```bash
if ! command -v voice-mlrun >/dev/null; then
    voice-mlrun() (
        umask 077
        exec flock --exclusive --close "${XDG_CACHE_HOME:-$HOME/.cache}/voice-mlrun.lock" "$@"
    )
fi
```

## Vergleich vorbereiten

Baue in beiden Checkouts dieselbe Release-Konfiguration. Der Ausgangsstand dieser Messung ist
`80e46ce1a5e897aeae0ea1a5d02ab8fd24b6544f`. Setze `BASE` auf dessen Checkout und starte im
neuen Checkout. Nutze das Modell aus dem [Linux-Loader](../linux/share/fetch-model.sh).

```bash
set -eu
out=$(mktemp -d)
for build in baseline candidate; do
	root=.
	if [ "$build" = baseline ]; then root=$BASE; fi
	cargo build --locked --release --features sherpa --manifest-path "$root/crossplatform/tell-core-rs/Cargo.toml"
	cp "$root/crossplatform/tell-core-rs/target/release/tell" "$out/$build"
done
sh crossplatform/linux/share/fetch-model.sh "$out"
model="$out/models/parakeet-tdt-0.6b-v3-int8"
```

Erzeuge mit eSpeak NG 1.52.0 die Testclips in Mono mit 16 kHz. Das Skript prüft zuerst den
SHA-256-Wert der deutschen Sprachprobe aus [fetch-model.ps1](../windows/packaging/fetch-model.ps1).
Die Folge enthält 3,55 s synthetische Sprache, 17,24 s gemischte Sprache, die öffentliche Probe
allein und 38,02 s über die Segmentgrenze hinweg.
Mit `--stress` kommen die erste Sekunde des Kurzclips und genau 20 Minuten der wiederholten langen Folge hinzu.

```bash
perf=crossplatform/scripts/sherpa-perf.py
rev=47ae16ffe8296c615b38407145d645adf5f9e8c0
curl -fL "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/$rev/test_wavs/de.wav" -o "$out/de.wav"
voice-mlrun python3 "$perf" fixtures --stress "$out/de.wav" "$out/clips"
```

## Transkripte, Peak und Leerlauf prüfen

Die [Referenz](sherpa-perf-reference.jsonl) enthält die SHA-256-Werte und die wörtlichen
Ergebnisse des Ausgangsstands für alle Clips bis 38 s, einschließlich Erkennungsfehlern.
Prüfe zuerst den Ausgangsstand gegen diese Datei. Vergleiche beide Builds danach in wechselnder Reihenfolge.
Ein leerer Text, eine veränderte Aufnahme oder eine Abweichung im Rohtext oder gespeicherten
Text bricht den Lauf mit Fehler ab.

```bash
voice-mlrun python3 "$perf" measure --model-dir "$model" --runs 1 --bin "$out/baseline" \
    --reference crossplatform/scripts/sherpa-perf-reference.jsonl \
	"$out/clips/"{short,medium,de,long}.wav > "$out/reference.jsonl"
voice-mlrun python3 "$perf" measure --model-dir "$model" --reference "$out/reference.jsonl" --runs 10 \
	--bin "$out/baseline" --bin "$out/candidate" "$out/clips/"{short,medium,de,long}.wav > "$out/pairs.jsonl"
voice-mlrun python3 "$perf" measure --model-dir "$model" --reference "$out/reference.jsonl" \
	--bin "$out/baseline" --bin "$out/candidate" --runs 1 --idle 365 \
	"$out/clips/"{short,medium}.wav > "$out/idle.jsonl"
voice-mlrun python3 "$perf" measure --model-dir "$model" --runs 1 --bin "$out/baseline" \
    "$out/clips/"{one,stress}.wav > "$out/stress-reference.jsonl"
voice-mlrun python3 "$perf" measure --model-dir "$model" --runs 1 --bin "$out/candidate" --idle 70 \
    --reference "$out/stress-reference.jsonl" "$out/clips/"{one,stress}.wav > "$out/stress.jsonl"
```

Vergleiche je Build die Mediane der zehn Durchgänge. `ready_ms` umfasst Start, Modellaufbau und
eine Sekunde Stille als Probe. `clips[].ms` misst den warmen `recover`-Aufruf einschließlich
WAV-Lesen und Textsicherung. `cpu_ms` summiert die CPU-Zeit aller Threads. `VmHWM` ist die
bisherige Prozessspitze. Für den Leerlauf addiere `VmRSS` und `VmSwap` im letzten Eintrag von
`idle`. Die Kernelwerte sind KiB. Teile durch 1024 für MiB. Die Zeit für den letzten Kurzclip
nach der Pause enthält den Wiederanlauf.

Die Mediane für Start und Clips berechnet Python ab Version 3.10 direkt aus der Messdatei.

```bash
python3 - "$out/pairs.jsonl" <<'PY'
import json, statistics, sys
with open(sys.argv[1]) as stream:
    rows = [json.loads(line) for line in stream]
for name in sorted({r["binary"] for r in rows}):
    runs = [r for r in rows if r["binary"] == name]
    assert [r["run"] for r in runs] == list(range(1, 11))
    def report(step, ms, peak):
        print(name, step, round(statistics.median(ms), 2), "ms",
              round(statistics.median(peak) / 1024, 2), "MiB")
    report("ready", [r["ready_ms"] for r in runs], [r["loaded"]["VmHWM"] for r in runs])
    for clips in zip(*(r["clips"] for r in runs), strict=True):
        report(clips[0]["clip"], [c["ms"] for c in clips], [c["VmHWM"] for c in clips])
PY
```

Für die Kontrolle auf zwei Kernen setze vor `python3` den Aufruf `taskset -c 0,1`.
Verwende fünf Paare mit `short.wav` und `medium.wav`. Tell wählt dann selbst zwei
Threads. Für den wiederholten Kaltstart lasse die Affinität unverändert und nutze
dieselben beiden Clips mit `--runs 5 --idle 70`.

Für den Anteil der nativen Erkennung ohne Dienst misst das folgende Beispiel getrennt direkt
nach Konstruktion, nach der Probe, nach jedem Clip und nach Freigabe des Erkenners. Für den
Gegenlauf genügt es, das [Messbeispiel](../tell-core-rs/examples/sherpa-rss.rs) auch im
Vergleichscheckout in den Beispielordner zu legen. Der Quellcode der Bibliothek bleibt unverändert.

```bash
voice-mlrun cargo run --locked --release --features sherpa --manifest-path crossplatform/tell-core-rs/Cargo.toml \
	--example sherpa-rss -- "$model" "$out/clips/"{short,medium}.wav
```

## Ergebnisse auf Core Linux am 19. Dezember 2026

Ausgangsstand `80e46ce`, gemessener Programmstand `12e50c3`. Debian, Linux 6.12,
AMD EPYC-Rome unter KVM, 16 logische CPUs, automatisch acht Threads, sherpa-onnx 2.0.3,
Parakeet V3 INT8 aus Revision `ed5d745623472f97cfc2e6c2916ee248798fc5a8`.
Alle vier Modellprüfsummen stimmten. Mehrere Prozesse teilten sich die VM. Die folgenden Werte sind die
Mediane je Build aus zehn vollständigen, abwechselnd gestarteten Paaren. Nach zwei
SIGTERM-Abbrüchen wurden die beiden unvollständigen Paare wiederholt. Alle abgeschlossenen
Paare zählen. In keiner Stichprobe lag der Prozess im Swap.

### Speicherspitzen und Erkennungszeiten

- Bei Dienstbereitschaft fiel die Spitze von 829,53 auf 825,84 MiB. Der Start bis dahin
  dauerte 6.857,47 → 7.472,53 ms. Ein schnellerer Start ist nicht belegt.
- Für 3,55 s Audio brauchte der warme Dienst 1.332,21 → 1.103,49 ms (7 von 10 schneller).
  Die CPU-Zeit fiel von 9.320 auf 2.070 ms. Die Spitze stieg von 872,94 auf 874,67 MiB.
- Für 17,24 s fielen die Latenz von 4.220,92 auf 3.742,97 ms (5 von 10 schneller)
  und die CPU-Zeit von 26.760 auf 9.490 ms. Die Spitze fiel von 1.055,68 auf 1.012,33 MiB.
- Bei 38,02 s sank die Spitze von 1.338,96 auf 1.099,24 MiB (−17,90 %), der Speicher
  direkt danach von 1.338,96 auf 900,66 MiB. Bei 17 und 38 s sank die Spitze
  in allen zehn Paaren. Der Dienst erkannte alle 80 Clips mit identischem Rohtext,
  gespeichertem Text und unveränderter Aufnahme.
- Bei zwei verfügbaren CPUs fiel die Latenz in fünf von fünf Paaren für beide Clips.
  Die Mediane lagen bei 1.389,89 → 1.008,77 ms und 4.717,41 → 4.130,75 ms.

Zehn weitere Paare ohne Dienst grenzen die Kosten des nativen Erkenners ein. Schon der
Aufbau erreichte 826,62 → 832,82 MiB und dauerte 5.569,96 → 5.329,35 ms. Der Mittelclip
erreichte 1.052,46 → 1.012,10 MiB. Auch nach `drop` blieben 661,33 → 654,64 MiB im Prozess.
Die reine Erkennung dauerte 1.007,08 → 808,96 ms und 3.454,11 → 3.123,82 ms.
Alle 40 Rohtexte stimmten.

### Leerlauf und Langdiktat

Nach dem Kurz- und Mittelclip sank der Verbrauch im Warmfenster von 1.062,47 auf
861,79 MiB. Nach 365 s Ruhe waren es 1.062,47 → 58,14 MiB (−94,53 %). Über 300 s
im entladenen Zustand stieg die gemessene CPU-Zeit um 0,00 s. Der Wiederanlauf
über `recover` enthält das Laden des Modells. Bei einer Aufnahme fordert bereits
der erste Audioblock das Modell im Hintergrund an.

Nach 70 s Pause in fünf weiteren Paaren sank der Median von 1.057,23 auf 69,35 MiB
(55,03 bis 77,28 MiB nach der Änderung). Alle fünf Dienste entluden und luden wieder.
Bei der Wiederherstellung aus einer Datei stieg die Latenz des ersten Kurzclips in
allen fünf Paaren, im Median von 2.351,93 auf 6.294,51 ms. Alle 30 Texte stimmten.

Im Einzellauf mit 1 s und 20 min sank der maximale `VmHWM` von 1.698,03 auf
1.338,32 MiB (−21,18 %, zusätzlich alle 5 s abgelesen). Direkt bei Abschluss meldete
der Kernel 1.698,00 → 1.337,17 MiB. Nach 70 s blieben 82,14 MiB. Alle 3.304 Wörter
des langen Rohtexts stimmten bytegenau überein, SHA-256
`67c698d8da9e0da7ebbef371af5930b34595d33bb06d3b7fc4009d62d60835a7`.

### Vier Versuche

1. CPU-Arena der ONNX Runtime abgeschaltet (`EnableCpuMemArena=0`). Der Peak bei 38 s sank in fünf von fünf Dienstpaaren
   und im Median von 1.340,66 auf 1.128,92 MiB.
2. Aktives Warten abgeschaltet (`session.intra_op.allow_spinning=0`). Die CPU-Zeit der beiden Standardclips
   sank im Dienst um 75,24 % und 60,54 %. Die Laufzeit des Mittelclips stieg dabei um 5,66 %.
3. `session.dynamic_block_base=4` verworfen. Der Mittelclip wurde 9,99 % schneller,
   der Kurzclip 12,06 % langsamer. Der Peak bei 38 s stieg um 2,66 %.
4. Parakeet nach 60 s Ruhe entladen und unter Linux mit glibc freie Seiten zurückgegeben.
   Bei absichtlich fehlendem Modell blieb die Aufnahme erhalten. Derselbe Dienst
   lieferte nach Wiederherstellung des Modells den identischen Text.

Fünf erfolgreiche Läufe mit warmem Build-Cache je Stand ergaben für die Core-Tests
41,684 → 33,614 s, Windows-Tests 33,707 → 31,708 s und UI-Tests 12,395 → 11,504 s.
Im Ausgangsstand scheiterten sechs weitere Core-Läufe in zwei zeitabhängigen
Linux-Aufnahmetests. Die fünf abschließenden Vergleichsläufe bestanden vollständig.
Die Paritätsprüfung bestand in jeder Runde alle 375 Fälle.

Die Gleichheit gilt für dieses deutsche Testset einschließlich der ursprünglichen
Erkennungsfehler. Private Diktate, reale Mikrofon- und Einfügelatenz sowie die
Windows-Laufzeit wurden nicht gemessen. Windows wurde unter Linux getestet
und für `x86_64-pc-windows-gnu` mit Sherpa allein und mit beiden Engines geprüft.
