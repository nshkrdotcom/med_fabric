import test from "node:test";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {createHash} from "node:crypto";
import vm from "node:vm";

const source = await readFile(new URL("../priv/static/acquisition.js", import.meta.url), "utf8");
const sha = bytes => createHash("sha256").update(bytes).digest("hex");
const clone = value => JSON.parse(JSON.stringify(value));

class Clock {
  now = 0;
  id = 0;
  timers = new Map();
  set(callback, delay, interval = false) {
    const id = ++this.id;
    this.timers.set(id, {callback, at: this.now + delay, interval: interval ? delay : 0});
    return id;
  }
  async flush() { for (let n = 0; n < 40; n++) await Promise.resolve(); }
  async advance(ms) {
    const end = this.now + ms;
    for (let count = 0; count < 20000; count++) {
      await this.flush();
      const next = [...this.timers].sort((a, b) => a[1].at - b[1].at)[0];
      if (!next || next[1].at > end) { this.now = end; await this.flush(); return; }
      const [id, timer] = next;
      this.now = timer.at;
      if (timer.interval) timer.at += timer.interval;
      else this.timers.delete(id);
      timer.callback();
    }
    assert.fail("unbounded timer loop");
  }
  async until(predicate, bound = 40000) {
    const end = this.now + bound;
    for (let n = 0; n < 20000; n++) {
      await this.flush();
      if (predicate()) return;
      const next = Math.min(...[...this.timers.values()].map(t => t.at));
      assert.ok(next <= end, "operation did not settle within its bound");
      await this.advance(Math.max(0, next - this.now));
    }
    assert.fail("unbounded operation loop");
  }
  async result(promise) {
    let outcome;
    promise.then(value => { outcome = {value}; }, error => { outcome = {error}; });
    await this.until(() => outcome);
    if (outcome.error) throw outcome.error;
    return outcome.value;
  }
}

// This transport models the existing host's admission, volatile staging,
// durable checkpoints, journal handoff, terminal recovery and idempotent seal.
// Tests inspect actual client envelopes/bytes and state; no client method is mocked.
function harness(options = {}) {
  const clock = new Clock();
  const statuses = [], sockets = [], posts = [], requests = [], frames = [], hashes = [], mediaReady = [];
  const ancestors = [];
  const effects = {frames: [], gaps: [], terminals: 0, seals: 0};
  let receipt, volatile = [], terminal = null, currentBinding, serial = 0, client, finalPolls = 0;
  const faults = (options.faults || []).map(fault => ({...fault, used: false}));
  const producer = {sequence: 0n, sample: 0n, buffers: [], finish: 0, starts: 0, trackStops: 0, closes: 0, disconnects: 0};
  const commit = () => {
    if (!volatile.length) return;
    for (const item of volatile) {
      if (item.kind === "frame") effects.frames.push(item.bytes);
      else effects.gaps.push(item.gap);
      receipt.durable_sequence = item.sequence;
      receipt.durable_sample = item.sample;
    }
    receipt.journal_generation = String(BigInt(receipt.journal_generation) + 1n);
    receipt.journal_digest = sha("checkpoint-" + ++serial);
    volatile = [];
  };
  const deliver = (socket, message) => queueMicrotask(() => socket.onmessage?.({data: JSON.stringify(message)}));
  const handle = (socket, raw) => {
    const binary = typeof raw !== "string";
    const bytes = binary ? Buffer.from(raw) : null;
    const header = binary ? new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength) : null;
    const sequence = binary ? String(header.getBigUint64(20)) : null;
    const first = binary ? String(header.getBigUint64(28)) : null;
    const msg = binary ? {type: "frame", operation_id: `frame-${sequence}-${first}`} : JSON.parse(raw);
    const item = {socket, msg, ...(binary ? {bytes} : {})};
    requests.push(item);
    if (binary) frames.push(item);
    const fault = faults.find(f => !f.used && f.type === msg.type && (!f.socket || f.socket === socket.number));
    if (fault) fault.used = true;
    if (fault?.action === "dropBefore") { socket.drop(); return; }
    if (fault?.action === "hold") return;
    let result = {schema: "medfabric.acquisition.v3", operation_id: msg.operation_id, binding: currentBinding};
    if (fault?.action === "refuse") {
      result = {...result, type: "refused", reason: msg.type === "finish_stream" ? "durable_drain_required" : "not_committed", retry: true,
        ...(binary ? {transport_sha256: sha(bytes)} : msg.type === "gap" ? {fingerprint: sha(client.canonical(gapFields(msg)))} : {})};
    } else if (msg.type === "hello") {
      currentBinding = {acquisition: "acquisition", profile: "browser_microphone", generation: String(socket.number), connection: "control-" + socket.number};
      result = {...result, type: "admitted", binding: currentBinding, api_revision: 3, lease: "lease_0123456789abcdef", authority_ms: 30000,
        credit_frames: options.creditFrames || 28, credit_bytes: options.creditBytes || 262144, phase: effects.seals ? "sealed" : "capturing"};
    } else if (msg.type === "open_stream") {
      const previous = receipt && clone(receipt);
      volatile = [];
      if (!terminal) receipt = {stream_id: "audio", source_epoch: String(client.a.epoch), descriptor_ref: msg.descriptor_ref,
        fence: "fence-" + socket.number, journal_id: "journal-" + socket.number, journal_generation: "1", journal_digest: sha("open-" + socket.number),
        durable_sequence: previous?.durable_sequence || "0",
        durable_sample: previous?.durable_sample || "0"};
      currentBinding = {...currentBinding, connection: "stream-" + socket.number, stream: "audio", fence: receipt.fence, journal_id: receipt.journal_id};
      result = {...result, type: terminal ? "stream_closed" : "durable", binding: currentBinding, receipt: clone(receipt),
        credit_frames: terminal?0:(options.creditFrames || 28), credit_bytes: terminal?0:(options.creditBytes || 262144),
        ...(terminal || {}), ...(previous && !terminal ? {handoff: {asserted_by: "authenticated_host", previous, successor: clone(receipt), imported: previous,
          ...(ancestors.length ? {ancestors: [...ancestors]} : {})}} : {})};
      if (previous && !terminal) ancestors.unshift(previous);
    } else if (binary) {
      volatile.push({kind: "frame", bytes, sequence: String(BigInt(sequence) + 1n), sample: String(BigInt(first) + BigInt(header.getUint32(36)))});
      if(fault?.action === "dropAfter")socket.drop();
      return;
    } else if (msg.type === "gap") {
      const gap = gapFields(msg);
      volatile.push({kind: "gap", gap, sequence: gap.next_sequence, sample: gap.end});
      commit();
      result = {...result, type: "durable", receipt: clone(receipt), fingerprint: sha(client.canonical(gap))};
    } else if (msg.type === "checkpoint") {
      commit();
      result = {...result, type: "durable", receipt: clone(receipt)};
    } else if (msg.type === "finish_stream") {
      assert.equal(volatile.length, 0, "finish sent before durable drain");
      assert.equal(msg.sequence, receipt.durable_sequence);
      assert.equal(msg.sample, receipt.durable_sample);
      receipt.journal_generation = String(BigInt(receipt.journal_generation) + 1n);
      receipt.journal_digest = sha("terminal-" + ++serial);
      terminal = {terminal: msg.interruption ? "interrupted" : "finished"};
      effects.terminals++;
      result = {...result, type: "stream_closed", receipt: clone(receipt), ...terminal};
    } else if (msg.type === "finish_acquisition") {
      assert.ok(terminal, "manifest attempted before terminal proof");
      if(finalPolls++ < (options.finalizingPolls||0)){
        result = {...result,type:finalPolls===1?"settlement_pending":"finalizing"};
      }else if(options.blocked){
        result = {...result,type:options.blocked,reason:"verification_failed"};
      }else{
        effects.seals = 1;
        result = {...result, type: "sealed", digest: sha("manifest"), disposition: "finished"};
      }
    } else if (msg.type === "heartbeat") {
      result = {...result, type: "heartbeat_reply", nonce: msg.nonce, boot: client.a.page, generation: currentBinding.generation, remaining_ms: 30000};
    } else assert.fail("unexpected request " + msg.type);
    if (fault?.action === "dropAfter") socket.drop();
    else deliver(socket, fault?.mutate ? fault.mutate(result, item) : result);
  };
  class Socket {
    static OPEN = 1;
    readyState = 0;
    bufferedAmount = 0;
    constructor(url) { this.url = String(url); this.number = sockets.push(this); queueMicrotask(() => { if (this.readyState === 0) { this.readyState = 1; this.onopen?.(); } }); }
    send(raw) { assert.equal(this.readyState, 1, "send to closed socket"); if(options.transportAccountsBytes)this.bufferedAmount+=typeof raw==="string"?Buffer.byteLength(raw):raw.byteLength; handle(this, raw); }
    close() { if (this.readyState === 3) return; this.readyState = 3; queueMicrotask(() => this.onclose?.()); }
    drop() { this.close(); }
  }
  const track = {stop: () => producer.trackStops++, getSettings: () => ({sampleRate: 48000, channelCount: 1})};
  const context = vm.createContext({
    ArrayBuffer, Uint8Array, Uint32Array, DataView, TextEncoder, URL, AbortController, queueMicrotask,
    crypto: {randomUUID: () => "nonce-" + ++serial, getRandomValues: values => { values[0] = 7; return values; },
      subtle: {digest: async (_algorithm, input) => {
        const result = Uint8Array.from(createHash("sha256").update(input).digest()).buffer;
        if (options.holdFrameHash && input.byteLength >= 48 && new DataView(input.buffer, input.byteOffset, input.byteLength).getUint32(0) === 0x4d455831)
          return new Promise(resolve => hashes.push(() => resolve(result)));
        return result;
      }}},
    performance: {now: () => clock.now},
    setTimeout: (fn, ms) => clock.set(fn, ms), clearTimeout: id => clock.timers.delete(id),
    setInterval: (fn, ms) => clock.set(fn, ms, true), clearInterval: id => clock.timers.delete(id),
    location: {href: "https://example.test/encounters/e", protocol: "https:"}, WebSocket: Socket,
    navigator: {mediaDevices: {getUserMedia: async () => {
      const media = {getTracks: () => [track], getAudioTracks: () => [track]};
      return options.holdMedia ? new Promise(resolve => mediaReady.push(() => resolve(media))) : media;
    }}},
    fetch: async (url, init) => { posts.push({url, ...init}); if(options.lostCreateReply && posts.length===1) throw new Error("lost committed reply"); if (options.holdRenewal && posts.length > 1) return new Promise(() => {}); return {ok: !options.createDenied, json: async () => ({
      acquisition: options.wrongRenewal && posts.length > 1 ? "other" : "acquisition", creation: "creation_0123456789abcdef", source_ref: "source", stream_token: "token-" + posts.length})}; },
    AudioContext: class {
      sampleRate = 48000; state = "suspended"; destination = {}; audioWorklet = {addModule: async () => {}};
      createMediaStreamSource() { return {connect() {}, disconnect: () => producer.disconnects++}; }
      async resume() { this.state = "running"; }
      async close() { producer.closes++; this.state = "closed"; }
    },
    AudioWorkletNode: class {
      port = {onmessage: null, postMessage: data => {
        if (data.type === "buffer") producer.buffers.push(data.buffer);
        if (data.type === "start") producer.starts++;
        if (data.type === "finish") {
          producer.finish++;
          const stopped = () => {
            if (options.tail && producer.finish === 1) client.emit(options.tail);
            this.port.onmessage({data: {type: "stopped", sequence: String(producer.sequence),
              sample: options.loss?.end || String(producer.sample), loss: options.loss || null}});
          };
          if (options.stopDelay) clock.set(stopped, options.stopDelay); else queueMicrotask(stopped);
        }
      }};
      connect() {} disconnect() {}
    }
  });
  vm.runInContext(source.replace(/\bexport (?=(?:async )?function|class|const)/g, "") + "\nthis.exports={BrowserAcquisition,canonical};", context);
  const a = new context.exports.BrowserAcquisition({encounter: "e", csrf: "csrf", status: (state, meta) => statuses.push({state, meta})});
  client = {a, canonical: context.exports.canonical, clock, sockets, posts, requests, frames, producer, effects, statuses, faults, hashes, mediaReady,
    start: () => clock.result(a.start()),
    emit(count = 960) {
      const buffer = producer.buffers.pop();
      assert.ok(buffer, "fixed producer pool exhausted");
      new Uint8Array(buffer, 48, count * 2).fill(Number(producer.sequence % 127n));
      a.fromWorklet({type: "frame", sequence: String(producer.sequence), first: String(producer.sample), count, buffer});
      producer.sequence++; producer.sample += BigInt(count);
      return buffer;
    },
    reply(message, socket = a.socket) { deliver(socket, {schema: "medfabric.acquisition.v3", binding: clone(currentBinding), ...message}); },
    receipt: () => clone(receipt),
    refuseFrame(frame = frames.at(-1), fields = {}) { client.reply({type: "refused", operation_id: frame.msg.operation_id, reason: "not_committed", retry: true, transport_sha256: sha(frame.bytes), ...fields}, frame.socket); }
  };
  return client;
}
function gapFields(msg) { return Object.fromEntries(["id", "first", "end", "first_sequence", "next_sequence", "irreversible", "cause"].map(key => [key, msg[key]])); }


test("v3 starts one producer only after durable admission and uses two-buffer headroom", async () => {
  const h=harness();await h.start();
  assert.equal(h.requests[0].msg.api_revision,3);assert.equal(h.requests[0].msg.max_credit_frames,28);
  assert.equal(h.a.poolCount,30);assert.equal(h.a.wsBudget,28*1968);assert.equal(h.producer.starts,1);
  h.emit();await h.clock.result(h.a.finish());assert.equal(h.effects.frames.length,1);assert.equal(h.effects.terminals,1);assert.equal(h.effects.seals,1);
});

for(const credit of [{creditFrames:1},{creditFrames:28,creditBytes:1968}])test("last-credit frame drains without another buffer "+JSON.stringify(credit),async()=>{
  const h=harness({...credit,faults:[{type:"checkpoint",action:"hold"}]});await h.start();h.emit();await h.clock.flush();
  assert.equal(h.frames.length,1);assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,1);
  assert.equal(h.a.inflight,1);assert.equal(h.a.pending.size,1);assert.ok(h.a.drainPromise);
  h.a.cleanup();await h.clock.flush();
});

test("known next record cannot fit remaining bytes so one drain is requested",async()=>{
  const h=harness({creditFrames:28,creditBytes:2000,faults:[{type:"checkpoint",action:"hold"}]});await h.start();
  h.emit();await h.clock.flush();assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,0);
  h.emit();await h.clock.flush();assert.equal(h.frames.length,1);assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,1);
  h.a.cleanup();await h.clock.flush();
});

test("full waveform transport allowance cannot block its independent drain",async()=>{
  const h=harness({creditFrames:1,transportAccountsBytes:true,faults:[{type:"checkpoint",action:"hold"}]});await h.start();
  h.a.socket.bufferedAmount=h.a.wsBudget-1968;h.emit();await h.clock.flush();
  assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,1);
  h.a.cleanup();await h.clock.flush();
});

test("queued old lease timer cannot retire a renewed authority on the same socket",async()=>{
  const h=harness();await h.start();const old=h.clock.timers.get(h.a.authorityTimer).callback,socket=h.a.socket;
  await h.clock.advance(10);h.a.grant(30000,h.clock.now);old();
  assert.equal(h.a.socket,socket);assert.ok(h.a.authorityActive());h.a.cleanup();
});

test("recovery cannot launch another transport after its original cutoff",async()=>{
  const h=harness({faults:[{type:"hello",socket:2,action:"hold"}]});await h.start();
  const started=h.clock.now;const recovery=h.a.recover();
  await assert.rejects(h.clock.result(recovery));
  assert.ok(h.clock.now-started<=35000);assert.equal(h.sockets.length,2);assert.equal(h.a.socket,null);
  await h.clock.advance(60000);assert.equal(h.sockets.length,2);h.a.cleanup();
});

test("a delayed timer from a retired incarnation cannot remove a replacement waiter",async()=>{
  const h=harness({creditFrames:1,faults:[{type:"checkpoint",action:"hold"}]});await h.start();
  h.emit();await h.clock.flush();
  const entry=[...h.a.waiters].find(([,waiter])=>waiter.type==="checkpoint");assert.ok(entry);
  const [id,old]=entry,queued=h.clock.timers.get(old.timer).callback;
  const successor={...old,socket:{},timer:old.timer+1};
  h.a.waiters.set(id,successor);
  queued();assert.equal(h.a.waiters.get(id),successor);assert.equal(h.a.socket,old.socket);
  h.a.waiters.set(id,old);h.a.cleanup();await h.clock.flush();
});

test("unsolicited durable coverage cannot complete a correlated drain",async()=>{
  const h=harness({creditFrames:1,faults:[{type:"checkpoint",action:"hold"}]});await h.start();h.emit();await h.clock.flush();
  const before=h.a.drainPromise;
  const r={...h.receipt(),journal_generation:"2",journal_digest:sha("timer"),durable_sequence:"1",durable_sample:"960"};
  h.reply({type:"durable",receipt:r});await h.clock.flush();
  assert.equal(h.a.pending.size,0);assert.equal(h.a.inflight,0);assert.equal(h.a.drainPromise,before);
  const request=h.requests.find(r=>r.msg.type==="checkpoint").msg;
  h.reply({type:"durable",operation_id:request.operation_id,receipt:r});await h.clock.flush();assert.equal(h.a.drainPromise,null);
  h.a.cleanup();
});

test("fresh refusal retires the entire binding and replays retained bytes after handoff",async()=>{
  const h=harness({faults:[{type:"frame",action:"refuse"}]});await h.start();const buffer=h.emit();await h.clock.flush();
  assert.equal(h.sockets[0].readyState,3);assert.equal(h.a.pending.get("0").buffer,buffer);assert.equal(h.a.inflight,1);
  await h.clock.advance(250);await h.clock.result(h.a.finish());
  assert.equal(h.posts.length,2);assert.equal(h.effects.frames.length,1);assert.deepEqual(h.frames[0].bytes,h.frames[1].bytes);
});

test("two missed open replies replay pending audio through verified journal ancestry", async () => {
  const h = harness({faults: [
    {type: "frame", action: "refuse"},
    {type: "open_stream", socket: 2, action: "dropAfter"},
    {type: "open_stream", socket: 3, action: "dropAfter"}
  ]});
  await h.start();
  h.emit();
  await h.clock.flush();
  await h.clock.result(h.a.finish());
  assert.equal(h.sockets.length, 4);
  assert.deepEqual(h.effects.frames, [h.frames[0].bytes]);
});

for(const phase of ["checkpoint","gap","finish_stream","finish_acquisition"])for(const action of ["dropBefore","dropAfter"])test(`current recovery ${phase} ${action}`,async()=>{
  const h=harness({loss:phase==="gap"?{first:"960",end:"1001"}:null,faults:[{type:phase,action}]});await h.start();h.emit();await h.clock.flush();
  const finish=h.a.finish();const sealed=await h.clock.result(finish);
  assert.equal(h.a.finish(),finish);assert.equal(sealed.type,"sealed");assert.equal(h.effects.frames.length,1);assert.equal(h.effects.terminals,1);
  assert.equal(h.clock.timers.size,0);
});

test("same-coordinate gap commits alone with exact fingerprint and no redundant checkpoint",async()=>{
  const h=harness({loss:{first:"0",end:"37"}});await h.start();await h.clock.result(h.a.finish());
  assert.equal(h.effects.gaps.length,1);assert.equal(h.requests.filter(r=>r.msg.type==="gap").length,1);
  assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,0);
});

test("withheld checkpoint preserves volatile buffers and fails the original bounded drain",async()=>{
  const h=harness({faults:[{type:"checkpoint",action:"hold"}]});await h.start();const buffer=h.emit();await h.clock.flush();
  await assert.rejects(h.clock.result(h.a.finish()));assert.equal(h.a.pending.get("0").buffer,buffer);
  assert.equal(h.effects.seals,0);assert.equal(h.clock.timers.size,0);
});

test("transport-only stall pumps without sending a repeated checkpoint",async()=>{
  const h=harness();await h.start();h.a.socket.bufferedAmount=h.a.wsBudget;h.emit();await h.clock.advance(99);
  assert.equal(h.frames.length,0);assert.equal(h.requests.filter(r=>r.msg.type==="checkpoint").length,0);
  h.a.socket.bufferedAmount=0;await h.clock.advance(10);await h.clock.result(h.a.finish());assert.equal(h.effects.frames.length,1);
});

test("unexpected legacy accepted or terminal index fields are protocol errors",async()=>{
  for(const msg of [{type:"accepted",operation_id:"frame-0-0"},{type:"stream_closed",operation_id:"unknown",terminal:"finished",index_digest:sha("index")}]){
    const h=harness();await h.start();h.emit();await h.clock.flush();h.reply({...msg,receipt:h.receipt()});await h.clock.flush();
    assert.equal(h.a.closed,true);assert.equal(h.a.pending.size,1);assert.equal(h.effects.seals,0);
  }
});


test("frozen finalization polls retain one operation and outlive capture lease without renewing it",async()=>{
  const h=harness({finalizingPolls:31});await h.start();h.emit();const sealed=await h.clock.result(h.a.finish());
  assert.equal(sealed.type,"sealed");assert.ok(h.clock.now>=31000);
  const finish=h.requests.filter(r=>r.msg.type==="finish_acquisition");
  assert.equal(finish.length,32);assert.equal(new Set(finish.map(r=>r.msg.operation_id)).size,1);
  assert.equal(h.requests.filter(r=>r.msg.type==="heartbeat").length,0);
  assert.equal(h.clock.timers.size,0);
});
for(const blocked of ["verification_blocked","integrity_blocked"])test("blocked finalization is not promoted "+blocked,async()=>{
  const h=harness({blocked});await h.start();h.emit();await assert.rejects(()=>h.clock.result(h.a.finish()),new RegExp(blocked));
  assert.equal(h.effects.seals,0);assert.equal(h.a.closed,true);assert.equal(h.clock.timers.size,0);
});
test("visibility or audio suspension stops capture and seals only the covered prefix",async()=>{
  const h=harness();await h.start();h.emit();h.a.interrupt("page_hidden");await h.clock.result(h.a.finish());
  assert.ok(h.producer.trackStops>0);assert.equal(h.effects.terminals,1);assert.equal(h.a.terminal.terminal,"interrupted");
});


test("lost creation reply retries the same page and request before starting a producer", async () => {
  const h=harness({lostCreateReply:true});await h.start();
  assert.equal(h.posts.length,2);
  assert.equal(h.posts[0].body,h.posts[1].body);
  assert.equal(h.producer.starts,1);
  assert.equal(h.sockets.length,1);
});
