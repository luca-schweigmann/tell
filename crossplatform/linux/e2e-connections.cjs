// Run with Node 20+, Playwright, and a built Linux tell binary:
// node e2e-connections.cjs /path/to/tell
const assert = require("node:assert/strict");
const { spawn, spawnSync } = require("node:child_process");
const { randomBytes } = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { chromium } = require("playwright");

async function main() {
  const tell = process.argv[2] || spawnSync("sh", ["-c", "command -v tell"], { encoding: "utf8" }).stdout.trim();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "tell-connections-"));
  const env = { ...process.env, TELL_HOME: home };
  const key = randomBytes(32).toString("hex");
  fs.writeFileSync(path.join(home, "agent-api.token"), key, { mode: 0o600 });
  const dir = path.join(home, "data", "meetings");
  fs.mkdirSync(dir, { recursive: true });
  for (const id of ["shared", "locked"]) {
    fs.writeFileSync(path.join(dir, id + ".json"), JSON.stringify({
      id, privacy: id === "shared" ? "standard" : "local",
      title: "Fixture-" + id, started: 1, duration_sec: 12, finished: true,
      segments: [{ speaker: "Du", ts_sec: 1, text: "Test-" + id }],
    }));
  }
  const access = path.join(home, "mcp-access.json");
  fs.writeFileSync(access, JSON.stringify({ sharedMeetings: ["shared", "locked"] }));
  const server = spawn(tell, ["ui", "--no-open", "--port", "0", "--json"], { env });
  let browser;
  try {
    const { url } = await new Promise((resolve, reject) => {
      let buf = "";
      const timeout = setTimeout(() => reject(Error("UI startup timeout")), 10000);
      timeout.unref();
      server.stdout.on("data", chunk => {
        buf += chunk;
        try { resolve(JSON.parse(buf)); } catch { /* incomplete JSON */ }
      });
      server.once("exit", () => reject(Error("UI exited")));
      server.once("error", reject);
    });
    const origin = new URL(url).origin;
    const api = (route, options = {}) => fetch(origin + "/v1/" + route, {
      headers: { Authorization: "Bearer " + key }, ...options,
    });
    assert.equal((await api("health", { headers: {} })).status, 401);
    assert.equal((await api("meetings/locked")).status, 404);
    assert.equal((await api("meetings/shared/markers", {
      method: "POST", body: JSON.stringify({ ts_sec: 1, text: "Highlight" }),
    })).status, 200);
    const rpc = spawnSync(tell, ["mcp"], {
      env, encoding: "utf8", timeout: 5000,
      input: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "resources/read",
        params: { uri: "tell://meetings/shared" } }) + "\n",
    });
    assert.equal(rpc.status, 0);
    assert(rpc.stdout.includes("Highlight") && !rpc.stdout.includes("locked"));

    browser = await chromium.launch({ executablePath: process.env.CHROME_BIN });
    const page = await browser.newPage();
    page.setDefaultTimeout(8000);
    await page.goto(url);
    await page.getByText("Einstellungen", { exact: true }).first().click();
    const accessResponse = page.waitForResponse(r => r.url().endsWith("/api/mcp/access")
      && r.request().method() === "GET" && r.ok());
    await page.getByText("KI-Agents", { exact: true }).first().click();
    const state = await (await accessResponse).json();
    assert.equal(state.apiEnabled, true);
    assert.equal(state.webhooksEnabled, false);
    assert.deepEqual(state.sharedMeetings, ["shared"]);
    const toggle = page.getByRole("switch", { name: "Diktate für Agents freigeben" });
    for (const enabled of [true, false]) {
      const updated = page.waitForResponse(r => r.url().endsWith("/api/mcp/access")
        && r.request().method() === "POST" && r.ok());
      await toggle.click();
      await updated;
      assert.equal(JSON.parse(fs.readFileSync(access)).dictations, enabled);
      await page.reload();
      await page.locator('.grant [role=switch]:enabled').first().waitFor();
      assert.equal(await toggle.getAttribute("aria-checked"), String(enabled));
    }
    const settings = page.getByRole("button", { name: /Für Entwickler/ });
    await page.getByRole("tab", { name: "Erweitert" }).click();
    await settings.click();
    await page.getByText("Mit tell mcp verbinden.", { exact: true }).waitFor();
    await page.waitForFunction(() => JSON.parse(document.querySelector(".agent-card pre").textContent).mcpServers.tell.command !== "tell");
    const config = JSON.parse(await page.locator(".agent-card pre").first().textContent());
    assert.deepEqual(config.mcpServers.tell, { command: fs.realpathSync(tell), args: ["mcp"] });
    assert(!(await page.locator(".agent-card").innerText()).includes("locked"));

    console.log("PASS HTTP, MCP, locked meeting and desktop permission changes");
  } finally {
    server.kill();
    await browser?.close();
    fs.rmSync(home, { recursive: true, force: true });
  }
}

main().catch(error => {
  // Avoid printing session URLs or request headers.
  console.error(error.name, error.stack?.split("\n").find(line => line.includes("e2e-connections.cjs:")));
  process.exitCode = 1;
});
