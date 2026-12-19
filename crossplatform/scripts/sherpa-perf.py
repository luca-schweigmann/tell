#!/usr/bin/env python3
"""Miss Tell unter Linux ohne Mikrofon, Zwischenablage oder Benutzerverlauf.

Die JSONL-Ausgabe enthält die erkannten Texte. Nur öffentliche Testclips verwenden.
"""
import argparse
import array
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import wave


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def resample(path):
    with wave.open(str(path)) as wav:
        rate = wav.getframerate()
        samples = array.array("h", wav.readframes(wav.getnframes()))
    out = array.array("h")
    for i in range(len(samples) * 16_000 // rate):
        pos = i * rate / 16_000
        j = min(int(pos), len(samples) - 2)
        out.append(int(samples[j] + (samples[j + 1] - samples[j]) * (pos % 1)))
    return out


def speak(text):
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "tts.wav"
        subprocess.run(["espeak-ng", "-v", "de", "-s", "150", "-w", wav, text], check=True)
        return resample(wav)


def fixtures(source, dest, stress):
    if digest(source) != "36d3c4845b9808a1656a2a2e92d884590e2db94389e6fe559643291ae0cd3710":
        raise ValueError("Erwartet wird das gepinnte test_wavs/de.wav aus fetch-model.ps1")
    de = resample(source)
    short = speak("Der nächste Zug nach Hamburg fährt um acht Uhr ab.")
    medium = speak(
        "Guten Morgen zusammen. Der erste Zug nach Hamburg fährt heute um acht Uhr vom Bahnhof ab. "
        "Bitte pack die gelbe Jacke und den Schlüssel ein. Am Abend treffen wir uns dann wieder "
        "vor der kleinen Bäckerei am Marktplatz."
    ) + de
    dest.mkdir()
    long_clip = medium + short + medium
    clips = [("short", short), ("medium", medium), ("de", de), ("long", long_clip)]
    if stress:
        clips.append(("one", short[:16_000]))
    for name, samples in clips:
        path = dest / f"{name}.wav"
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, 16_000, 0, "NONE", ""))
            wav.writeframes(samples.tobytes())
        print(name, len(samples) / 16_000, digest(path))
    if stress:
        path = dest / "stress.wav"
        remaining = 1200 * 16_000
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, 16_000, remaining, "NONE", ""))
            while remaining:
                block = long_clip[:remaining]
                wav.writeframesraw(block.tobytes())
                remaining -= len(block)
        print("stress", 1200, digest(path))


def memory(pid):
    fields = {}
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        key, _, value = line.partition(":")
        if key in ("VmRSS", "VmHWM", "VmSwap", "Threads"):
            fields[key] = int(value.split()[0])
    return fields


def cpu_seconds(pid):
    stat = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return (int(stat[11]) + int(stat[12])) / os.sysconf("SC_CLK_TCK")


def request(path, cmd, timeout=180):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(timeout)
        sock.connect(str(path))
        sock.sendall((json.dumps({"cmd": cmd}) + "\n").encode())
        with sock.makefile() as stream:
            for line in stream:
                reply = json.loads(line)
                if not reply["ok"]:
                    raise RuntimeError(reply)
                if cmd != "watch" or reply["model"] != "loading":
                    return reply
    raise RuntimeError(f"Keine Antwort auf {cmd}")


def recover(sock, rec, pid, clip, index, expected):
    name = f"rec-{index:04}"
    shutil.copyfile(clip, rec / f"{name}.wav")
    with wave.open(str(clip)) as wav:
        seconds = wav.getnframes() / wav.getframerate()
    cpu = cpu_seconds(pid)
    start = time.monotonic()
    reply = request(sock, "recover", timeout=180 + 2 * seconds)
    ms = (time.monotonic() - start) * 1000
    cpu_ms = (cpu_seconds(pid) - cpu) * 1000
    if reply["count"] != 1 or reply["transcribed"] != 1 or reply["sessions"][0]["id"] != name:
        raise RuntimeError(reply)
    raw = (rec / f"{name}.raw.txt").read_bytes()
    text = (rec / f"{name}.txt").read_bytes()
    if not raw.strip() or not text.strip() or text.decode() != reply["sessions"][0]["text"]:
        raise RuntimeError(f"Unvollständige Wiederherstellung von {clip.name}")
    sha = digest(clip)
    if digest(rec / f"{name}.done.wav") != sha:
        raise RuntimeError(f"Gesicherte Aufnahme weicht ab für {clip.name}")
    if expected.setdefault(sha, (raw, text)) != (raw, text):
        raise RuntimeError(f"Transkript weicht ab für {clip.name}")
    return dict(clip=clip.name, sha256=sha, seconds=seconds, ms=round(ms, 3), cpu_ms=round(cpu_ms, 3),
                raw=raw.decode(), text=text.decode(), **memory(pid))


def measure(binary, home, args, expected):
    rec = home / "data" / "recordings"
    rec.mkdir(parents=True)
    config = {"model-dir": str(args.model_dir.resolve()), "num-threads": args.threads, "style": "raw", "pre-roll": 0}
    (home / "config.json").write_text(json.dumps(config))
    env = dict(os.environ, HOME=str(home), TELL_HOME=str(home), XDG_RUNTIME_DIR="", PATH=str(home),
               DISPLAY="", WAYLAND_DISPLAY="", XDG_SESSION_TYPE="")
    sock = home / "tell.sock"
    start = time.monotonic()
    process = subprocess.Popen([binary.resolve(), "daemon"], env=env, stdout=subprocess.DEVNULL)
    pid = process.pid
    try:
        while not sock.exists():
            if process.poll() is not None or time.monotonic() - start > 20:
                raise RuntimeError("Daemon startet nicht")
            time.sleep(.005)
        state = request(sock, "watch")
        if state["model"] != "ready" or state["pid"] != pid:
            raise RuntimeError(state)
        result = dict(binary=binary.name, ready_ms=round((time.monotonic() - start) * 1000, 3),
                      loaded=memory(pid), clips=[], idle=[])
        for i, clip in enumerate(args.clips):
            result["clips"].append(recover(sock, rec, pid, clip, i, expected))
        if args.idle:
            last = time.monotonic()
            for second in [*range(0, args.idle, 15), args.idle]:
                time.sleep(max(0, last + second - time.monotonic()))
                result["idle"].append(dict(s=second, cpu_s=cpu_seconds(pid), **memory(pid)))
            status = request(sock, "status")
            result["idle_model"] = status["model"]
            result["idle_loaded"] = status.get("model_loaded", status["model"] == "ready")
            result["clips"].append(recover(sock, rec, pid, args.clips[0], len(args.clips), expected))
            result["reloaded"] = request(sock, "status").get("model_loaded")
        return result
    finally:
        process.terminate()
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser("fixtures", help="Deutsche Testclips mit eSpeak NG erzeugen")
    prepare.add_argument("de_wav", type=Path)
    prepare.add_argument("destination", type=Path)
    prepare.add_argument("--stress", action="store_true", help="Zusätzlich Diktate mit 1 s und 20 min erzeugen")
    run = commands.add_parser("measure", help="Release-Binärdateien in wechselnder Reihenfolge messen")
    run.add_argument("--bin", type=Path, action="append", required=True)
    run.add_argument("--model-dir", type=Path, required=True)
    run.add_argument("--reference", type=Path, help="Referenztexte aus der ersten JSONL-Zeile")
    run.add_argument("--threads", type=int, default=0)
    run.add_argument("--runs", type=int, default=5)
    run.add_argument("--idle", type=int, default=0, help="Sekunden bis zum erneuten Kurzclip")
    run.add_argument("clips", nargs="+", type=Path)
    args = parser.parse_args()
    if args.command == "fixtures":
        return fixtures(args.de_wav, args.destination, args.stress)
    if args.runs < 1 or args.idle < 0 or not 0 <= args.threads <= 64:
        parser.error("Erwartet werden runs ≥ 1, idle ≥ 0 und 0 bis 64 Threads")
    if len({b.name for b in args.bin}) != len(args.bin):
        parser.error("Die Binärdateien brauchen verschiedene Dateinamen")
    expected = {}
    if args.reference:
        with args.reference.open() as f:
            for clip in json.loads(f.readline())["clips"]:
                expected[clip["sha256"]] = (clip["raw"].encode(), clip["text"].encode())
        for path in args.clips:
            if digest(path) not in expected:
                parser.error(f"Fehlende Referenz für {path.name}")
    for index in range(args.runs):
        for binary in args.bin if index % 2 == 0 else reversed(args.bin):
            with tempfile.TemporaryDirectory() as home:
                r = measure(binary, Path(home), args, expected)
                row = {**r, "run": index + 1, "done": len(r["clips"]), "errors": 0}
                print(json.dumps(row, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
