import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const source = readFileSync(new URL("../TellKeyboard/WebCapture.swift", import.meta.url), "utf8");
const script = source.split("<script>")[1].split("</script>")[0];
const settle = () => new Promise((resolve) => setImmediate(resolve));

function deferred() {
  let resolve;
  const promise = new Promise((finish) => { resolve = finish; });
  return { promise, resolve };
}

function microphone(deviceId = "mic") {
  const track = {
    label: deviceId,
    stops: 0,
    stop() { this.stops++; },
    getSettings: () => ({ deviceId }),
  };
  const media = {
    getTracks: () => [track],
    getAudioTracks: () => [track],
  };
  return { track, media };
}

function page({ getUserMedia, enumerateDevices = async () => [], resume = async () => {} }) {
  const events = [];
  const contexts = [];
  class AudioContext {
    state = "running";
    sampleRate = 48000;
    destination = {};
    processor = { connect() {}, disconnect() {} };
    closed = false;
    constructor() { contexts.push(this); }
    resume = resume;
    async close() { this.closed = true; this.state = "closed"; }
    createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
    createScriptProcessor() { return this.processor; }
  }
  const program = runInNewContext(script + "\n({ tellStart, tellStop });", {
    navigator: { mediaDevices: { getUserMedia, enumerateDevices } },
    AudioContext,
    btoa,
    webkit: { messageHandlers: { tell: { postMessage: (message) => events.push(message) } } },
  });
  return { events, contexts, ...program };
}

test("loads without asking for the microphone", () => {
  let requests = 0;
  const capture = page({ getUserMedia: async () => { requests++; } });
  capture.tellStop();
  assert.equal(requests, 0);
  assert.deepEqual(capture.events, []);
});

test("stop releases the track and audio context before reporting completion", async () => {
  const { track, media } = microphone();
  const capture = page({ getUserMedia: async () => media });
  await capture.tellStart(false);
  const context = capture.contexts[0];
  context.processor.onaudioprocess({
    inputBuffer: { getChannelData: () => new Float32Array([0.5, -0.5]) },
  });
  capture.tellStop();
  capture.tellStop();
  context.processor.onaudioprocess({});
  assert.equal(track.stops, 1);
  assert.equal(context.closed, true);
  assert.deepEqual(capture.events.map(({ type }) => type), ["started", "pcm", "stopped"]);
});

test("stop invalidates a pending permission grant, even when capture already restarted", async () => {
  const delayed = deferred();
  const late = microphone("late");
  const next = microphone("next");
  let requests = 0;
  const capture = page({ getUserMedia: () => ++requests === 1 ? delayed.promise : next.media });
  const opening = capture.tellStart(false);
  capture.tellStop();
  await capture.tellStart(false);
  delayed.resolve(late.media);
  await opening;
  assert.equal(late.track.stops, 1);
  assert.equal(next.track.stops, 0);
  assert.deepEqual(capture.events.map(({ type }) => type), ["stopped", "started"]);
  capture.tellStop();
  assert.equal(next.track.stops, 1);
});

test("stop closes the microphone while the audio context is still resuming", async () => {
  const { track, media } = microphone();
  const gate = deferred();
  const capture = page({ getUserMedia: async () => media, resume: () => gate.promise });
  const opening = capture.tellStart(false);
  await settle();
  capture.tellStop();
  assert.equal(track.stops, 1);
  assert.equal(capture.contexts[0].closed, true);
  gate.resolve();
  await opening;
  assert.deepEqual(capture.events.map(({ type }) => type), ["stopped"]);
});

test("stop cancels input selection while waiting for route labels", async () => {
  const { track, media } = microphone();
  const labels = deferred();
  let reads = 0;
  let requests = 0;
  const capture = page({
    getUserMedia: async () => { requests++; return media; },
    enumerateDevices: () => ++reads === 1 ? [] : labels.promise,
  });
  const opening = capture.tellStart(true);
  await settle();
  assert.equal(reads, 2);
  capture.tellStop();
  assert.equal(track.stops, 1);
  labels.resolve([{ kind: "audioinput", label: "iPhone", deviceId: "phone" }]);
  await opening;
  assert.equal(requests, 1);
  assert.deepEqual(capture.events.map(({ type }) => type), ["stopped"]);
});

test("system interruption releases all tracks with no automatic restart", async () => {
  for (const interruption of ["ended", "mute", "context"]) {
    const { track, media } = microphone();
    let requests = 0;
    const capture = page({ getUserMedia: async () => { requests++; return media; } });
    await capture.tellStart(false);
    const context = capture.contexts[0];
    if (interruption === "context") {
      context.state = "interrupted";
      context.onstatechange();
    } else {
      track[`on${interruption}`]();
    }
    assert.equal(track.stops, 1);
    assert.equal(context.closed, true);
    assert.equal(requests, 1);
    assert.deepEqual(capture.events.map(({ type }) => type), ["started", "error"]);
  }
});

test("setup failure stops media already acquired", async () => {
  const { track, media } = microphone();
  const capture = page({
    getUserMedia: async () => media,
    resume: async () => { throw new Error("audio unavailable"); },
  });
  await capture.tellStart(false);
  assert.equal(track.stops, 1);
  assert.equal(capture.contexts[0].closed, true);
  assert.deepEqual(capture.events.map(({ type }) => type), ["error"]);
});
