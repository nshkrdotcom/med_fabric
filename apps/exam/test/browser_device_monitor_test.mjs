import test from "node:test";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import vm from "node:vm";

const source = await readFile(new URL("../priv/static/exam.js", import.meta.url), "utf8");
const imports = source.match(/^import .*;$/gm);
assert.deepEqual(imports, [
  'import {Socket} from "/assets/phoenix.mjs";',
  'import {LiveSocket} from "/assets/phoenix_live_view.esm.js";',
  'import {BrowserAcquisition} from "/assets/acquisition.js";'
]);

function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return {promise, resolve, reject};
}

class Clock {
  now = 0;
  id = 0;
  timers = new Map();
  set(callback, delay) {
    const id = ++this.id;
    this.timers.set(id, {callback, at: this.now + delay});
    return id;
  }
  async flush() { for (let n = 0; n < 60; n++) await Promise.resolve(); }
  async advance(ms) {
    const end = this.now + ms;
    for (let count = 0; count < 10000; count++) {
      await this.flush();
      const next = [...this.timers].sort((a, b) => a[1].at - b[1].at)[0];
      if (!next || next[1].at > end) { this.now = end; await this.flush(); return; }
      const [id, timer] = next;
      this.now = timer.at;
      this.timers.delete(id);
      timer.callback();
    }
    assert.fail("unbounded timer loop");
  }
}

// Execute the actual entry module, substituting only its three browser imports.
// The original LiveSocket construction supplies the hook under test; none of
// its methods or shared ICE helpers are extracted, replaced or reimplemented.
function harness(options = {}) {
  const clock = new Clock(), peers = [], requests = [], phases = new Map();
  const button = {}, audio = {srcObject: null, plays: 0, play() { this.plays++; return Promise.resolve(); }};
  const output = {textContent: ""};
  const el = {
    dataset: {endpoint: "/encounters/e/acquisitions/a/preview", encounter: "e /"},
    querySelector: selector => ({button, audio, output})[selector]
  };
  let hooks, activePosts = 0, maxPosts = 0;
  const phase = (name, peer, value) => {
    if (!options.holdPhase?.(name, peer.number)) return Promise.resolve(value);
    const gate = deferred();
    phases.set(`${name}-${peer.number}`, gate);
    return gate.promise.then(() => value);
  };
  class Peer {
    constructor(config) {
      this.config = config;
      this.number = peers.push(this);
      this.closed = 0;
      this.transceivers = [];
      this.listeners = new Map();
      this.localCalls = 0;
      this.remoteCalls = 0;
      this.iceGatheringState = options.gathering ? "gathering" : "complete";
    }
    addTransceiver(kind, opts) { this.transceivers.push({kind, ...opts}); }
    createOffer() { return phase("offer", this, {type: "offer", sdp: `local-${this.number}`}); }
    async setLocalDescription(description) {
      this.localCalls++;
      await phase("local", this);
      this.localDescription = description;
    }
    async setRemoteDescription(description) {
      this.remoteCalls++;
      await phase("remote", this);
      this.remoteDescription = description;
    }
    addEventListener(name, fn) { this.listeners.set(name, fn); }
    removeEventListener(name, fn) { if (this.listeners.get(name) === fn) this.listeners.delete(name); }
    close() { this.closed++; }
  }
  const fetch = (url, init = {}) => {
    const body = init.body ? JSON.parse(init.body) : null;
    const operation = body?.operation || "config";
    const number = requests.filter(item => item.operation === operation).length + 1;
    const pending = deferred();
    const ignoreAbort = options.ignoreAbort?.(operation, number);
    const heldBody = options.holdBody?.(operation, number);
    let bodyWait, value, failure, finished = false;
    const request = {url, init, body, operation, number, at: clock.now, aborted: false};
    requests.push(request);
    if (body) maxPosts = Math.max(maxPosts, ++activePosts);
    const finish = () => {
      if (finished) return;
      finished = true;
      if (body) activePosts--;
      init.signal?.removeEventListener("abort", abort);
    };
    request.reject = (error = new Error("transport failed")) => {
      failure = error;
      if (bodyWait) bodyWait.reject(error); else pending.reject(error);
      finish();
    };
    request.resolve = result => {
      value = result;
      if (bodyWait) { bodyWait.resolve(value); finish(); return; }
      pending.resolve({ok: true, json: () => {
        if (failure) return Promise.reject(failure);
        if (heldBody) { bodyWait = deferred(); return bodyWait.promise; }
        finish();
        return Promise.resolve(value);
      }});
    };
    const abort = () => {
      request.aborted = true;
      if (!ignoreAbort) request.reject(new Error("aborted"));
    };
    init.signal?.addEventListener("abort", abort, {once: true});
    if (init.signal?.aborted) abort();
    if (!options.hold?.(operation, number)) {
      request.resolve(options.value?.(operation, number) ||
        (operation === "config" ? {iceServers: []} : operation === "offer" ?
          {sdp: `remote-${number}`} : {state: operation === "close" ? "closed" : "connected"}));
    }
    return pending.promise;
  };
  const context = vm.createContext({
    AbortController, performance: {now: () => clock.now}, fetch, RTCPeerConnection: Peer,
    MediaStream: class { constructor(tracks) { this.tracks = tracks; } },
    document: {querySelector: selector => {
      assert.equal(selector, 'meta[name="csrf-token"]');
      return {content: "test-csrf"};
    }},
    setTimeout: (fn, ms) => clock.set(fn, ms), clearTimeout: id => clock.timers.delete(id),
    setInterval: () => assert.fail("DeviceMonitor must not enqueue interval requests"),
    clearInterval: () => assert.fail("unexpected interval ownership"),
    Socket: class {}, BrowserAcquisition: class {},
    LiveSocket: class {
      constructor(path, _socket, config) { assert.equal(path, "/live"); hooks = config.hooks; }
      connect() {}
    }
  });
  vm.runInContext('"use strict";\n' + source.replace(/^import .*;\n/gm, ""), context, {filename: "exam.js"});
  const hook = {el};
  hooks.DeviceMonitor.mounted.call(hook);
  return {
    clock, peers, requests, phases, button, audio, output, el,
    connect: () => button.onclick?.(),
    destroy: () => hooks.DeviceMonitor.destroyed.call(hook),
    posts: operation => requests.filter(item => item.operation === operation),
    maxPosts: () => maxPosts
  };
}

test("monitor keeps authenticated wire fields and independent completion-driven cadences", async () => {
  const h = harness({hold: (op, n) => op === "renew" && n === 1});
  await h.connect();
  assert.equal(h.requests[0].url, "/encounters/e%20%2F/ice");
  assert.equal(h.requests[0].init.cache, "no-store");
  const offer = h.posts("offer")[0];
  assert.deepEqual(offer.body, {operation: "offer", sdp: "local-1"});
  assert.equal(offer.url, h.el.dataset.endpoint);
  assert.equal(offer.init.headers["x-csrf-token"], "test-csrf");
  assert.deepEqual(h.peers[0].transceivers, [{kind: "audio", direction: "recvonly"}]);
  await h.clock.advance(10000);
  assert.equal(h.posts("renew").length, 1);
  await h.clock.advance(1000);
  h.posts("renew")[0].resolve({state: "connected"});
  await h.clock.flush();
  await h.clock.advance(9000);
  assert.equal(h.posts("renew").length, 1);
  await h.clock.advance(1000);
  assert.equal(h.posts("renew").length, 2);
  assert.equal(h.posts("renew")[1].at, 21000);
  assert.equal(h.maxPosts(), 1);
  h.destroy(); await h.clock.flush();
  assert.equal(h.clock.timers.size, 0);
  assert.deepEqual(h.posts("close")[0].body, {operation: "close"});
});

test("destroy cancels pending configuration and no late response can resurrect a peer", async () => {
  const h = harness({hold: op => op === "config", ignoreAbort: op => op === "config"});
  const click = h.button.onclick;
  const opening = h.connect(); await h.clock.flush();
  h.destroy(); await h.clock.flush();
  assert.equal(h.requests[0].aborted, true);
  assert.equal(h.button.onclick, null);
  h.requests[0].resolve({iceServers: []}); await opening;
  await click();
  assert.equal(h.peers.length, 0);
  assert.equal(h.posts("offer").length, 0);
  assert.equal(h.posts("close").length, 1);
  assert.equal(h.el.medExPeer, null);
  assert.equal(h.clock.timers.size, 0);
});

test("configuration deadline retires the monitor instead of retaining an unbounded fetch", async () => {
  const h = harness({hold: op => op === "config"});
  const opening = h.connect(); await h.clock.advance(5000); await opening;
  assert.equal(h.requests[0].aborted, true);
  assert.equal(h.peers.length, 0);
  assert.equal(h.output.textContent, "Preview unavailable");
  assert.equal(h.clock.timers.size, 0);
  h.destroy(); await h.clock.flush();
});

for (const phase of ["offer", "local", "remote"]) {
  for (const outcome of ["resolve", "reject"]) {
    test(`retired ${phase} ${outcome} cannot advance or close a replacement`, async () => {
      const h = harness({holdPhase: (name, number) => name === phase && number === 1});
      const first = h.connect(); await h.clock.flush();
      await h.connect();
      const replacement = h.peers[1];
      h.phases.get(`${phase}-1`)[outcome](new Error("retired native continuation"));
      await first; await h.clock.flush();
      assert.equal(h.peers[0].closed, 1);
      assert.equal(replacement.closed, 0);
      assert.equal(h.el.medExPeer, replacement);
      assert.equal(h.posts("offer").length, phase === "remote" ? 2 : 1);
      assert.equal(h.clock.timers.size, 2);
      h.peers[0].ontrack({track: "stale"});
      assert.equal(h.audio.srcObject, null);
      replacement.ontrack({track: "current"});
      assert.deepEqual([...h.audio.srcObject.tracks], ["current"]);
      h.destroy(); await h.clock.flush();
      assert.equal(h.clock.timers.size, 0);
    });
  }
}

test("ICE retirement removes its listener and original five-second deadline", async () => {
  const h = harness({gathering: true});
  const opening = h.connect(); await h.clock.flush();
  assert.equal(h.peers[0].listeners.size, 1);
  assert.equal(h.clock.timers.size, 1);
  h.destroy(); await opening; await h.clock.flush();
  assert.equal(h.peers[0].listeners.size, 0);
  assert.equal(h.peers[0].closed, 1);
  assert.equal(h.posts("offer").length, 0);
  assert.equal(h.clock.timers.size, 0);
});

test("ICE completion and deadline both release the gathering listener", async () => {
  for (const complete of [true, false]) {
    const h = harness({gathering: true});
    const opening = h.connect(); await h.clock.flush();
    if (complete) {
      h.peers[0].iceGatheringState = "complete";
      h.peers[0].listeners.get("icegatheringstatechange")();
    } else await h.clock.advance(5000);
    await opening;
    assert.equal(h.peers[0].listeners.size, 0);
    assert.equal(h.posts("offer").length, complete ? 1 : 0);
    assert.equal(h.peers[0].closed, complete ? 0 : 1);
    h.destroy(); await h.clock.flush();
    assert.equal(h.clock.timers.size, 0);
  }
});

test("destroy orders one bounded close after the dispatched offer settles", async () => {
  const h = harness({hold: op => op === "offer" || op === "close"});
  const opening = h.connect(); await h.clock.flush();
  h.destroy(); h.destroy(); await h.clock.flush();
  assert.equal(h.posts("offer")[0].aborted, false);
  assert.equal(h.posts("close").length, 0);
  assert.equal(h.peers[0].closed, 1);
  await h.clock.advance(10000); await opening;
  assert.equal(h.posts("offer")[0].aborted, true);
  assert.equal(h.posts("close").length, 1);
  assert.equal(h.peers[0].remoteCalls, 0);
  await h.clock.advance(12000);
  assert.equal(h.posts("close")[0].aborted, true);
  assert.equal(h.clock.timers.size, 0);
  assert.equal(h.maxPosts(), 1);
});

test("stale queued renewal is skipped and stale status failure cannot close its replacement", async () => {
  const h = harness({hold: (op, n) => op === "status" && n === 4});
  await h.connect(); await h.clock.advance(10000);
  assert.equal(h.posts("status").length, 4);
  assert.equal(h.posts("renew").length, 0);
  const replacing = h.connect(); await h.clock.flush();
  assert.equal(h.posts("offer").length, 1);
  h.posts("status")[3].reject(); await replacing;
  assert.equal(h.posts("renew").length, 0);
  assert.equal(h.posts("offer").length, 2);
  assert.equal(h.peers[1].closed, 0);
  assert.equal(h.el.medExPeer, h.peers[1]);
  assert.equal(h.output.textContent, "Connecting");
  assert.equal(h.maxPosts(), 1);
  h.destroy(); await h.clock.flush();
  assert.equal(h.clock.timers.size, 0);
});

test("stale renewal failure cannot close a replacement after its offer dispatches", async () => {
  const h = harness({hold: op => op === "renew"});
  await h.connect(); await h.clock.advance(10000);
  const replacing = h.connect(); await h.clock.flush();
  h.posts("renew")[0].reject(); await replacing;
  assert.equal(h.peers[1].closed, 0);
  assert.equal(h.el.medExPeer, h.peers[1]);
  assert.equal(h.output.textContent, "Connecting");
  h.destroy(); await h.clock.flush();
  assert.equal(h.clock.timers.size, 0);
});

for (const body of [false, true]) {
  test(`stalled status ${body ? "body" : "response"} cannot accumulate interval requests`, async () => {
    const h = harness({hold: op => !body && op === "status", holdBody: op => body && op === "status"});
    await h.connect(); await h.clock.advance(6000);
    assert.equal(h.posts("status").length, 1);
    assert.equal(h.posts("renew").length, 0);
    await h.clock.advance(1000);
    assert.equal(h.posts("status")[0].aborted, true);
    assert.equal(h.output.textContent, "Disconnected");
    assert.equal(h.peers[0].closed, 1);
    assert.equal(h.clock.timers.size, 0);
    await h.clock.advance(60000);
    assert.equal(h.posts("status").length, 1);
    assert.equal(h.posts("renew").length, 0);
    h.destroy(); await h.clock.flush();
    assert.equal(h.clock.timers.size, 0);
  });
}

test("source change retains exactly three automatic replacement attempts", async () => {
  const h = harness({value: op => op === "status" ? {state: "source_changed"} : undefined});
  await h.connect(); await h.clock.advance(8000);
  assert.equal(h.posts("offer").length, 4);
  assert.equal(h.peers.length, 4);
  assert.ok(h.peers.every(peer => peer.closed === 1));
  assert.equal(h.output.textContent, "Source changed");
  assert.equal(h.el.medExPeer, null);
  assert.equal(h.clock.timers.size, 0);
  h.destroy(); await h.clock.flush();
});

function talkbackHarness(options = {}) {
  const clock = new Clock(), peers = [], sent = [], phases = new Map();
  const button = {}, audio = {srcObject: null}, status = {textContent: ""};
  const input = {value: "", options: [], replaceChildren() {}, add() {}};
  const role = options.role || "clinician";
  const el = {
    dataset: {role, session: "session", encounter: "e", token: "token"},
    querySelector: selector => ({button, audio, '[role="status"]': status, '[data-input]': input})[selector]
  };
  const track = {stops: 0, stop() { this.stops++; }};
  const stream = {getAudioTracks: () => [track], getTracks: () => [track]};
  let hooks, channel, socket, serial = 0;
  const phase = (name, peer, value) => {
    if (!options.holdPhase?.(name, peer.number)) return Promise.resolve(value);
    const gate = deferred(); phases.set(`${name}-${peer.number}`, gate);
    return gate.promise.then(() => value);
  };
  class Peer {
    constructor() {
      this.number = peers.push(this); this.closed = 0;
      this.iceGatheringState = "complete"; this.connectionState = "new";
      this.signalingState = "stable";
    }
    addTrack() {}
    createOffer() { return phase("offer", this, {type: "offer", sdp: `local-${this.number}`}); }
    createAnswer() { return phase("answer", this, {type: "answer", sdp: `answer-${this.number}`}); }
    async setLocalDescription(description) {
      await phase("local", this);
      this.localDescription = description;
      this.signalingState = description.type === "offer" ? "have-local-offer" : "stable";
    }
    async setRemoteDescription(description) {
      await phase("remote", this);
      this.remoteDescription = description;
    }
    close() {
      this.closed++; this.connectionState = "closed";
      if (options.closeEvent) this.onconnectionstatechange?.();
    }
  }
  class Socket {
    constructor() { socket = this; this.disconnected = false; }
    connect() {}
    disconnect() { this.disconnected = true; }
    onError() {}
    onClose() {}
    channel(topic, params) {
      assert.equal(topic, "talkback:e");
      const handlers = new Map();
      const response = (grant, callbacks = new Map()) => {
        const reply = {receive(kind, callback) {
          callbacks.set(kind, callback);
          if (kind === "ok" && grant) queueMicrotask(() => callback(grant));
          return reply;
        }};
        return reply;
      };
      channel = {
        handlers, onError() {}, onClose() {},
        on: (name, callback) => handlers.set(name, callback),
        join: () => response({call_id: params.call_id, session: "session", nonce: params.nonce,
          purpose: "talkback", remaining_ms: 30000}),
        push: (event, fields) => {
          const callbacks = new Map();
          sent.push({event, fields, callbacks});
          return response(undefined, callbacks);
        }
      };
      return channel;
    }
  }
  const context = vm.createContext({
    AbortController, performance: {now: () => clock.now}, RTCPeerConnection: Peer, Socket,
    crypto: {randomUUID: () => `nonce-${++serial}`},
    fetch: async () => ({ok: true, json: async () => ({iceServers: []})}),
    navigator: {mediaDevices: {enumerateDevices: async () => [], getUserMedia: async () => stream}},
    document: {querySelector: () => ({content: "csrf"}), addEventListener() {}, removeEventListener() {}},
    window: {addEventListener() {}, removeEventListener() {}}, Option: class {},
    setTimeout: (fn, ms) => clock.set(fn, ms), clearTimeout: id => clock.timers.delete(id),
    BrowserAcquisition: class {}, LiveSocket: class {
      constructor(_path, _socket, config) { hooks = config.hooks; }
      connect() {}
    }
  });
  vm.runInContext('"use strict";\n' + source.replace(/^import .*;\n/gm, ""), context, {filename: "exam.js"});
  const hook = {el}; hooks.Talkback.mounted.call(hook);
  const emit = fields => channel.handlers.get("signal")({role: role === "patient" ? "clinician" : "patient", ...fields});
  return {
    hook, clock, peers, phases, sent, audio, button, track,
    join: () => button.onclick(),
    ready: id => emit({type: "ready", id}),
    offer: offer => emit({type: "offer", id: "remote", target: hook.call.id, offer, sdp: "remote-offer"}),
    answer: () => emit({type: "answer", id: hook.call.remote, target: hook.call.id,
      offer: hook.call.offer, sdp: "remote-answer"}),
    disconnected: () => socket.disconnected,
    destroy: () => hooks.Talkback.destroyed.call(hook)
  };
}

test("talkback old peer callbacks cannot close the replacement in the same call", async () => {
  const h = talkbackHarness({closeEvent: true});
  await h.join(); await h.ready("remote-1");
  const call = h.hook.call, old = h.peers[0];
  await h.ready("remote-2");
  const current = h.peers[1];
  old.connectionState = "failed"; old.onconnectionstatechange();
  old.ontrack({streams: ["stale-stream"]});
  assert.equal(h.hook.call, call);
  assert.equal(call.peer, current);
  assert.equal(old.closed, 1);
  assert.equal(current.closed, 0);
  assert.equal(h.audio.srcObject, null);
  current.ontrack({streams: ["current-stream"]});
  assert.equal(h.audio.srcObject, "current-stream");
  current.connectionState = "failed"; current.onconnectionstatechange();
  assert.equal(h.hook.call, null);
  assert.equal(current.closed, 1);
  assert.equal(h.track.stops, 1);
  assert.equal(h.disconnected(), true);
  assert.equal(h.button.textContent, "Join conversation");
  assert.equal(h.clock.timers.size, 0);
  h.destroy();
});

for (const role of ["clinician", "patient"]) {
  const nativePhases = role === "clinician" ? ["offer", "local", "remote"] : ["remote", "answer", "local"];
  for (const name of nativePhases) for (const outcome of ["resolve", "reject"]) {
    test(`talkback retired ${role} ${name} ${outcome} cannot affect its replacement`, async () => {
      const h = talkbackHarness({role, holdPhase: (phase, number) => phase === name && number === 1});
      await h.join();
      const call = h.hook.call;
      let pending;
      if (role === "patient") pending = h.offer("first");
      else if (name === "remote") { await h.ready("remote-1"); pending = h.answer(); }
      else pending = h.ready("remote-1");
      await h.clock.flush();
      if (role === "patient") await h.offer("second"); else await h.ready("remote-2");
      h.phases.get(`${name}-1`)[outcome](new Error("retired peer operation"));
      await pending; await h.clock.flush();
      assert.equal(h.hook.call, call);
      assert.equal(call.peer, h.peers[1]);
      assert.equal(h.peers[0].closed, 1);
      assert.equal(h.peers[1].closed, 0);
      assert.equal(h.sent.filter(item => item.event === "close").length, 0);
      const reply = role === "patient" ? "answer" : "offer";
      assert.equal(h.sent.filter(item => item.fields.type === reply).length,
        role === "clinician" && name === "remote" ? 2 : 1);
      h.destroy();
      assert.equal(h.clock.timers.size, 0);
    });
  }
}

for (const role of ["clinician", "patient"]) for (const failure of ["error", "timeout"]) {
  test(`talkback old ${role === "clinician" ? "offer" : "answer"} ${failure} cannot close its replacement`, async () => {
    const h = talkbackHarness({role});
    await h.join();
    if (role === "patient") await h.offer("first"); else await h.ready("remote-1");
    const call = h.hook.call, reply = role === "patient" ? "answer" : "offer";
    const first = h.sent.find(item => item.fields.type === reply);
    if (role === "patient") await h.offer("second"); else await h.ready("remote-2");
    first.callbacks.get(failure)();
    assert.equal(h.hook.call, call);
    assert.equal(call.peer, h.peers[1]);
    assert.equal(h.peers[1].closed, 0);
    assert.equal(h.sent.filter(item => item.event === "close").length, 0);
    const current = h.sent.filter(item => item.fields.type === reply).at(-1);
    current.callbacks.get(failure)();
    assert.equal(h.hook.call, null);
    assert.equal(h.peers[1].closed, 1);
    assert.equal(h.track.stops, 1);
    assert.equal(h.disconnected(), true);
    assert.equal(h.clock.timers.size, 0);
    h.destroy();
  });
}

// Exercise the actual mounted Capture hook, including its first authenticated
// status lookup. The producer substitute records dispatch without accessing a
// microphone. Delayed HTTP body completion models loss of a response deadline.
function captureHarness() {
  const clock = new Clock(), requests = [], producers = [], intervals = new Set();
  const start = {disabled: false}, finish = {disabled: true}, status = {textContent: ""};
  const input = {value: "", options: [], replaceChildren(...options) { this.options = options; }};
  const el = {dataset: {encounter: "e /"}, querySelector: selector => ({
    "[data-start]": start, "[data-finish]": finish, "[data-input]": input,
    '[role="status"]': status
  })[selector]};
  const listeners = {addEventListener() {}, removeEventListener() {}};
  let hooks, intervalId = 0;
  const context = vm.createContext({
    AbortController, Option: class { constructor(label, value) { this.label = label; this.value = value; } },
    navigator: {mediaDevices: {enumerateDevices: async () => []}},
    document: {...listeners, visibilityState: "visible", querySelector: () => ({content: "csrf"})},
    window: listeners,
    fetch: (url, init) => {
      assert.equal(url, "/encounters/e%20%2F/acquisitions/browser/status");
      assert.equal(init.cache, "no-store");
      const gate = deferred();
      requests.push({gate, signal: init.signal});
      return gate.promise;
    },
    setTimeout: (fn, ms) => clock.set(fn, ms), clearTimeout: id => clock.timers.delete(id),
    setInterval: () => { const id = ++intervalId; intervals.add(id); return id; },
    clearInterval: id => intervals.delete(id),
    Socket: class {},
    LiveSocket: class { constructor(_path, _socket, config) { hooks = config.hooks; } connect() {} },
    BrowserAcquisition: class {
      constructor(opts) { this.opts = opts; this.closed = false; this.starts = 0; producers.push(this); }
      async start() { this.starts++; }
      cleanup() { this.closed = true; }
    }
  });
  vm.runInContext('"use strict";\n' + source.replace(/^import .*;\n/gm, ""), context, {filename: "exam.js"});
  const hook = {el};
  hooks.Capture.mounted.call(hook);
  return {clock, requests, producers, intervals, start, finish, input, status, el,
    refresh: () => hook.refresh(), destroy: () => hooks.Capture.destroyed.call(hook),
    answer: (n, value) => requests[n].gate.resolve({ok: true, json: async () => value})};
}

test("Capture reload blocks replacement until prior acquisition is terminal", async () => {
  const h = captureHarness();
  assert.equal(h.start.disabled, true);
  await h.start.onclick();
  assert.equal(h.producers.length, 0);
  const prior = {acquisition: "previous", state: "capturing", active: true, disposition: null,
    digest: null, committed_prefixes: [{attempt: 1, durable_sample: "18446744073709551615"}], unsent_tail: "unknown"};
  h.answer(0, prior);
  await h.clock.flush();
  assert.equal(h.start.disabled, true);
  assert.match(h.status.textContent, /18446744073709551615 committed samples/);
  assert.match(h.status.textContent, /unsent tail unknown/);
  await h.start.onclick();
  assert.equal(h.producers.length, 0);
  const refresh = h.refresh();
  h.answer(1, {...prior, state: "sealed", active: false, disposition: "interrupted", digest: "sealed-digest"});
  await refresh;
  assert.equal(h.start.disabled, false);
  assert.equal(h.el.dataset.digest, "sealed-digest");
  assert.equal(h.producers.length, 0, "status cannot start a producer");
  await h.start.onclick();
  assert.equal(h.producers.length, 1);
  assert.equal(h.producers[0].starts, 1);
  h.destroy();
  assert.equal(h.intervals.size, 0);
});

test("Capture fails closed on missing, malformed and delayed status", async () => {
  const h = captureHarness();
  h.requests[0].gate.reject(new Error("offline"));
  await h.clock.flush();
  assert.equal(h.start.disabled, true);
  const malformed = h.refresh();
  h.answer(1, {});
  await malformed;
  assert.equal(h.start.disabled, true);
  const late = h.refresh();
  await h.clock.advance(5000);
  assert.equal(h.requests[2].signal.aborted, true);
  h.answer(2, {acquisition: null, active: false});
  await late;
  assert.equal(h.start.disabled, true);
  const checked = h.refresh();
  h.answer(3, {acquisition: null, active: false});
  await checked;
  assert.equal(h.start.disabled, false);
  assert.equal(h.producers.length, 0);
  h.destroy();
  assert.equal(h.intervals.size, 0);
});


function reviewHarness(replies) {
  const requests = [], output = {textContent:""}, button = {disabled:false};
  let hooks, data = {decision:"reject", note:"original"};
  const el = {dataset:{endpoint:"/review",digest:"digest",defects:"[]"},
    querySelector: selector => selector === "output" ? output : button};
  const context = vm.createContext({Socket:class {}, BrowserAcquisition:class {},
    LiveSocket:class {constructor(_p,_s,opts){hooks=opts.hooks;} connect(){}},
    document:{querySelector:()=>({content:"csrf"})}, crypto:{randomUUID:()=>"request"},
    FormData:class {get(key){return data[key]??null;}has(key){return key in data;}},
    fetch:async (_url,init)=>{requests.push(JSON.parse(init.body));const reply=replies.shift();
      if(reply instanceof Error)throw reply;
      return {ok:reply!==null,json:async()=>({result:reply})};}});
  vm.runInContext(source.replace(/^import .*;\n/gm,""), context);
  hooks.AcquisitionReview.mounted.call({el});
  return {requests, output, button, edit:next=>data=next,
    submit:()=>el.onsubmit({preventDefault(){}}),
    flush:async()=>{for(let i=0;i<20;i++)await Promise.resolve();}};
}

test("review lookup failure cannot mint a new clinical action", async()=>{
  const h=reviewHarness([new Error("offline"),"missing",{actor:"clinician",choice:{decision:"reject"}}]);
  await h.flush();await h.submit();
  assert.deepEqual(h.requests.map(r=>r.action),["review_status","review_status"]);
  await h.submit();assert.equal(h.requests[2].action,"review");
  assert.equal(h.button.disabled,true);
});

test("unknown clinical response retries the exact frozen choice and request",async()=>{
  const h=reviewHarness(["missing",new Error("lost response"),"missing",{actor:"clinician",choice:{decision:"reject"}}]);
  await h.flush();await h.submit();h.edit({decision:"repeat",note:"changed"});await h.submit();
  assert.deepEqual(h.requests[1],h.requests[3]);assert.equal(h.button.disabled,true);
});

test("reloaded review displays the stored decision without resubmitting",async()=>{
  const h=reviewHarness([{actor:"clinician",choice:{decision:"repeat"}}]);
  await h.flush();await h.submit();assert.equal(h.requests.length,1);
  assert.match(h.output.textContent,/clinician: repeat/);assert.equal(h.button.disabled,true);
});
