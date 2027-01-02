#!/usr/bin/env node
/* Geräte-Sync unter Linux im echten Browser: gebautes `tell ui`, echter `dbus-daemon`, echter GNOME Keyring, echtes `curl` mit
   TLS, ein zweites Tell als anderes Gerät. In Desktop- und Mobilgröße, je mit frischem Ordner. Es gibt genau einen Ersatz:
   das Relay läuft auf 127.0.0.1 (`linux/tests/support/relay.py`). Das echte wird nie angesprochen.

     node crossplatform/scripts/e2e-linux-sync.mjs --linux-bin <tell> [--keyring <gnome-keyring-daemon>] [--shots <Ordner>]

   Braucht Chrome, dbus-daemon, busctl, gnome-keyring, python3, openssl und curl. Die Sitzung des Nutzers bleibt unberührt:
   eigener Bus, eigener Ordner, eigenes Passwort. */
import { spawn, execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const arg = (name, fallback) => process.argv.includes(name) ? process.argv[process.argv.indexOf(name) + 1] : fallback;
const BIN = arg("--linux-bin"), KEYRING = arg("--keyring", "gnome-keyring-daemon"), SHOTS = arg("--shots");
if (!BIN) { console.error("Aufruf: --linux-bin <tell> [--keyring <gnome-keyring-daemon>] [--shots <Ordner>]"); process.exit(2); }
const CHROME = process.env.CHROME_BIN || "/usr/bin/google-chrome";
const RELAY = join(dirname(fileURLToPath(import.meta.url)), "../linux/tests/support/relay.py");
const VIEWS = [
  { name: "desktop", width: 1280, height: 800, deviceScaleFactor: 1, mobile: false },
  { name: "mobil", width: 390, height: 844, deviceScaleFactor: 2, mobile: true },
];
const sleep = ms => new Promise(r => setTimeout(r, ms));
let count = 0, failed = 0;
async function until(what, fn, timeout = 12000) {
  for (const end = Date.now() + timeout; Date.now() < end; await sleep(50)) {
    const v = await fn();
    if (v) return v;
  }
  throw new Error(`Zeit abgelaufen: ${what}`);
}
const read = file => existsSync(file) ? readFileSync(file, "utf8") : "";

class Chrome {
  static async start(profile, { name, ...metrics }) {
    const c = new Chrome();
    c.proc = spawn(CHROME, ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--no-first-run", "--disable-extensions",
      "--disable-sync", "--disable-background-networking", "--disable-component-update", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { stdio: "ignore" });
    const file = join(profile, "DevToolsActivePort");
    const [port, path] = await until("Chrome", () => read(file).includes("/") && read(file).trim().split("\n"), 20000);
    c.ws = new WebSocket(`ws://127.0.0.1:${port}${path}`);
    c.pending = new Map(); c.id = 0;
    c.ws.addEventListener("message", ev => {
      const m = JSON.parse(ev.data), p = c.pending.get(m.id);
      c.pending.delete(m.id);
      m.error ? p?.no(new Error(m.error.message)) : p?.ok(m.result);
    });
    await new Promise((ok, no) => { c.ws.addEventListener("open", ok, { once: true }); c.ws.addEventListener("error", no, { once: true }); });
    const { targetId } = await c.send("Target.createTarget", { url: "about:blank" }, null);
    c.session = (await c.send("Target.attachToTarget", { targetId, flatten: true }, null)).sessionId;
    for (const domain of ["Page", "Runtime"]) await c.send(`${domain}.enable`);
    await c.send("Emulation.setDeviceMetricsOverride", metrics);
    return c;
  }
  send(method, params = {}, sessionId = this.session) {
    return new Promise((ok, no) => {
      this.pending.set(++this.id, { ok, no });
      this.ws.send(JSON.stringify({ id: this.id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }
  async eval(expression) {
    const r = await this.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
    if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result.value;
  }
  sees(text) { return until(`„${text}“ auf der Seite`, () => this.eval(`!!document.body?.innerText.includes(${JSON.stringify(text)})`)); }
  gone(selector) { return until(`${selector} weg`, () => this.eval(`!document.querySelector(${JSON.stringify(selector)})`)); }
  /* Echter Mausklick auf den sichtbaren Mittelpunkt; `text` wählt unter mehreren Treffern */
  async click(selector, text = "") {
    const find = `[...document.querySelectorAll(${JSON.stringify(selector)})].find(e => e.textContent.includes(${JSON.stringify(text)}) && e.checkVisibility({ visibilityProperty: true }) && !e.disabled)`;
    // Aufklappen und Dialoge sind animiert: erst klicken, wenn das Ziel stillsteht und oben liegt
    let last;
    const { x, y } = await until(`${selector} ${text}`, async () => {
      const at = await this.eval(`(() => {
        const e = ${find}; if (!e) return null;
        e.scrollIntoView({ block: "center", behavior: "instant" });
        const r = e.getBoundingClientRect(), x = r.x + r.width / 2, y = r.y + r.height / 2;
        return e.contains(document.elementFromPoint(x, y)) ? { x, y } : null;
      })()`);
      const still = at && last && at.x === last.x && at.y === last.y;
      last = at;
      await sleep(60);
      return still && at;
    });
    for (const type of ["mousePressed", "mouseReleased"]) await this.send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
  }
  async type(selector, text) { await this.click(selector); await this.eval(`document.querySelector(${JSON.stringify(selector)}).select()`); await this.send("Input.insertText", { text }); }
  async shot(name) {
    if (!SHOTS) return;
    await this.eval('document.querySelector("#view")?.scrollIntoView(); scrollTo(0, 0)');
    await sleep(400);
    writeFileSync(join(SHOTS, name), Buffer.from((await this.send("Page.captureScreenshot", { format: "png" })).data, "base64"), { mode: 0o644 });
  }
}

async function journey(view) {
  const say = (name, ok, detail = "") => {
    count++;
    if (!ok) failed++;
    console.log(`${ok ? "PASS" : "FAIL"} ${view.name} · ${name}${!ok && detail ? ` (${detail})` : ""}`);
  };
  const root = mkdtempSync(join(tmpdir(), "ts-")), relay = join(root, "relay"), home = join(root, "home"), run = join(root, "run"), services = join(root, "services");
  const procs = [], start = (cmd, args, options) => { const p = spawn(cmd, args, options); procs.push(p); return p; };
  let chrome, shots = 0;
  const shot = name => chrome.shot(`${view.name}-${++shots}-${name}.png`);
  try {
    for (const d of [relay, home, run, services]) mkdirSync(d, { mode: 0o700 });
    start("python3", ["-I", RELAY, relay], { stdio: "ignore" });
    await until("Relay", () => existsSync(join(relay, "port")));

    // Eigener Sitzungs-Bus, zuerst ohne Schlüsselbund
    const bus = `unix:path=${run}/bus`;
    writeFileSync(join(root, "bus.conf"), `<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>${bus}</listen><servicedir>${services}</servicedir><auth>EXTERNAL</auth><policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>`);
    start("dbus-daemon", [`--config-file=${root}/bus.conf`, "--nofork"], { stdio: "ignore" });
    await until("Bus", () => existsSync(join(run, "bus")));
    const env = { PATH: `${relay}/bin:${process.env.PATH}`, HOME: home, XDG_RUNTIME_DIR: run, DBUS_SESSION_BUS_ADDRESS: bus, LANG: "C.UTF-8" };
    const secrets = (...args) => execFileSync("busctl", [`--address=${bus}`, ...args], { env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    const LOGIN = "/org/freedesktop/secrets/collection/login";
    let daemon;
    // Entsperren wie bei der Anmeldung: Der Dienst startet und bekommt das Passwort über stdin
    async function unlock() {
      // Ein installierter Schlüsselbund ist beim Bus als startbar eingetragen. Fehlt er kurz, ist er gestört, nicht „nicht da“.
      writeFileSync(join(services, "secrets.service"), "[D-BUS Service]\nName=org.freedesktop.secrets\nExec=/bin/false\n");
      secrets("call", "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReloadConfig");
      if (daemon) { const end = new Promise(r => daemon.once("exit", r)); daemon.kill(); await end; }
      daemon = start(KEYRING, ["--unlock", "--foreground", "--components=secrets"], { env, stdio: ["pipe", "ignore", "ignore"] });
      daemon.stdin.end("nur-fuer-den-test");
      await until("offener Schlüsselbund", () => { try { return secrets("get-property", "org.freedesktop.secrets", LOGIN, "org.freedesktop.Secret.Collection", "Locked").includes("false"); } catch { return false; } });
    }
    const lock = () => secrets("call", "org.freedesktop.secrets", "/org/freedesktop/secrets", "org.freedesktop.Secret.Service", "Lock", "ao", "1", LOGIN);

    async function tell(name, extra) {
      const dir = join(root, name);
      mkdirSync(join(dir, "data"), { recursive: true, mode: 0o700 });
      writeFileSync(join(dir, "data/glossary.json"), JSON.stringify({ terms: [name === "pc" ? "Bremen" : "Garmisch"], aliases: {} }));
      const p = start(BIN, ["ui", "--no-open", "--port", "0", "--json"], { env: { ...env, TELL_HOME: dir, ...extra }, stdio: ["ignore", "pipe", "ignore"] });
      let out = "";
      p.stdout.on("data", d => out += d);
      const info = await until("tell ui", () => { try { return JSON.parse(out); } catch { return null; } });
      const api = async (path, body) => (await fetch(`http://127.0.0.1:${info.port}/api/${path}`, { method: body ? "POST" : "GET", body: body && JSON.stringify(body), headers: { "X-Tell-Token": info.token, "Content-Type": "application/json" } })).json();
      return { url: info.url, api, pairing: join(dir, "data/sync/pairing.json"), sync: join(dir, "data/sync"), words: () => read(join(dir, "data/glossary.json")) };
    }
    const pc = await tell("pc", {}), other = await tell("anderes", { DBUS_SESSION_BUS_ADDRESS: "" });
    const theirs = await other.api("sync/create", {});
    const phrase = theirs.recovery_words.join(" ");

    chrome = await Chrome.start(join(root, "chrome"), view);
    await chrome.send("Page.navigate", { url: `${pc.url}#/einstellungen/sync` });
    const banner = () => chrome.eval('document.querySelector(".banner[data-key-storage]")?.innerText || ""');
    const fits = async page => {
      const bad = await chrome.eval(`[...document.querySelectorAll("#view *, dialog *")].filter(e => {
        if (!(e instanceof HTMLElement) || e.closest(".sr, .acc:not(.open), [hidden]") || !e.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
        const r = e.getBoundingClientRect();
        return r.width > 0 && (r.left < -1 || r.right > innerWidth + 1 || (e.clientWidth && !e.matches("input") && e.scrollWidth > e.clientWidth + 2));
      }).map(e => e.localName + "." + e.className).slice(0, 5)`);
      say(`${page}: nichts abgeschnitten`, !bad.length, bad.join(", "));
    };
    const dialogWords = async () => {
      await until("12 Wörter", () => chrome.eval('document.querySelectorAll("dialog .words > div").length === 12'));
      const words = await chrome.eval('[...document.querySelectorAll("dialog .words > div")].map(d => d.lastChild.textContent).join(" ")');
      await fits("12 Wörter");
      await chrome.click("dialog button", "Ich habe sie gesichert");
      await chrome.gone("dialog");
      return words;
    };
    const advanced = async () => { if (await chrome.eval('document.querySelector("button.disclose").getAttribute("aria-expanded") !== "true"')) await chrome.click("button.disclose", "Erweitert"); };
    const disconnect = async () => {
      await advanced();
      await chrome.click(".adv button", "Sync auf diesem Gerät trennen");
      await chrome.click("dialog button", "Trennen");
      await chrome.sees("Geräte-Sync ist aus");
    };

    // Ohne Schlüsselbund: Warnung vor und nach dem Einrichten
    await chrome.sees("Geräte-Sync ist aus");
    say("ohne Schlüsselbund warnt die Seite schon vor dem Einrichten", (await banner()).includes("käme als Datei auf dieses Gerät"), await banner());
    await fits("Warnung vor dem Einrichten");
    await shot("ohne-schluesselbund");
    await chrome.click("button", "Neuen Sync starten");
    const own = await dialogWords();
    await chrome.sees("Auf diesem Gerät eingerichtet");
    say("Datei-Modus: 0600, sichtbare Warnung, Abgleich gelungen", (statSync(pc.pairing).mode & 0o777) === 0o600 && (await banner()).includes("liegt als Datei auf diesem Gerät") && !(await pc.api("sync")).lastError, await banner());
    await fits("Eingerichtet ohne Schlüsselbund");
    await shot("eingerichtet-datei-warnung");
    await disconnect();
    say("Trennen entfernt den Schlüssel", !existsSync(pc.pairing));

    // Mit GNOME Keyring: koppeln per Link
    await unlock();
    await chrome.gone(".banner[data-key-storage]");
    say("mit Schlüsselbund verschwindet die Warnung von selbst", true);
    const LINK = '.pair input[aria-label="Kopplungs-Link oder 12 Wörter"]';
    await chrome.type(LINK, "drei Wörter nur");
    await chrome.click(".pair button", "Koppeln");
    await chrome.sees("Es braucht genau 12 Wörter");
    await chrome.type(LINK, (await other.api("sync/pairing", {})).pairingUri);
    await chrome.click(".pair button", "Koppeln");
    await chrome.sees("Auf diesem Gerät eingerichtet");
    await other.api("sync/now", {});
    const status = await pc.api("sync"), sealed = readFileSync(pc.pairing);
    say("gekoppelt über GNOME Keyring, Wörterbücher vereint", status.keyStorage === "keyring" && !status.warning && !status.lastError && [pc, other].every(d => d.words().includes("Bremen") && d.words().includes("Garmisch")), JSON.stringify(status));
    say("auf der Platte und im Status stehen keine Wörter", !sealed.includes(phrase.replaceAll(" ", "-")) && !JSON.stringify(status).includes(phrase.split(" ").slice(0, 3).join("-")) && !/recovery_words|pairingUri|qrSvg/.test(JSON.stringify(status)));
    await fits("Gekoppelt");
    await shot("gekoppelt-schluesselbund");
    await chrome.click("button", "Gerät hinzufügen");
    await until("QR-Code", () => chrome.eval('!!document.querySelector(".qr svg")'));
    await fits("QR-Code");
    await chrome.click("button", "Code ausblenden");
    await chrome.gone(".qr");
    await advanced();
    await chrome.click(".adv button", "12 Wörter anzeigen");
    await chrome.click("dialog button", "Anzeigen");
    say("QR-Code und Wörter erscheinen nur auf Klick und stimmen", await dialogWords() === phrase && own !== phrase);

    // Relay lehnt ab
    writeFileSync(join(relay, "mode"), "refuse");
    await chrome.click("button", "Jetzt abgleichen");
    await chrome.sees("Letzter Abgleich fehlgeschlagen: Relay HTTP 401");
    await fits("Abgleich fehlgeschlagen");
    await shot("abgleich-fehlgeschlagen");
    writeFileSync(join(relay, "mode"), "");
    await chrome.click("button", "Jetzt abgleichen");
    await chrome.gone(".status-card .err");
    say("Fehler des Relays ist sichtbar und nach dem nächsten Abgleich weg", true);

    // Gesperrt: Fehler, nichts ändert sich, nach dem Entsperren geht es weiter
    const before = readFileSync(pc.pairing);
    lock();
    await chrome.sees("Sync-Schlüssel nicht lesbar");
    await chrome.sees("der Schlüsselbund ist gesperrt");
    await chrome.click("button", "Erneut prüfen");
    await chrome.sees("Schlüssel weiterhin nicht lesbar");
    say("gesperrter Schlüsselbund: Fehler statt Ausweichen auf Klartext", readFileSync(pc.pairing).equals(before) && !(await banner()));
    await fits("Schlüsselbund gesperrt");
    await shot("schluesselbund-gesperrt");
    await unlock();
    await chrome.sees("Auf diesem Gerät eingerichtet");
    say("nach dem Entsperren geht es ohne Zutun weiter", (await pc.api("sync/now", {})).ok === true);

    // Reparatur bei gesperrtem Bund, dann ein Kopplungsversuch, der scheitern muss
    const last = readFileSync(pc.pairing);
    lock();
    await chrome.sees("Sync-Schlüssel nicht lesbar");
    await chrome.click("button", "Neu einrichten");
    await chrome.sees("Sync neu einrichten?");
    await fits("Reparatur");
    await chrome.click("dialog button", "Schlüssel beiseitelegen");
    await chrome.sees("Geräte-Sync ist aus");
    const aside = readdirSync(pc.sync).filter(f => f.startsWith("pairing.json.broken-"));
    say("Reparatur legt den Schlüssel unverändert beiseite", aside.length === 1 && readFileSync(join(pc.sync, aside[0])).equals(last) && !existsSync(pc.pairing), aside.join());
    await chrome.type(LINK, phrase);
    await chrome.click(".pair button", "Koppeln");
    await chrome.sees("bitte entsperren");
    say("Koppeln bei gesperrtem Bund scheitert sichtbar und schreibt nichts", !existsSync(pc.pairing));
    await fits("Koppeln gescheitert");
    await shot("koppeln-gesperrt");
    await unlock();
    await chrome.click(".pair button", "Koppeln");
    await chrome.sees("Auf diesem Gerät eingerichtet");
    say("dieselbe Eingabe klappt nach dem Entsperren", (await pc.api("sync")).keyStorage === "keyring");

    // Schlüssel wechseln, trennen
    await advanced();
    await chrome.click(".adv button", "Schlüssel wechseln");
    await chrome.click("dialog button", "Schlüssel wechseln");
    const next = await dialogWords();
    say("Schlüssel gewechselt, neue Wörter", next !== phrase && (await pc.api("sync/recovery-words", { confirm: true })).recovery_words.join(" ") === next);
    await disconnect();
    await fits("Getrennt");
    await shot("getrennt");
    const argv = new Set(read(join(relay, "argv")).trim().split("\n"));
    say("in den Argumenten von curl stand nie mehr als --disable --config -", argv.size === 3 && ["--disable", "--config", "-"].every(a => argv.has(a)), [...argv].join(" "));
  } catch (e) {
    await chrome?.shot(`${view.name}-fehler.png`).catch(() => {});
    say("Durchlauf ohne Abbruch", false, e.message);
  } finally {
    chrome?.ws.close();
    for (const p of [chrome?.proc, ...procs.reverse()].filter(Boolean)) {
      if (p.exitCode !== null || p.signalCode) continue;
      const gone = new Promise(r => p.once("exit", r));
      p.kill();
      await Promise.race([gone, sleep(3000).then(() => p.kill("SIGKILL"))]);
    }
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
}

if (SHOTS) mkdirSync(SHOTS, { recursive: true });
await Promise.all(VIEWS.map(journey));
console.log(`${count - failed}/${count} bestanden`);
process.exit(failed ? 1 : 0);
