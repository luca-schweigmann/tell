import { strict as assert } from "node:assert";
import test from "node:test";
import vm from "node:vm";
import { assembleUi } from "../ui/assemble.mjs";

const html = assembleUi();
const start = html.indexOf("  async function stop()", html.indexOf("function notesEditor("));
const end = html.indexOf("  function paintTab()", start);
assert.ok(start > 0 && end > start);

for (const [privacy, broken] of [["local", false], ["standard", false], ["standard", true]]) {
  test("stop waits for notes, keeps track warning and respects " + privacy + (broken ? " despite ENOSPC" : ""), async () => {
    const calls = [], copies = [];
    let release;
    const flush = new Promise(resolve => { release = resolve; });
    const meeting = { id: "m1", privacy, finished: true, segments: [], notes: [], durationSec: 60 };
    const noop = () => {};
    let attempts = 0;
    const ui = vm.createContext({
      root: { classList: { toggle: noop } }, noteDrafts: new Map(), setTimeout, clearTimeout, poll: noop, meetingPhase: () => "", stopWarning: "", pendingNotes: [],
      notices: { setAttribute: noop, replaceChildren: noop, prepend: node => { ui.warning = node; } },
      mode: "live", active: meeting, m: null, primary: {}, pauseBtn: {}, title: {}, back: {}, del: {}, clock: { classList: { remove: noop }, removeAttribute: noop },
      notesBox: { flushAll: async () => { attempts++; await flush; if (broken) throw new Error("ENOSPC"); },
        pending: () => broken ? [{noteId:"n",text:"draft",anchorSec:0}] : [] }, history: { replaceState: noop }, S: { query: {} },
      POST: async path => { calls.push(path); return { meeting, warning: "Mikrofon fehlt" }; },
      refreshStatus: noop, stopPagePolls: noop, pick: noop, seg: noop, paintTab: noop, toast: noop,
      barLeft: { append: noop, replaceChildren: (...nodes) => { ui.visible = nodes; } },
      el: (...args) => args, $: () => ({}), renderTranscript: noop, toDate: noop,
      fmtDur: String, fmtClock: String, jumpSec: null, fail: e => { throw e; },
      meetingMarkdown: () => "synthetic", copyText: text => copies.push(text)
    });
    vm.runInContext(html.slice(start, end), ui);
    const pending = ui.stop();
    await Promise.resolve();
    assert.deepEqual(calls, []);
    assert.equal(ui.pauseBtn.hidden, true, "beim Sichern lässt sich nichts mehr pausieren");
    release();
    await pending;
    assert.deepEqual(calls, ["/api/meetings/stop"]);
    assert.match(JSON.stringify(ui.warning), /Mikrofon fehlt/);
    if (broken) {
      assert.ok(attempts >= 2);
      assert.equal(ui.m.notes[0].text, "draft");
    }
    await ui.primary.onclick?.();
    assert.deepEqual(copies, privacy === "local" ? [] : ["synthetic"]);
  });
}

test("a failed write remains retryable and cannot overtake a newer note", async () => {
  const editor = html.slice(html.indexOf("function notesEditor("), html.indexOf("async function meetingView("));
  const errors = [], saved = [];
  const context = vm.createContext({
    el: () => ({ addEventListener() {}, setAttribute() {}, replaceChildren() {} }),
    fail: e => errors.push(e)
  });
  vm.runInContext(editor, context);
  let offline = true;
  const box = context.notesEditor({ notes: [], onSave: async n => {
    if (offline) throw new Error("ENOSPC");
    saved.push(n.text);
  } });
  box.enqueue({ noteId: "one", text: "draft" });
  await assert.rejects(box.flushAll(), /Notizen/);
  assert.ok(errors.length);
  offline = false;
  box.enqueue({ noteId: "one", text: "final" });
  await box.flushAll();
  assert.deepEqual(saved, ["final"]);
});

test("Ctrl+P is blocked only for a locked meeting", () => {
  const from = html.indexOf('addEventListener("keydown", e => {', html.indexOf('addEventListener("hashchange", route)'));
  const to = html.indexOf("\n});", from);
  let handler, locked = false;
  vm.runInNewContext(html.slice(from, to + 4), {
    addEventListener: (_, fn) => handler = fn,
    $: selector => selector === ".meeting-locked" && locked,
    visiblePages: () => []
  });
  for (locked of [true, false]) {
    let prevented = false;
    handler({ key: "P", ctrlKey: true, preventDefault: () => prevented = true });
    assert.equal(prevented, locked);
  }
});
