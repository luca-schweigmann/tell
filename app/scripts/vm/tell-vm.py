#!/usr/bin/env python3
"""Tell in einem frischen, netzlosen macOS-Gast bedienen (Apple Lab, `apple-lab guide`).

  scripts/vm/tell-vm.py dock  [--out ordner]   Dock und Fokus: auf, zu, minimiert, Dock-Klick, Diktat währenddessen
  scripts/vm/tell-vm.py wege  [--out ordner]   Korrigieren, Snippet sichern/löschen/zurückholen, Fenster schließen, Beenden
  scripts/vm/tell-vm.py shell [--out ordner]   Befehle aus <out>/cmd Zeile für Zeile (frame, click x y n, key …, stop)

Baut den Debug-Stand als eigene Testhülle (app.usetell.Tell.test, ad hoc signiert) und startet sie nur im Gast. Der
Standardplan von `apple-test` verlangt, dass die App immer vorne ist. Hier ist genau das Gegenteil zu prüfen, deshalb
derselbe Gast und dieselben Sperren, aber ein eigener Ablauf. Auf dem Mac, der das startet, öffnet sich nichts.
"""
import argparse, plistlib, re, shutil, subprocess as sp, sys, time
from pathlib import Path

APP = Path(__file__).resolve().parents[2]
LAB = Path.home() / ".local/share/apple-lab"
sys.path.insert(0, str(LAB))
import mac_ui  # noqa: E402


def build(dd):
    # Dieselbe SDK-Kennung wie das App-Paket, sonst startet die VM mit dem alten Fensterstil.
    sp.run([APP / "scripts/build-mac.sh"], cwd=APP, check=True, stdout=sp.DEVNULL)
    binaries = Path(sp.run(["swift", "build", "--show-bin-path"], cwd=APP, check=True, capture_output=True, text=True).stdout.strip())
    app = dd / "Build/Products/Debug/Tell.app"
    shutil.rmtree(dd, ignore_errors=True)
    for d in ("MacOS", "Resources", "Frameworks"):
        (app / "Contents" / d).mkdir(parents=True)
    exe = app / "Contents/MacOS/Tell"
    shutil.copy2(binaries / "SuperWispr", exe)
    sp.run(["strip", "-S", exe], check=True, stderr=sp.DEVNULL)
    sp.run(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", exe], check=True, stderr=sp.DEVNULL)
    sp.run(["ditto", "--arch", "arm64", binaries / "Sparkle.framework", app / "Contents/Frameworks/Sparkle.framework"], check=True)
    sp.run(["ditto", binaries / "SuperWispr_CohereMetal.bundle", app / "Contents/Resources/SuperWispr_CohereMetal.bundle"], check=True)
    for r in ("AppIcon.icns", "Assets.car"):
        shutil.copy2(APP / "Resources" / r, app / "Contents/Resources" / r)
    # Info.plist aus build-app.sh, damit Hülle und Auslieferung sich nicht auseinanderleben
    plist = re.search(r"<<'PLIST'\n(.*?)\nPLIST", (APP / "build-app.sh").read_text(), re.S).group(1)
    meta = plistlib.loads(plist.encode())
    meta |= {"CFBundleIdentifier": "app.usetell.Tell.test", "CFBundleName": "Tell", "CFBundleDisplayName": "Tell",
             "CFBundleSupportedPlatforms": ["MacOSX"], "LSEnvironment": {"TELL_VM_STAGE": "1"}}
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(meta))
    sp.run(["bash", "-c", 'source "$1" && sign_inside_out "$2" - --timestamp=none', "_", APP / "scripts/sign-inside-out.sh", app],
           check=True, stderr=sp.DEVNULL)


class Tell(mac_ui.Guest):
    scenario, out, count, started = "dock", None, 0, False
    # Knöpfe der Prüfleiste (VMStage): fest, weil die Texterkennung benachbarte Wörter zusammenzieht
    BAR = {"Notiz": 602, "Sprechen": 657, "Aufmachen": 727, "Zumachen": 801, "Flattern": 864}

    def look(self, name=None):
        """Bild holen, sichern und die Leiste lesen"""
        words = self.send("frame")
        Tell.count += 1
        shutil.copyfile(self.job / "frame.png", self.out / f"{Tell.count:03d}.png")
        if name:
            shutil.copyfile(self.job / "frame.png", self.out / f"{name}.png")
        bar = next((w["text"] for w in words if re.search(r"Vorn .*Dock", w["text"])), "")
        m = re.search(r"Vorn (.+?) .?.?\s?Dock (ja|nein).*?Wechsel (\w+).*?Aktiv (\w+).*?Diktat (ja|nein)", bar)
        number = lambda s: int(s.replace("O", "0").replace("o", "0").replace("l", "1").replace("I", "1")) if s.strip("0123456789OolI") == "" else -1
        state = dict(front=m[1].strip(" |"), dock=m[2] == "ja", switches=number(m[3]), activations=number(m[4]), dictating=m[5] == "ja") if m else {}
        return words, state

    def launch(self):
        self.wait(self.finder, "Finder nicht vorne", 30)
        self.label("LabTest", lambda w: 230 < w["x"] < 490 and 45 < w["y"] < 100, timeout=30, require_app=False)
        # Ein ausgelasteter Gast nimmt den Doppelklick manchmal als zwei einzelne: dann ist das Symbol nur markiert
        for attempt in range(3):
            self.click(310, 137, 2)
            try:
                return self.until(lambda w, s: s, "Tell läuft", 25)
            except mac_ui.Failure:
                print(f"Doppelklick {attempt + 1} ohne Wirkung", flush=True)
        raise mac_ui.Failure("Tell startet nicht")

    def until(self, test, reason, seconds=15, name=None):
        end = time.monotonic() + seconds
        while True:
            words, state = self.look(name)
            if test(words, state):
                print("OK    ", reason if name is None else name, state, flush=True)
                return words, state
            if time.monotonic() > end:
                raise mac_ui.Failure(f"{reason or name}: {state}")
            time.sleep(0.2)

    def press(self, text, area=lambda w: True):
        words, _ = self.look()
        want = mac_ui.norm(text)
        near = [w for w in words if area(w)]
        # Menüeinträge haben ein Symbol davor, das die Texterkennung manchmal als Zeichen mitliest
        hits = [w for w in near if mac_ui.norm(w["text"]) == want] or [w for w in near if mac_ui.norm(w["text"]).endswith(" " + want)]
        if not hits:
            raise mac_ui.Failure(f"„{text}“ ist nicht zu sehen")
        self.click(hits[0]["x"], hits[0]["y"])

    def stage(self, button):
        self.click(self.BAR[button], 70)

    def perform(self, plan):
        Tell.started = True
        getattr(self, self.scenario)()

    def dock_icon(self):
        """Mitte des Tell-Symbols im Dock: rotes Feld mit schwarzem Apfel. None = nicht im Dock"""
        raw = sp.run(["ffmpeg", "-v", "error", "-i", self.job / "frame.png", "-vf", "scale=960:600,crop=960:34:0:553", "-f", "rawvideo",
                      "-pix_fmt", "rgb24", "-"], check=True, capture_output=True).stdout
        red, black = [0] * 960, [0] * 960
        for i in range(0, len(raw), 3):
            r, g, b = raw[i:i + 3]
            x = i // 3 % 960
            red[x] += r > 170 and g < 80 and b < 60
            black[x] += r < 45 and g < 45 and b < 45
        best = max(range(16, 944), key=lambda x: min(sum(red[x - 16:x + 16]), 2 * sum(black[x - 16:x + 16])))
        hits = range(best - 16, best + 16)
        if min(sum(red[x] for x in hits), 2 * sum(black[x] for x in hits)) < 150:
            return None
        columns = [x for x in range(best - 24, best + 24) if 0 <= x < 960 and red[x] > 6]
        return (min(columns) + max(columns)) // 2, 570

    def click_dock(self):
        self.look()
        icon = self.dock_icon()
        if not icon:
            raise mac_ui.Failure("Tell steht nicht im Dock")
        self.click(*icon)

    def type(self, text):
        self.send("key " + " ".join(str(mac_ui.CHARS[c]) for c in text))

    def menu(self, entry):
        """Symbol oben in der Menüleiste, dann ein Eintrag"""
        self.click(734, 14)
        time.sleep(0.5)
        self.press(entry, lambda w: w["x"] > 650 and w["y"] > 30)

    def dock(self):
        YELLOW = (142, 53)
        sees = lambda text: lambda words: any(text in mac_ui.norm(w["text"]) for w in words)
        window, note = sees("verlauf"), sees("notiz txt")
        in_dock = lambda: self.dock_icon() is not None

        self.until(lambda w, s: s.get("front") == "Tell" and s["dock"] and in_dock(), "", 20, "start-fenster-vorn")
        self.click(230, 41)
        self.until(lambda w, s: s.get("front") == "Finder" and not s["dock"] and not in_dock(), "", 10, "letztes-fenster-zu")
        self.menu("Tell öffnen ...")
        self.until(lambda w, s: s.get("front") == "Tell" and s["dock"] and window(w) and in_dock(), "", 10, "geoeffnet")
        # Die Menüleiste muss sofort reagieren, nicht erst nach einem App-Wechsel
        self.click(61, 14)
        self.until(lambda w, s: sees("tell ausblenden")(w), "", 8, "menueleiste-reagiert")
        self.press("Tell ausblenden")
        self.until(lambda w, s: s.get("front") == "Finder" and s["dock"] and not window(w) and in_dock(), "", 10, "ausgeblendet-bleibt-im-dock")
        self.click_dock()
        self.until(lambda w, s: s.get("front") == "Tell" and window(w), "", 10, "dock-klick-holt-ausgeblendetes")
        self.click(*YELLOW)
        self.until(lambda w, s: s.get("dock") and not window(w) and in_dock(), "", 10, "minimiert-bleibt-im-dock")
        time.sleep(1)
        self.click_dock()
        self.until(lambda w, s: s.get("front") == "Tell" and window(w), "", 10, "dock-klick-holt-minimiertes")
        _, before = self.look()
        self.stage("Flattern")
        time.sleep(1.5)
        self.until(lambda w, s: s.get("front") == "Tell" and window(w) and s["switches"] == before["switches"], "", 8, "schnell-auf-und-zu-ohne-flackern")

        # Diktat in eine andere App, währenddessen geht das Tell-Fenster zu und wieder auf
        self.stage("Notiz")
        self.until(lambda w, s: s.get("front") == "TextEdit" and note(w), "", 30, "andere-app-vorn")
        self.stage("Sprechen")
        _, before = self.until(lambda w, s: s.get("dictating") and s["front"] == "TextEdit", "", 8, "diktat-laeuft")
        quiet = lambda s: s.get("front") == "TextEdit" and s["activations"] == before["activations"]
        self.stage("Zumachen")
        self.type("eins ")
        self.until(lambda w, s: quiet(s) and not s["dock"] and not in_dock(), "", 12, "diktat-fenster-geht-zu")
        self.type("zwei ")
        self.stage("Aufmachen")
        self.until(lambda w, s: quiet(s) and s["dock"] and window(w), "", 12, "diktat-fenster-geht-auf")
        self.type("drei ")
        self.stage("Zumachen")
        self.until(lambda w, s: quiet(s) and not s["dock"] and sees("eins zwei drei")(w), "", 12, "diktat-cursor-blieb-in-textedit")
        self.stage("Sprechen")

        self.menu("Einstellungen ...")
        self.until(lambda w, s: s.get("front") == "Tell" and s["dock"] and sees("beim anmelden starten")(w), "", 10, "einstellungen-im-dock")
        sp.run(["ffmpeg", "-v", "error", "-y", "-framerate", "3", "-i", self.out / "%03d.png", "-vf", "scale=1280:-2", "-pix_fmt", "yuv420p",
                self.out / "dock.mp4"], check=False)

    def wege(self):
        MORE, ROW_X = (844, 53), 830
        sees = lambda text: lambda w, s: any(text in mac_ui.norm(x["text"]) for x in w)
        self.until(lambda w, s: s.get("front") == "Tell", "", 20, "erster-start")
        self.click(230, 41)   # Einrichtung zu
        self.menu("Tell öffnen ...")
        words, _ = self.until(lambda w, s: sees("kurze nachricht")(w, s) and sees("heute")(w, s)
                              and sees("meetings")(w, s) and sees("einstellungen")(w, s), "", 10, "verlauf")
        self.click(700, 50)   # Prüfleiste klein, sie verdeckt „…“

        # Korrigieren: Tippen ergänzt am Ende, ersetzt nie das ganze Diktat
        # Erst die Zeile anfahren, damit der Stift statt der Uhrzeit erscheint.
        first = next(w for w in words if "kurze nachricht" in mac_ui.norm(w["text"]))
        self.click(500, first["y"])
        self.click(804, first["y"])
        self.until(sees("ubernehmen"), "", 8, "korrigieren-offen")
        time.sleep(0.5)
        self.type(" neu")
        self.send("key 36")
        self.until(lambda w, s: sees("oben steht eine kurze nachricht neu")(w, s) and not sees("ubernehmen")(w, s), "", 8, "korrigieren-ergaenzt")

        # Ein gelöschtes Snippet kommt aus der eigenen Sicherung zurück
        self.click(165, 182)
        self.until(sees("snippets"), "", 8, "woerter")
        self.click(776, 53)
        self.until(sees("meine adresse"), "", 8, "snippet-da")
        self.click(*MORE)
        self.press("Exportieren ...")
        self.until(sees("sichern unter"), "", 10, "export-fragt")
        time.sleep(1)   # Blatt fährt noch herein
        self.press("Sichern")
        self.until(sees("snippets liegen daneben"), "", 10, "export-nennt-beide-dateien")
        words, _ = self.look()
        row = next(w for w in words if mac_ui.norm(w["text"]) == "meine adresse")
        self.click(500, row["y"] + 6)
        self.click(ROW_X, row["y"] + 6)
        self.until(sees("noch keine snippets"), "", 8, "snippet-geloescht")
        self.click(*MORE)
        self.press("Importieren ...")
        self.until(sees("worterbuch snippets"), "", 12, "import-fragt")
        words, _ = self.look()
        file = next(w for w in words if "worterbuch snippets" in mac_ui.norm(w["text"]))
        self.click(file["x"], file["y"])
        time.sleep(1)
        self.press("Importieren", lambda w: w["y"] > 400)
        self.until(sees("meine adresse"), "", 10, "snippet-zurueck")

        # Fenster schließen lässt Tell laufen, Beenden beendet es
        self.click(952, 37)
        self.click(61, 14)
        self.press("Fenster schließen")
        self.until(lambda w, s: s.get("front") == "Finder" and not s["dock"], "", 10, "fenster-zu-tell-laeuft")
        self.menu("Tell beenden")
        self.until(lambda w, s: not s and not sees("vorn")(w, s), "", 10, "beendet")

    def shell(self):
        cmd, log = self.out / "cmd", self.out / "log"
        cmd.write_text("")
        seen = 0
        while True:
            lines = cmd.read_text().splitlines()
            for line in lines[seen:]:
                seen += 1
                if line == "stop":
                    return
                try:
                    if line.startswith("frame"):
                        words, state = self.look((line.split() + [None])[1])
                        result = f"{Tell.count:03d} {state} " + " · ".join(f"{w['text']}@{w['x']},{w['y']}" for w in words)
                    elif line == "dock":
                        self.dock(); result = "ok"
                    elif line.startswith("press "):
                        self.press(line[6:]); result = "ok"
                    else:
                        self.send(line); result = "ok"
                except Exception as e:
                    result = f"FEHLER {e}"
                with log.open("a") as f:
                    f.write(f"[{seen}] {line} -> {result}\n")
            if len(lines) == seen:
                time.sleep(0.3)
                if time.monotonic() - getattr(self, "alive", 0) > 60:
                    self.alive = time.monotonic()
                    self.send("frame")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("scenario", choices=["dock", "wege", "shell"])
    p.add_argument("--out", type=Path, default=APP / ".build/vm/bilder")
    p.add_argument("--wait", type=int, default=1800, help="Sekunden, bis der Gast frei ist")
    a = p.parse_args()
    if a.out.resolve().is_relative_to(APP / ".build/vm"):
        shutil.rmtree(a.out, ignore_errors=True)
    a.out.mkdir(parents=True, exist_ok=True)
    dd = APP / ".build/vm/dd"
    build(dd)
    Tell.scenario, Tell.out = a.scenario, a.out
    mac_ui.Guest = Tell
    # Auf einem ausgelasteten Studio kommt der Gast manchmal nicht bis zum Schreibtisch. Nur das wird wiederholt, nie ein Befund.
    for attempt in range(3):
        try:
            return mac_ui.run(dd, None, a.wait, lambda: None)
        except (mac_ui.Failure, OSError, sp.SubprocessError) as e:
            if Tell.started or attempt == 2:
                sys.exit(f"VM: {e}")
            print(f"Gast startet nicht ({e}), neuer Versuch", flush=True)
            time.sleep(60)


if __name__ == "__main__":
    main()
