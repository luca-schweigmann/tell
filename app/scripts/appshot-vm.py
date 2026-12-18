"""App-Shot-Abnahme in der Wegwerf-VM des Apple-Labs, ohne Netz und ohne den Studio-Desktop.
Aufruf: python3 scripts/appshot-vm.py <Stage.app> <ausgabe-ordner>   (Exit 75: VM belegt, später noch einmal)
Bedient „1 Bild“ mit echten Klicks und Tasten, lässt „6 Bilder“ ablaufen und legt alle Gastbilder als Video ab."""
import fcntl, json, shutil, subprocess as sp, sys, time, uuid
from pathlib import Path

sys.path.insert(0, str(Path.home() / ".local/share/apple-lab"))
import mac_ui as lab

app, out = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
job_id = str(uuid.uuid4()).upper()
job = lab.JOBS / job_id
job.mkdir(parents=True, mode=0o700)
marker = (job / ".mac-ui").open("x")
fcntl.flock(marker, fcntl.LOCK_EX)
marker.write(job_id); marker.flush()


class Film(lab.Guest):
    """Merkt sich jedes Gastbild mit Uhrzeit"""
    shots, to = [], None

    def send(self, line):
        r = super().send(line)
        if line == "frame" and self.to:
            f = self.to / f"{len(self.shots):05d}.png"
            shutil.copyfile(self.job / "frame.png", f)
            self.shots.append((time.monotonic(), f, r))
        return r

    def record(self, name):
        self.to, self.shots = out / name, []
        self.to.mkdir(parents=True, exist_ok=True)

    def cut(self):
        listing = "".join(
            f"file '{f}'\nduration {(self.shots[i + 1][0] if i + 1 < len(self.shots) else t + 3) - t:.3f}\n"
            for i, (t, f, _) in enumerate(self.shots))
        (self.to / "list.txt").write_text(listing)
        sp.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", self.to / "list.txt",
                "-vf", "fps=15,format=yuv420p", "-movflags", "+faststart", out / f"{self.to.name}.mp4"], check=True)
        print(self.to.name, len(self.shots), "Bilder", flush=True)
        self.to = None

    def see(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            words = self.send("frame")
        return words

    def tap(self, x, y):
        lab.Guest.send(self, f"click {x} {y} 1")


g = Film(job, out, 60)
try:
    payload = job / "payload"; payload.mkdir()
    sp.run(["/usr/bin/ditto", "--noextattr", "--norsrc", app, payload / "UnderTest.app"], check=True)
    sp.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", payload / "UnderTest.app"], check=True)
    sp.run(["/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", payload, "-format", "UDRW", "-fs", "HFS+", "-volname", "LabTest", job / "Test.dmg"], check=True)
    (job / "Test.dmg").rename(job / "Test.img")
    g.titles = {"tell stage", "undertest"}
    try:
        g.start(int(sys.argv[3]) if len(sys.argv) > 3 else 60)
    except lab.Failure as e:
        print(e); sys.exit(75 if "unavailable" in str(e) else 1)
    find = lambda t: g.label(t, require_app=False)
    out.mkdir(parents=True, exist_ok=True)

    g.record("ein-bild")
    b = find("1 Bild"); g.see(1.5)
    coupon = find("Gutschein SOMMER ungültig")
    pay = find("Jetzt bezahlen")
    g.tap(b["x"], b["y"]); g.see(2)
    g.tap(coupon["x"], coupon["y"]); g.see(1.2)
    g.tap(pay["x"], pay["y"]); g.see(3)
    lab.Guest.send(g, "key 36"); g.see(7)
    g.cut()

    g.record("sechs-bilder")
    b = find("6 Bilder"); g.tap(b["x"], b["y"])
    g.wait(lambda ws: any(w["text"].startswith("Fertig") for w in ws), "6 Bilder nicht fertig", 180)
    g.see(3)
    g.cut()
finally:
    try:
        if (job / "frame.png").exists(): out.mkdir(parents=True, exist_ok=True); shutil.copyfile(job / "frame.png", out / "zuletzt.png")
        g.close()
    finally:
        marker.close()
        if g.proc is None or g.proc.poll() is not None: shutil.rmtree(job)
