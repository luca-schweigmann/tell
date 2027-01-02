import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext, runInNewContext } from "node:vm";

const source = readFileSync(new URL("../HEXKeyboard/KeyboardWebCapture.swift", import.meta.url), "utf8");
const frames = Number(source.match(/static let processorFrames = ([\d_]+)/)[1].replaceAll("_", ""));
const script = source.split("<script>")[1].split("</script>")[0]
  .replace("\\(KeyboardWebCapture.processorFrames)", String(frames));
assert.doesNotMatch(script, /\\\(/);
const settle = () => new Promise((resolve) => setImmediate(resolve));

function deferred() {
  let resolve;
  const promise = new Promise((finish) => { resolve = finish; });
  return { promise, resolve };
}

function microphone(deviceId = "mic") {
  const track = {
    label: deviceId,
    readyState: "live", stops: 0,
    stop() { this.stops++; },
    getSettings: () => ({ deviceId }),
  };
  const media = {
    getTracks: () => [track],
    getAudioTracks: () => [track],
  };
  return { track, media };
}

function page({ getUserMedia, enumerateDevices = async () => [], resume = async () => {}, audioSession, worklet, mediaDevices = true, audioContext = true, sampleRate = 16000 }) {
  let number = 0, deviceChange;
  const events = [], capabilities = [];
  const contexts = [];
  const modules = new Map(), nodes = [];
  class AudioWorkletNode {
    constructor(context, name, options) {
      assert.equal(name, "tell-input");
      assert.equal(options.numberOfOutputs, 0, "worklet runs as a 0-output sink");
      this.port = {
        postMessage: (data) => this.processor.port.onmessage({ data }),
        close: () => { this.closed = true; },
      };
      this.processor = new context.processorType(options || {});
      this.processor.port.postMessage = data => this.port.onmessage({ data: structuredClone(data) });
      this.connects = 0;
      this.disconnects = 0;
      nodes.push(this);
    }
    feed(input) { return this.processor.process([[input]]); }
    connect() { this.connects++; }
    disconnect() { this.disconnects++; }
  }
  class AudioContext {
    state = "running";
    sampleRate;
    destination = {};
    processor = { connect() {}, disconnect() {} };
    closes = 0;
    suspends = 0;
    constructor() {
      this.sampleRate = sampleRate;
      contexts.push(this);
      if (worklet) this.audioWorklet = {
        addModule: async url => {
          await worklet();
          runInNewContext(await modules.get(url).text(), {
            AudioWorkletProcessor: class { port = {}; },
            registerProcessor: (name, type) => {
              assert.equal(name, "tell-input");
              this.processorType = type;
            },
            sampleRate: this.sampleRate,
          });
        },
      };
    }
    async resume() { await resume(); if (this.state !== "closed") this.state = "running"; }
    async suspend() { this.suspends++; this.state = "suspended"; }
    async close() { this.closes++; this.state = "closed"; }
    createMediaStreamSource() {
      const source = { connects: 0, disconnects: 0, connect() { this.connects++; }, disconnect() { this.disconnects++; } };
      (this.sources ||= []).push(source);
      return source;
    }
    createScriptProcessor(size) { assert.equal(size, frames); return this.processor; }
  }
  const intervals = new Set();
  const navigation = mediaDevices ? { audioSession, mediaDevices: {
    getUserMedia, enumerateDevices,
    addEventListener(name, callback) { if (name === "devicechange") deviceChange = callback; },
  } } : { audioSession };
  const sandbox = createContext({
    navigator: navigation,
    AudioContext: audioContext ? AudioContext : undefined,
    AudioWorkletNode, Blob,
    URL: {
      createObjectURL(blob) { const url = "blob:" + contexts.length; modules.set(url, blob); return url; },
      revokeObjectURL(url) { modules.delete(url); },
    },
    atob, btoa, setTimeout, clearTimeout,
    setInterval(fn) { intervals.add(fn); return fn; },
    clearInterval(fn) { intervals.delete(fn); },
    webkit: { messageHandlers: { hex: { postMessage: (message) => (message.type === "capability" ? capabilities : events).push(message) } } },
  });
  const evaluate = input => runInContext(input, sandbox);
  const program = evaluate(script + "\n({ hexStart, hexStop, hexPrepare, hexRelease });");
  return {
    evaluate, AudioContext,
    events, capabilities, contexts, nodes, modules, types: () => events.map(e => e.type),
    tick: () => intervals.forEach(fn => fn()),
    start: (builtIn = false, label = "") => program.hexStart(label, builtIn, false, ++number),
    prepare: program.hexPrepare,
    changeDevice: () => deviceChange(),
    stop: program.hexStop,
    release: program.hexRelease,
  };
}

const buffer = { inputBuffer: { getChannelData: () => new Float32Array([0.5, -0.5]) } };
const stopTwice = c => Promise.all([c.stop(), c.stop()]);

test("loads without asking for the microphone", async () => {
  let requests = 0;
  const c = page({ getUserMedia: async () => { requests++; } });
  await c.stop();
  assert.equal(requests, 0);
  assert.deepEqual(c.events, []);
  assert.deepEqual(c.capabilities.map(({ mic, audio }) => ({ mic, audio })), [{ mic: true, audio: true }]);
});

test("stop drains the last buffer, suspends once and fences old callbacks", async () => {
  const first = microphone(), next = microphone("next");
  let n = 0;
  const c = page({ getUserMedia: () => ++n === 1 ? first.media : next.media });
  await c.start();
  const context = c.contexts[0];
  const send = context.processor.onaudioprocess;
  const stopped = c.stop();
  send(buffer);
  await stopped;
  await c.stop();
  await settle();
  assert.equal(first.track.stops, 1);
  assert.equal(context.closes, 0);
  assert.equal(context.suspends, 1);
  assert.equal(context.state, "suspended");
  assert.deepEqual(c.types(), ["started", "pcm", "stopped", "closed"]);
  assert.equal(Buffer.from(c.events[1].data, "base64").length, 4);
  await c.start();
  assert.equal(c.events.at(-1).type, "started");
  assert.equal(c.events.at(-1).capture, 2);
  send(buffer);
  assert.equal(c.events.at(-1).capture, 2, "old callbacks cannot post for a stale capture");
  await stopTwice(c);
  assert.equal(next.track.stops, 1);
  assert.equal(c.contexts.length, 1, "the suspended AudioContext is reused");
});

for (const phase of ["permission", "module", "labels", "replacement", "resume"]) {
  test("cancel during " + phase + " before its promise settles, then dictate again", { timeout: 1500 }, async () => {
    const gate = deferred(), first = microphone(), late = microphone("late"), next = microphone("next");
    const devices = [{ kind: "audioinput", label: "iPhone", deviceId: "phone" }];
    let requests = 0, resumes = 0, loads = 0;
    const c = page({
      getUserMedia: () => {
        requests++;
        if (requests === 1) return phase === "permission" ? gate.promise : first.media;
        if (requests === 2 && phase === "replacement") return gate.promise;
        return next.media;
      },
      enumerateDevices: () => phase === "labels" ? gate.promise : devices,
      worklet: phase === "module" ? () => ++loads === 1 ? gate.promise : Promise.reject() : undefined,
      resume: async () => { if (++resumes === 1 && phase === "resume") await gate.promise; },
    });
    const opening = c.start(phase === "labels" || phase === "replacement");
    await settle();
    assert.equal(requests, phase === "replacement" ? 2 : 1);
    if (phase === "resume") assert.equal(resumes, 1);
    const started = performance.now();
    await c.stop();
    await settle();
    assert.ok(performance.now() - started < 250, "stop waited for startup");
    assert.equal(first.track.stops, phase === "permission" ? 0 : 1);
    if (phase === "resume") {
      assert.equal(c.contexts[0].suspends, 1);
      assert.equal(c.contexts[0].state, "suspended");
    }
    assert.deepEqual(c.types(), ["stopped", "closed"]);
    await c.start();
    gate.resolve(phase === "labels" ? devices : late.media);
    await opening;
    await settle();
    assert.equal(first.track.stops, phase === "permission" ? 0 : 1);
    assert.equal(late.track.stops, ["permission", "replacement"].includes(phase) ? 1 : 0);
    assert.equal(next.track.stops, 0);
    assert.equal(requests, phase === "replacement" ? 3 : 2);
    assert.deepEqual(c.types(), ["stopped", "closed", "started"]);
    c.contexts.at(-1).processor.onaudioprocess(buffer);
    assert.equal(c.events.at(-1).type, "pcm");
    await stopTwice(c);
    await settle();
    assert.equal(next.track.stops, 1);
    assert.ok(c.contexts.every(a => a.closes === 1 || a.state === "suspended"));
  });
}

test("interruption is reported, stop prevents healing from restarting capture", async () => {
  for (const interruption of ["ended", "mute", "context"]) {
    const { track, media } = microphone();
    let requests = 0;
    const c = page({ getUserMedia: async () => { requests++; return media; } });
    await c.start();
    const context = c.contexts[0];
    if (interruption === "context") {
      context.state = "interrupted";
      context.onstatechange();
    } else {
      if (interruption === "ended") track.readyState = "ended";
      else track.muted = true;
      track["on" + interruption]();
    }
    assert.deepEqual(c.types(), ["started", "state"]);
    assert.equal(c.events[1].ended, interruption === "ended");
    await stopTwice(c);
    await settle();
    c.tick();
    assert.equal(track.stops, 1);
    assert.equal(context.suspends, 1);
    assert.equal(context.closes, 0);
    assert.equal(context.state, "suspended");
    assert.equal(requests, 1);
    assert.deepEqual(c.types(), ["started", "state", "stopped", "closed"]);
  }
});

test("setup failure stops media already acquired", async () => {
  const { track, media } = microphone();
  const c = page({
    getUserMedia: async () => media,
    resume: async () => { throw new Error("audio unavailable"); },
  });
  await c.start();
  assert.equal(track.stops, 1);
  await settle();
  assert.equal(c.contexts[0].closes, 1);
  assert.deepEqual(c.types(), ["error", "closed"]);
});

test("preparation only lists devices, reuses the iPhone label and invalidates it on route change", async () => {
  const session = { type: "auto" };
  let reads = 0;
  const requested = [];
  const c = page({
    audioSession: session,
    enumerateDevices: async () => [{ kind: "audioinput", label: "iPhone", deviceId: "mic" + ++reads }],
    getUserMedia: async ({ audio }) => {
      assert.equal(session.type, "play-and-record");
      requested.push(audio.deviceId.exact);
      return microphone("iPhone").media;
    },
  });
  c.prepare();
  await settle();
  assert.equal(session.type, "auto");
  assert.deepEqual(requested, []);
  assert.equal(c.contexts.length, 1, "the AudioContext is prewarmed without a microphone");
  assert.equal(c.contexts[0].state, "suspended", "preparation must not claim playback behind the keyboard");
  const permission = deferred();
  let opens = 0;
  const delayed = page({
    worklet: async () => {},
    getUserMedia: () => ++opens === 1 ? permission.promise : microphone("second").media,
  });
  await delayed.prepare();
  const opening = delayed.start();
  await settle();
  assert.equal(delayed.contexts[0].state, "running", "resume overlaps the microphone request after a tap");
  assert.deepEqual(delayed.types(), [], "warming up cannot report a capture");
  await delayed.stop();
  await settle();
  await delayed.start();
  const stale = microphone("cancelled");
  permission.resolve(stale.media);
  await opening;
  assert.equal(stale.track.stops, 1);
  assert.deepEqual(delayed.types(), ["stopped", "closed", "started"]);
  await delayed.stop();
  await c.start(true);
  assert.equal(reads, 1);
  assert.equal(session.type, "play-and-record");
  await stopTwice(c);
  assert.equal(session.type, "auto");
  c.changeDevice();
  await settle();
  await c.start(true);
  await stopTwice(c);
  assert.deepEqual(requested, ["mic1", "mic2"]);
  assert.equal(session.type, "auto");
});

test("a hung speculative list cannot block start or repopulate a stale route", async () => {
  const gate = deferred();
  let reads = 0;
  const requests = [];
  const c = page({
    enumerateDevices: () => ++reads === 1 ? gate.promise : [{ kind: "audioinput", label: "iPhone", deviceId: "new" }],
    getUserMedia: ({ audio }) => { requests.push(audio.deviceId.exact); return microphone().media; },
  });
  c.prepare();
  c.changeDevice();
  await settle();
  await c.start(true);
  gate.resolve([{ kind: "audioinput", label: "iPhone", deviceId: "old" }]);
  await settle();
  await stopTwice(c);
  await c.start(true);
  await stopTwice(c);
  assert.deepEqual(requests, ["new", "new"]);
  assert.equal(reads, 2);
});

test("stale cached device retries default once, permission rejection never retries", async () => {
  for (const name of ["NotFoundError", "OverconstrainedError", "NotAllowedError"]) {
    const session = { type: "auto" };
    let calls = 0;
    const c = page({
      audioSession: session,
      enumerateDevices: async () => [{ kind: "audioinput", label: "iPhone", deviceId: "stale" }],
      getUserMedia: async ({ audio }) => {
        if (++calls === 1) throw Object.assign(new Error("route"), { name });
        assert.equal(audio.deviceId, undefined);
        return microphone("iPhone").media;
      },
    });
    c.prepare();
    await settle();
    await c.start(true);
    await settle();
    assert.deepEqual(c.types(), name === "NotAllowedError" ? ["error", "closed"] : ["started"]);
    assert.equal(calls, name === "NotAllowedError" ? 1 : 2);
    await stopTwice(c);
    assert.equal(session.type, "auto");
  }
});

test("cold start does not wait on a device list when the default input already matches", async () => {
  const gate = deferred();
  let requests = 0, reads = 0;
  const c = page({
    enumerateDevices: () => { reads++; return gate.promise; },
    getUserMedia: async () => { requests++; return microphone("iPhone").media; },
  });
  await c.start(true);
  assert.equal(requests, 1);
  assert.equal(reads, 0);
  await stopTwice(c);
  await c.start(true);
  assert.equal(requests, 2);
  assert.equal(reads, 0, "the learned built-in device id avoids waiting on enumeration");
  await stopTwice(c);
  gate.resolve([]);
});

test("labels revealed after permission still select the requested car microphone", async () => {
  const phone = microphone("iPhone"), car = microphone("car");
  const c = page({
    enumerateDevices: async () => [{ kind: "audioinput", label: "CarPlay", deviceId: "car" }],
    getUserMedia: ({ audio }) => audio.deviceId?.exact === "car" ? car.media : phone.media,
  });
  await c.start(true, "CarPlay");
  assert.equal(phone.track.stops, 1);
  assert.equal(c.events[0].device, "car");
  assert.equal(car.track.stops, 0);
  await stopTwice(c);
  assert.equal(car.track.stops, 1);
});

test("mixing hint is optional, restored on cancel, rejection and stalled resume", async () => {
  for (const phase of ["unsupported", "cancel", "rejection", "resume"]) {
    const gate = deferred();
    const mic = microphone();
    const session = phase === "unsupported"
      ? { get type() { return "auto"; }, set type(_) { throw Error("unsupported"); } }
      : { type: "auto" };
    const c = page({
      audioSession: session,
      getUserMedia: async () => {
        if (phase === "rejection") throw Error("denied");
        if (phase === "cancel") await gate.promise;
        return mic.media;
      },
      resume: async () => { if (phase === "resume") await gate.promise; },
    });
    const opening = c.start();
    await settle();
    if (phase === "unsupported") assert.deepEqual(c.types(), ["started"]);
    if (phase === "rejection") assert.deepEqual(c.types(), ["error", "closed"]);
    if (["cancel", "resume"].includes(phase)) assert.equal(session.type, "play-and-record");
    await stopTwice(c);
    assert.equal(session.type, "auto");
    gate.resolve();
    await opening;
    assert.equal(mic.track.stops, phase === "rejection" ? 0 : 1);
  }
});

test("rapid restart tags the old flush and new buffers with their respective capture", async () => {
  const c = page({ getUserMedia: () => microphone().media });
  await c.start();
  const stopped = c.stop();
  const restarted = c.start();
  c.contexts[0].processor.onaudioprocess(buffer);
  await Promise.all([stopped, restarted]);
  c.contexts[1].processor.onaudioprocess(buffer);
  assert.deepEqual(c.events.map(e => [e.type, e.capture]), [
    ["started", 1], ["pcm", 1], ["stopped", 1], ["started", 2], ["pcm", 2],
  ]);
  await stopTwice(c);
});

test("an ended track heals in the same capture, a late reopen is stopped after cancel", async () => {
  for (const late of [false, true]) {
    const first = microphone(), second = microphone("second"), gate = deferred();
    let calls = 0;
    const c = page({ getUserMedia: () => ++calls === 1 ? first.media : gate.promise });
    await c.start();
    first.track.readyState = "ended";
    first.track.onended();
    c.tick();
    if (late) await stopTwice(c);
    gate.resolve(second.media);
    await settle();
    assert.equal(first.track.stops, 1);
    if (!late) {
      assert.equal(c.events.at(-1).ended, false);
      assert.equal(c.events.at(-1).capture, 1);
      await stopTwice(c);
    }
    assert.equal(calls, 2);
    assert.equal(second.track.stops, 1);
    assert.equal(c.contexts.length, 1);
  }
});

test("a hung context close never blocks a second dictation or closes it late", async () => {
  const closeGate = deferred(), session = { type: "auto" };
  const c = page({ audioSession: session, getUserMedia: () => microphone().media });
  await c.start();
  c.contexts[0].close = () => closeGate.promise;
  await stopTwice(c);
  assert.equal(session.type, "auto");
  await c.start();
  closeGate.resolve();
  await settle();
  assert.equal(session.type, "play-and-record");
  assert.deepEqual(c.types(), ["started", "stopped", "started"]);
  await stopTwice(c);
  await settle();
  assert.equal(session.type, "auto");
  assert.deepEqual(c.events.filter(e => e.type === "closed").map(e => e.capture), [2]);
});

test("worklet delivers the first quantum, batches 256-sample PCM and drains a partial tail in order", async () => {
  const first = microphone();
  const c = page({ worklet: async () => {}, getUserMedia: () => first.media });
  await c.start();
  assert.equal(c.modules.size, 0);
  const tap = c.nodes[0];
  const block = new Float32Array(128);
  tap.feed(block.fill(0.25));
  assert.deepEqual(c.types(), ["started", "pcm"]);
  tap.feed(block.fill(1));
  tap.feed(block.fill(-1));
  assert.deepEqual(c.types(), ["started", "pcm", "pcm"], "two 128-sample quanta fill one 256-sample batch");
  tap.feed(block.fill(0.5));
  assert.deepEqual(c.types(), ["started", "pcm", "pcm"], "the partial tail waits for flush");
  await c.stop();
  await settle();
  assert.equal(first.track.stops, 1);
  assert.equal(tap.closed, true);
  assert.deepEqual(c.types(), ["started", "pcm", "pcm", "pcm", "stopped", "closed"]);
  const pcm = c.events.filter(e => e.type === "pcm").map(e => Buffer.from(e.data, "base64"));
  assert.deepEqual(pcm.map(b => b.length / 2), [128, 256, 128]);
  const all = Buffer.concat(pcm);
  assert.equal(all.readInt16LE(0), 8191);
  assert.equal(all.readInt16LE(128 * 2), 32767);
  assert.equal(all.readInt16LE(256 * 2), -32768);
  assert.equal(all.readInt16LE(384 * 2), 16383);
});

test("warm context reuses only the module, releases tracks and restores music on every stop", async () => {
  const session = { type: "auto" };
  let loads = 0;
  const mics = [microphone(), microphone()];
  let requests = 0;
  const c = page({
    audioSession: session, worklet: async () => { loads++; },
    getUserMedia: () => mics[requests++].media,
  });
  await c.prepare();
  assert.equal(requests, 0);
  assert.equal(loads, 1, "the worklet module prewarms without a microphone");
  assert.equal(c.contexts[0].state, "suspended");
  const warmupSuspends = c.contexts[0].suspends;
  assert.equal(warmupSuspends, 1);
  const order = [];
  const original = c.contexts[0].suspend.bind(c.contexts[0]);
  c.contexts[0].suspend = () => {
    order.push("suspend");
    return original();
  };
  for (const mic of mics) {
    const stop = mic.track.stop.bind(mic.track);
    mic.track.stop = () => { order.push("stop"); stop(); };
  }
  for (let index = 0; index < 2; index++) {
    await c.start();
    assert.equal(session.type, "play-and-record");
    if (index) {
      c.nodes[0].onprocessorerror();
      assert.equal(c.events.at(-1).type, "started");
    }
    c.nodes[index].feed(new Float32Array(128));
    await c.stop();
    await settle();
    assert.equal(session.type, "auto");
    assert.equal(mics[index].track.stops, 1);
    assert.equal(c.contexts[0].state, "suspended");
    assert.equal(c.contexts[0].suspends - warmupSuspends, index + 1);
  }
  assert.equal(c.contexts.length, 1);
  assert.equal(requests, 2);
  assert.equal(loads, 1);
  assert.deepEqual(order, ["suspend", "stop", "suspend", "stop"]);
  assert.deepEqual(c.events.filter(e => e.type === "pcm").map(e => e.capture), [1, 2]);
});

test("a late suspend cannot displace or close a subsequent capture", async () => {
  const gate = deferred();
  const c = page({ worklet: async () => {}, getUserMedia: () => microphone().media });
  await c.start();
  const old = c.contexts[0];
  old.suspend = async () => { await gate.promise; old.state = "suspended"; };
  await c.stop();
  await c.start();
  gate.resolve();
  await settle();
  assert.equal(old.closes, 1);
  assert.equal(c.contexts[1].state, "running");
  assert.deepEqual(c.types(), ["started", "stopped", "started"]);
  await c.stop();
  const resuming = deferred(), permission = deferred(), abandoned = microphone(), next = microphone();
  let requests = 0, resumes = 0;
  const delayed = page({
    worklet: async () => {},
    getUserMedia: () => ++requests === 1 ? permission.promise : next.media,
    resume: () => ++resumes === 1 ? resuming.promise : undefined,
  });
  await delayed.prepare();
  const first = delayed.start();
  await settle();
  assert.equal(resumes, 1);
  await delayed.stop();
  await settle();
  assert.equal(delayed.contexts[0].state, "closed", "never cache a context with a pending resume");
  await delayed.start();
  resuming.resolve();
  permission.resolve(abandoned.media);
  await first;
  assert.equal(abandoned.track.stops, 1);
  assert.equal(next.track.stops, 0);
  assert.equal(delayed.contexts[1].state, "running");
  assert.deepEqual(delayed.types(), ["stopped", "closed", "started"]);
  await delayed.stop();
  assert.equal(next.track.stops, 1);
});

test("a hung worklet load falls back while the same microphone stays open", async () => {
  const gate = deferred(), mic = microphone();
  let requests = 0;
  const c = page({
    worklet: () => gate.promise,
    getUserMedia: () => { requests++; return mic.media; },
  });
  await c.start();
  assert.equal(requests, 1);
  assert.equal(mic.track.stops, 0);
  assert.equal(c.modules.size, 0);
  const stop = c.stop();
  c.contexts[0].processor.onaudioprocess(buffer);
  await stop;
  gate.resolve();
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.deepEqual(c.types(), ["started", "pcm", "stopped", "closed"]);
});

test("module or suspension failure still records and releases the microphone", async () => {
  for (const phase of ["module", "suspend"]) {
    const mic = microphone();
    const c = page({
      getUserMedia: () => mic.media,
      worklet: async () => { if (phase === "module") throw Error("module unavailable"); },
    });
    await c.start();
    const context = c.contexts[0];
    context.suspend = async () => { throw Error("suspend unavailable"); };
    if (phase === "module") {
      const stop = c.stop();
      context.processor.onaudioprocess(buffer);
      await stop;
    } else {
      c.nodes[0].feed(new Float32Array(128));
      await c.stop();
    }
    await settle();
    assert.deepEqual(c.types(), ["started", "pcm", "stopped", "closed"]);
    assert.equal(mic.track.stops, 1);
    assert.ok(context.closes === 1 || context.state === "suspended");
    await settle();
    assert.equal(c.modules.size, 0);
  }
});

test("the first real quantum is not held behind a batch of initial silence", async () => {
  const c = page({ worklet: async () => {}, getUserMedia: () => microphone().media });
  await c.start();
  const tap = c.nodes[0];
  const block = new Float32Array(128);
  for (let i = 0; i < 4; i++) tap.feed(block);
  assert.deepEqual(c.types(), ["started", "pcm", "pcm"]);
  tap.feed(block.fill(0.5));
  const pcm = c.events.filter(e => e.type === "pcm");
  assert.deepEqual(pcm.map(e => e.peak), [0, 0, 0, 0.5]);
  assert.deepEqual(pcm.map(e => Buffer.from(e.data, "base64").length / 2), [128, 256, 128, 128]);
  await c.stop();
});

test("no worklet flush acknowledgement never reuses a stuck node", async () => {
  const session = { type: "auto" }, mic = microphone();
  const c = page({ audioSession: session, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  const stuck = c.nodes[0];
  stuck.port.postMessage = () => {};
  await c.stop();
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.equal(session.type, "auto");
  assert.equal(c.contexts[0].state, "suspended");
  assert.equal(c.contexts[0].suspends, 1);
  assert.deepEqual(c.types(), ["started", "stopped", "closed"]);
  assert.equal(stuck.closed, true, "the stuck node's port is closed");
});

test("a context which changed state while idle is replaced before the next capture", async () => {
  const c = page({ worklet: async () => {}, getUserMedia: () => microphone().media });
  await c.start();
  await c.stop();
  await settle();
  c.contexts[0].state = "interrupted";
  await c.start();
  assert.equal(c.contexts[0].closes, 1);
  assert.equal(c.contexts.length, 2);
  assert.equal(c.contexts[1].state, "running");
  await c.stop();
});

test("failed wake rebuilds the graph without opening the second microphone twice", async () => {
  const mics = [microphone(), microphone()];
  let requests = 0;
  const c = page({ worklet: async () => {}, getUserMedia: () => mics[requests++].media });
  await c.start();
  await c.stop();
  await settle();
  c.contexts[0].resume = async () => { throw Error("interrupted while hidden"); };
  await c.start();
  assert.equal(requests, 2);
  assert.equal(c.contexts.length, 2);
  assert.equal(c.contexts[0].closes, 1);
  assert.equal(mics[1].track.stops, 0);
  c.nodes[1].feed(new Float32Array([0.75]));
  assert.equal(c.events.at(-1).peak, 0.75);
  await c.stop();
  assert.equal(mics[1].track.stops, 1);
});

test("a broken worklet port still releases the microphone and the audio session", async () => {
  const mic = microphone(), session = { type: "ambient" };
  const c = page({ audioSession: session, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  c.nodes[0].port.postMessage = () => { throw Error("port closed"); };
  await c.stop();
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.equal(session.type, "ambient");
  assert.equal(c.contexts[0].suspends, 1);
  assert.equal(c.contexts[0].state, "suspended");
  assert.deepEqual(c.types(), ["started", "stopped", "closed"]);
});

// KeyboardMicHold: a drained dictation may keep its microphone open for the next one.
function heldPage(mics) {
  let requests = 0;
  const c = page({ worklet: async () => {}, getUserMedia: () => mics[requests++].media });
  return { c, requests: () => requests };
}

async function dictate(c, holdMs = 0) {
  await c.start();
  c.nodes.at(-1).feed(new Float32Array(128));
  await c.stop(holdMs);
  await settle();
}

test("a hold parks the live graph without PCM, disconnect, port close, suspend, track stop or session restore", async () => {
  const session = { type: "auto" };
  const mic = microphone();
  const c = page({
    audioSession: session, worklet: async () => {}, getUserMedia: () => mic.media,
  });
  await c.start();
  const context = c.contexts[0];
  const node = c.nodes[0];
  const source = context.sources[0];
  assert.equal(node.connects, 0, "the 0-output worklet node is not connected to the destination");
  node.feed(new Float32Array(128).fill(0.25));
  await c.stop(60000);
  await settle();
  assert.equal(session.type, "play-and-record", "the audio session stays active while parked");
  assert.equal(mic.track.stops, 0);
  assert.equal(context.suspends, 0);
  assert.equal(context.state, "running");
  assert.equal(node.closed, undefined);
  assert.equal(node.disconnects, 0);
  assert.equal(source.disconnects, 0);
  assert.deepEqual(c.types().slice(-2), ["stopped", "held"]);
  assert.equal(c.events.at(-2).holding, true);
  assert.equal(c.events.at(-1).ms, 60000);
  const before = c.events.length;
  // Silent parked worklet keeps feeding its ring without posting PCM over the bridge.
  for (let i = 0; i < 40; i++) node.feed(new Float32Array(128).fill(0.5));
  assert.equal(c.events.length, before, "no PCM crosses the bridge while parked");
  assert.equal(node.closed, undefined);
  await c.stop(0);
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.equal(session.type, "auto");
  assert.equal(context.suspends, 1);
  assert.equal(context.state, "suspended");
  assert.equal(node.closed, true);
  assert.equal(node.disconnects, 1);
  assert.equal(source.disconnects, 1);
});

test("warm arm delivers the 200 ms ring as pre-roll with the new capture id, then batches 256 samples", async () => {
  const session = { type: "auto" };
  const mics = [microphone(), microphone("unused")];
  let requests = 0;
  const c = page({
    audioSession: session, worklet: async () => {}, getUserMedia: () => mics[requests++].media,
  });
  await c.start();
  await c.stop(60000);
  const node = c.nodes[0];
  assert.equal(c.contexts[0].state, "running");
  assert.equal(session.type, "play-and-record");
  const pcmBefore = c.events.filter(e => e.type === "pcm").length;
  // 4096 samples while parked: ring holds the last 3200 (200 ms at 16 kHz).
  for (let i = 0; i < 10; i++) node.feed(new Float32Array(128).fill(-0.25));
  for (let i = 0; i < 22; i++) node.feed(new Float32Array(128).fill(0.5));
  assert.equal(c.events.filter(e => e.type === "pcm").length, pcmBefore, "still nothing while parked");
  await c.start();
  assert.equal(requests, 1, "warm arm opens no new microphone");
  assert.equal(c.nodes.length, 1, "same AudioWorkletNode survives the hold");
  assert.equal(c.contexts.length, 1);
  const released = c.events.find(e => e.type === "released" && e.reason === "next dictation");
  assert.ok(released);
  const started = c.events.filter(e => e.type === "started").at(-1);
  assert.equal(started.held, true);
  assert.equal(started.capture, 2);
  const pre = c.events.filter(e => e.type === "pcm" && e.capture === 2)[0];
  const preSamples = Buffer.from(pre.data, "base64");
  assert.equal(preSamples.length / 2, 3200, "exactly 200 ms at 16 kHz");
  assert.equal(preSamples.readInt16LE(0), -8192, "oldest ring start kept");
  assert.equal(preSamples.readInt16LE(384 * 2), 16383, "newer audio follows in order");
  assert.equal(preSamples.readInt16LE(3199 * 2), 16383);
  await c.stop(60000);
  // Feed 4 more quanta after the next park/arm; live batches are 256 samples.
  await c.start();
  const tap = c.nodes[0];
  tap.feed(new Float32Array(128).fill(0.25));
  tap.feed(new Float32Array(128).fill(0.25));
  tap.feed(new Float32Array(128).fill(0.25));
  const live = c.events.filter(e => e.type === "pcm" && e.capture === 3);
  assert.deepEqual(live.map(e => Buffer.from(e.data, "base64").length / 2), [128, 256]);
  await c.stop(0);
  c.release("done");
  await settle();
});

test("AirPods HFP avoidance: builtInFallback asks for the iPhone deviceId with processing off from the first call", async () => {
  const requested = [];
  const phone = microphone("iPhone"), airpods = microphone("AirPods");
  const c = page({
    enumerateDevices: async () => [
      { kind: "audioinput", label: "AirPods", deviceId: "airpods" },
      { kind: "audioinput", label: "iPhone Microphone", deviceId: "phone" },
    ],
    getUserMedia: async ({ audio }) => {
      requested.push(audio);
      return audio.deviceId?.exact === "phone" ? phone.media : airpods.media;
    },
  });
  c.prepare();
  await settle();
  await c.start(true);
  assert.equal(requested.length, 1);
  assert.equal(requested[0].deviceId.exact, "phone");
  assert.equal(requested[0].echoCancellation, false);
  assert.equal(requested[0].noiseSuppression, false);
  assert.equal(requested[0].autoGainControl, false);
  assert.equal(c.events.find(e => e.type === "started").device, "iPhone");
  assert.equal(airpods.track.stops, 0);
  await c.stop(0);
  await settle();
});

test("AirPods HFP avoidance: labels revealed after permission replace AirPods with the iPhone and learn the id", async () => {
  const requested = [];
  const airpods = microphone("AirPods"), phone = microphone("iPhone");
  let reads = 0;
  const c = page({
    enumerateDevices: async () => ++reads === 1 ? [] : [
      { kind: "audioinput", label: "AirPods", deviceId: "airpods" },
      { kind: "audioinput", label: "iPhone Microphone", deviceId: "phone" },
    ],
    getUserMedia: async ({ audio }) => {
      requested.push(audio);
      return audio.deviceId?.exact === "phone" ? phone.media : airpods.media;
    },
  });
  c.prepare();
  await settle();
  assert.equal(reads, 1);
  await c.start(true);
  assert.equal(requested.length, 2);
  assert.equal(requested[0].deviceId, undefined, "before permission only the default route is known");
  assert.equal(requested[1].deviceId.exact, "phone");
  assert.equal(requested[1].echoCancellation, false);
  assert.equal(airpods.track.stops, 1, "the accidental AirPods capture is released at once");
  assert.equal(c.events.find(e => e.type === "started").device, "iPhone");
  await c.stop(0);
  await settle();
  await c.start(true);
  assert.equal(requested[2].deviceId.exact, "phone", "the learned built-in id is used on the first request");
  await c.stop(0);
  await settle();
});

test("a held microphone is the next start's, without opening it again", async () => {
  const mics = [microphone(), microphone("second")];
  const { c, requests } = heldPage(mics);
  await dictate(c, 45000);
  assert.equal(mics[0].track.stops, 0);
  assert.deepEqual(c.events.filter(e => e.type === "held").map(e => e.ms), [45000]);
  await c.start();
  assert.equal(requests(), 1);
  const started = c.events.find(e => e.type === "started" && e.capture === 2);
  assert.equal(started.held, true);
  assert.equal(c.events.filter(e => e.type === "released").at(-1).reason, "next dictation");
  c.nodes.at(-1).feed(new Float32Array(128));
  await c.stop();
  await settle();
  assert.equal(mics[0].track.stops, 1);
  assert.equal(c.events.filter(e => e.type === "held").length, 1);
});

test("a held microphone closes on a stop with nothing running, a mute, an end, the time and when asked", async () => {
  for (const ending of ["stop", "muted", "ended", "time", "asked"]) {
    const mics = [microphone()];
    const { c } = heldPage(mics);
    await dictate(c, ending === "time" ? 20 : 45000);
    const track = mics[0].track;
    assert.equal(track.stops, 0, ending);
    if (ending === "stop") await c.stop();
    if (ending === "muted") { track.muted = true; track.onmute(); }
    if (ending === "ended") { track.readyState = "ended"; track.onended(); }
    if (ending === "time") await new Promise(resolve => setTimeout(resolve, 40));
    if (ending === "asked") c.release("asked");
    assert.equal(track.stops, 1, ending);
    assert.deepEqual(c.events.filter(e => e.type === "released").map(e => e.reason), [ending], ending);
    // Closed once: nothing else to release.
    await c.stop();
    assert.equal(track.stops, 1, ending);
  }
});

test("a start for another input or a muted held track opens the microphone again", async () => {
  for (const reason of ["input", "muted"]) {
    const mics = [microphone(), microphone("other")];
    const { c, requests } = heldPage(mics);
    await dictate(c, 45000);
    if (reason === "muted") mics[0].track.muted = true;
    await c.start(false, reason === "input" ? "Car" : "");
    assert.equal(requests(), 2, reason);
    assert.equal(mics[0].track.stops, 1, reason);
    assert.equal(c.events.filter(e => e.type === "started").at(-1).held, false, reason);
    await c.stop();
    await settle();
    assert.equal(mics[1].track.stops, 1, reason);
  }
});

test("without a hold time the microphone closes and restores the session", async () => {
  const fallback = [microphone()];
  let requests = 0;
  const c = page({ getUserMedia: () => fallback[requests++].media });
  await c.start();
  await c.stop(0);
  await settle();
  assert.equal(fallback[0].track.stops, 1);
  assert.equal(c.events.some(e => e.type === "held"), false);

  const mics = [microphone()];
  const held = heldPage(mics);
  await dictate(held.c);
  assert.equal(mics[0].track.stops, 1);
  assert.equal(held.c.events.some(e => e.type === "held"), false);
});

test("typing during the final audio flush cancels the hold without dropping speech", async () => {
  const mics = [microphone()];
  const { c } = heldPage(mics);
  await c.start();
  c.nodes[0].feed(new Float32Array(128).fill(0.25));
  const stopping = c.stop(45000);
  c.release("typing");
  await stopping;
  await settle();
  assert.deepEqual(c.types(), ["started", "pcm", "stopped", "closed"]);
  assert.equal(mics[0].track.stops, 1);
});

test("a second dictation takes the parked microphone from its first quantum without suspending", async () => {
  const mics = [microphone(), microphone("second")];
  let requests = 0;
  const c = page({ worklet: async () => {}, getUserMedia: () => mics[requests++].media });
  await c.start();
  c.nodes[0].feed(new Float32Array(128).fill(0.25));
  await c.stop(45000);
  assert.equal(c.contexts[0].suspends, 0, "a hold never suspends the audio graph");
  assert.equal(c.contexts[0].state, "running");
  assert.equal(mics[0].track.stops, 0);
  await c.start();
  assert.equal(requests, 1, "no second getUserMedia");
  assert.equal(c.events.filter(e => e.type === "started").at(-1).held, true);
  c.nodes.at(-1).feed(new Float32Array(128).fill(0.5));
  const second = c.events.filter(e => e.type === "pcm" && e.capture === 2);
  assert.deepEqual(second.map(e => e.peak), [0.5]);
  await settle();
  assert.equal(c.contexts[0].state, "running", "the parked graph never suspends");
  assert.equal(mics[0].track.stops, 0);
  await c.stop();
  await settle();
  assert.equal(mics[0].track.stops, 1);
});

test("an interruption ending the held microphone mid second dictation reopens the same input", async () => {
  const held = microphone("phone"), again = microphone("phone");
  const asked = [];
  let requests = 0;
  const c = page({ worklet: async () => {}, getUserMedia: (constraints) => { asked.push(constraints); return [held, again][requests++].media; } });
  await dictate(c, 45000);
  await c.start();
  held.track.readyState = "ended";
  held.track.onended();
  assert.equal(c.events.at(-1).type, "state");
  assert.equal(c.events.at(-1).ended, true);
  c.tick();
  await settle();
  assert.equal(requests, 2);
  assert.equal(asked[1].audio.deviceId.ideal, "phone");
  c.nodes.at(-1).feed(new Float32Array(128).fill(0.5));
  assert.equal(c.events.filter(e => e.type === "pcm" && e.capture === 2).at(-1).peak, 0.5);
  assert.equal(c.events.filter(e => e.type === "error").length, 0);
  await c.stop();
  await settle();
  assert.equal(again.track.stops, 1);
});

test("the debug keyboard plays a fresh sentence on the same held stream for each tap", async () => {
  const swift = readFileSync(new URL("../HEXShared/DebugAudioInput.swift", import.meta.url), "utf8");
  const input = swift.split('return """')[1].split('"""')[0].replace("\\(audio)", "YQ==");
  const c = page({ getUserMedia: assert.fail, worklet: async () => {} });
  const mic = microphone();
  let starts = 0, stops = 0;
  Object.assign(c.AudioContext.prototype, {
    createMediaStreamDestination() { return { stream: mic.media }; },
    createBufferSource() {
      return { connect() {}, start() { starts++; }, stop() { stops++; }, disconnect() {} };
    },
    async decodeAudioData() { return {}; },
  });

  c.evaluate(input);
  await c.start();
  assert.equal(starts, 1);
  const holding = c.stop(60_000);
  c.nodes[0].feed(new Float32Array(128));
  await holding;
  try {
    assert.equal(c.events.at(-1).type, "held");
    const count = c.contexts.length;
    c.evaluate(input);
    await c.start();
    assert.equal(c.events.at(-1).held, true);
    assert.equal(starts, 2);
    assert.equal(stops, 1);
    assert.equal(c.contexts.length, count);
    assert.equal(mic.track.stops, 0);
  } finally {
    const closing = c.stop();
    c.nodes[0].feed(new Float32Array(128));
    await closing;
    await settle();
  }
  assert.equal(mic.track.stops, 1);
});

test("a cold context stuck at the music handoff recovers on the original track", async () => {
  const mic = microphone(), delayed = deferred(), session = { type: "auto" };
  let opens = 0, resumes = 0;
  const c = page({
    audioSession: session,
    getUserMedia: () => { opens++; return mic.media; },
    resume: () => ++resumes === 1 ? delayed.promise : Promise.resolve(),
    worklet: async () => {},
  });
  const opening = c.start();
  let timeout;
  try {
    await Promise.race([opening, new Promise(resolve => { timeout = setTimeout(resolve, 750); })]);
    assert.deepEqual(c.types(), ["started"]);
    assert.equal(opens, 1);
    assert.equal(mic.track.stops, 0);
    assert.equal(c.contexts[0].closes, 1);
    c.nodes[0].feed(new Float32Array([0.25, -0.5]));
    assert.equal(c.events.at(-1).peak, 0.5);
    assert.equal(c.events.at(-1).capture, 1);
  } finally {
    clearTimeout(timeout);
    delayed.resolve();
    await opening;
    await c.stop();
  }
  assert.equal(mic.track.stops, 1);
  assert.equal(session.type, "auto");
  assert.deepEqual(c.types(), ["started", "pcm", "stopped"]);
});

test("a worklet slower than 200 ms but ready before the microphone opens is used and holds", async () => {
  const mic = microphone();
  const c = page({
    worklet: () => new Promise((resolve) => setTimeout(resolve, 300)),
    getUserMedia: () => new Promise((resolve) => setTimeout(() => resolve(mic.media), 400)),
  });
  await c.start();
  assert.equal(c.nodes.length, 1, "the worklet, not the script processor fallback");
  assert.equal(c.events.at(-1).worklet, true);
  const stop = c.stop(45_000);
  c.nodes[0].feed(new Float32Array(128));
  await stop;
  await settle();
  assert.equal(mic.track.stops, 0, "the drained graph keeps the microphone for the next dictation");
  assert.deepEqual(c.types().filter(t => t !== "pcm"), ["started", "stopped", "held"]);
  c.release("done");
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.deepEqual(c.types().filter(t => t !== "pcm"), ["started", "stopped", "held", "released", "closed"]);
});

test("missing mediaDevices reports Lockdown Mode without breaking page setup", async () => {
  const c = page({ mediaDevices: false });
  assert.deepEqual(c.capabilities.map(({ mic, audio }) => ({ mic, audio })), [{ mic: false, audio: true }]);
  c.prepare();
  await settle();
  await c.start();
  await settle();
  assert.deepEqual(c.types(), ["error", "closed"]);
  assert.match(c.events[0].message, /^LockdownModeError/);
});

test("disabled Web Audio reports Lockdown Mode", async () => {
  const c = page({ audioContext: false, getUserMedia: async () => microphone().media });
  assert.deepEqual(c.capabilities.map(({ mic, audio }) => ({ mic, audio })), [{ mic: true, audio: false }]);
  await c.start();
  assert.deepEqual(c.types(), ["error", "closed"]);
  assert.match(c.events[0].message, /^LockdownModeError/);
});

test("a WebKit lockdown error from getUserMedia becomes a LockdownModeError", async () => {
  const c = page({
    getUserMedia: async () => {
      throw Object.assign(new Error("Lockdown Mode is enabled"), { name: "SecurityError" });
    },
  });
  await c.start();
  await settle();
  assert.deepEqual(c.types(), ["error", "closed"]);
  assert.match(c.events[0].message, /^LockdownModeError/);
});

test("an AudioWorklet blocked by Lockdown Mode reports LockdownModeError and releases the microphone", async () => {
  const mic = microphone();
  const c = page({
    worklet: async () => {
      throw Object.assign(new Error("AudioWorklet is disabled in Lockdown Mode"), { name: "SecurityError" });
    },
    getUserMedia: () => mic.media,
  });
  await c.start();
  await settle();
  assert.equal(mic.track.stops, 1);
  assert.deepEqual(c.types(), ["error", "closed"]);
  assert.match(c.events[0].message, /^LockdownModeError/);
});

test("an ordinary microphone denial is not reported as Lockdown Mode", async () => {
  const c = page({
    getUserMedia: async () => {
      throw Object.assign(new Error("denied"), { name: "NotAllowedError" });
    },
  });
  await c.start();
  await settle();
  assert.deepEqual(c.types(), ["error", "closed"]);
  assert.equal(c.events[0].message.startsWith("LockdownModeError"), false);
  assert.match(c.events[0].message, /^NotAllowedError/);
});

function feedBlocks(tap, samples, size = 128) {
  for (let offset = 0; offset < samples.length; offset += size) {
    const block = new Float32Array(size);
    const count = Math.min(size, samples.length - offset);
    block.set(samples.subarray(offset, offset + count));
    tap.feed(block);
  }
}

function decodedPCM(c) {
  const chunks = c.events.filter(e => e.type === "pcm").map(e => Buffer.from(e.data, "base64"));
  const all = Buffer.concat(chunks);
  const samples = Array.from({ length: all.length / 2 }, (_, i) => all.readInt16LE(i * 2));
  return { chunks, all, samples };
}

function sine(rate, hz, frames, amplitude = 0.5) {
  const samples = new Float32Array(frames);
  for (let i = 0; i < frames; i++) {
    samples[i] = amplitude * Math.sin((2 * Math.PI * hz * i) / rate);
  }
  return samples;
}

test("48 kHz worklet decimates cleanly to 16 kHz with the tone and peak kept", async () => {
  const mic = microphone();
  const c = page({ sampleRate: 48000, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  const started = c.events.find(e => e.type === "started");
  assert.equal(started.rate, 16000, "the bridge reports the decimated output rate");
  assert.equal(started.worklet, true);
  // 0.128 s at 48 kHz = 6144 input frames -> 2048 frames at 16 kHz.
  feedBlocks(c.nodes[0], sine(48000, 1000, 6144, 0.5), 128);
  await c.stop();
  await settle();
  const { chunks, samples } = decodedPCM(c);
  assert.equal(samples.length, 2048, "3:1 decimation keeps the exact duration");
  const middle = samples.slice(200, samples.length - 200);
  const rms = Math.sqrt(middle.reduce((sum, value) => sum + value * value, 0) / middle.length);
  assert.ok(Math.abs(rms - (0.5 * 32768) / Math.SQRT2) < 700, `1 kHz RMS kept (${rms})`);
  const peak = Math.max(...samples.map(value => Math.abs(value)));
  assert.ok(peak > 14000 && peak < 18000, `half-scale peak kept without clipping (${peak})`);
  let rising = 0;
  for (let i = 202; i < samples.length - 200; i++) {
    if (samples[i - 1] < 0 && samples[i] >= 0) rising++;
  }
  const frequency = rising / (middle.length / 16000);
  assert.ok(Math.abs(frequency - 1000) < 25, `1 kHz stays 1 kHz (${frequency})`);
  assert.ok(chunks.length <= 10, `16 kHz chunks are batched in 256-sample chunks, not 48 kHz ones (${chunks.length})`);
  assert.ok(chunks.slice(1).every(chunk => chunk.length <= 512), "later chunks stay 256 samples (512 bytes)");
});

test("48 kHz worklet refuses 10 kHz aliases before the 3:1 decimation", async () => {
  const mic = microphone();
  const c = page({ sampleRate: 48000, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  feedBlocks(c.nodes[0], sine(48000, 10000, 6144, 0.5), 128);
  await c.stop();
  await settle();
  const { samples } = decodedPCM(c);
  assert.equal(samples.length, 2048);
  const middle = samples.slice(200, samples.length - 200);
  const rms = Math.sqrt(middle.reduce((sum, value) => sum + value * value, 0) / middle.length);
  assert.ok(rms < 100, `10 kHz is filtered instead of aliasing (${rms})`);
});

test("32 kHz worklet decimates 2:1 to 16 kHz", async () => {
  const mic = microphone();
  const c = page({ sampleRate: 32000, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  assert.equal(c.events.find(e => e.type === "started").rate, 16000);
  feedBlocks(c.nodes[0], sine(32000, 1000, 4096, 0.5), 128);
  await c.stop();
  await settle();
  const { samples } = decodedPCM(c);
  assert.equal(samples.length, 2048, "4096 frames at 32 kHz -> 2048 at 16 kHz");
  const middle = samples.slice(200, samples.length - 200);
  const rms = Math.sqrt(middle.reduce((sum, value) => sum + value * value, 0) / middle.length);
  assert.ok(Math.abs(rms - (0.5 * 32768) / Math.SQRT2) < 700, `1 kHz RMS kept (${rms})`);
});

test("44.1 kHz worklet stays pass-through for the Swift resampler fallback", async () => {
  const mic = microphone();
  const c = page({ sampleRate: 44100, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  const started = c.events.find(e => e.type === "started");
  assert.equal(started.rate, 44100, "an odd rate is not decimated in the worklet");
  feedBlocks(c.nodes[0], sine(44100, 1000, 1536, 0.5), 128);
  await c.stop();
  await settle();
  const { samples } = decodedPCM(c);
  assert.equal(samples.length, 1536, "every input frame reaches the Swift resampler");
  const middle = samples.slice(100, samples.length - 100);
  const rms = Math.sqrt(middle.reduce((sum, value) => sum + value * value, 0) / middle.length);
  assert.ok(Math.abs(rms - (0.5 * 32768) / Math.SQRT2) < 700, `pass-through keeps the tone (${rms})`);
});

test("decimated worklet still wakes immediately for the first non-silent quantum", async () => {
  const mic = microphone();
  const c = page({ sampleRate: 48000, worklet: async () => {}, getUserMedia: () => mic.media });
  await c.start();
  const tap = c.nodes[0];
  const silence = new Float32Array(128);
  tap.feed(silence);
  for (let i = 0; i < 3; i++) tap.feed(silence);
  assert.equal(c.events.filter(e => e.type === "pcm").length, 1, "silence stays batched");
  tap.feed(new Float32Array(128).fill(0.5));
  const pcm = c.events.filter(e => e.type === "pcm");
  assert.equal(pcm.length, 3, "the silence batch flushes, then the first signal quantum");
  assert.deepEqual(pcm.slice(0, 2).map(e => e.peak), [0, 0]);
  assert.ok(pcm[2].peak > 0.45 && pcm[2].peak <= 0.55, `peak kept at the first signal (${pcm[2].peak})`);
  await c.stop();
  await settle();
});
