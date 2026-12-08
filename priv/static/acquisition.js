export const SCHEMA = "medfabric.acquisition.v3";
const MAX = (1n << 64n) - 1n;
const keys = ["stream_id","source_epoch","descriptor_ref","fence","journal_id","journal_generation","journal_digest","durable_sequence","durable_sample"];
const counters = ["source_epoch","journal_generation","durable_sequence","durable_sample"];
const hash = /^[0-9a-f]{64}$/;
export function uint(value) {
  if (typeof value !== "string" || !/^(0|[1-9][0-9]{0,19})$/.test(value) || BigInt(value) > MAX) throw new Error("Invalid counter");
  return BigInt(value);
}
export function canonical(value) {
  if (Array.isArray(value)) return "[" + value.map(canonical).join(",") + "]";
  if (value && typeof value === "object") return "{" + Object.keys(value).sort().map(key => JSON.stringify(key)+":"+canonical(value[key])).join(",") + "}";
  if (typeof value === "number" && (!Number.isSafeInteger(value))) throw new Error("Inexact JSON number");
  return JSON.stringify(value);
}
export async function digest(bytes) {
  const input = typeof bytes === "string" ? new TextEncoder().encode(bytes) : bytes;
  return [...new Uint8Array(await crypto.subtle.digest("SHA-256", input))].map(v => v.toString(16).padStart(2,"0")).join("");
}
export function parseJSON(raw) {
  if (typeof raw !== "string" || new TextEncoder().encode(raw).length > 16384) throw new Error("JSON bound");
  let at = 0;
  const space = () => { while (/[ \t\r\n]/.test(raw[at] || "") && at < raw.length) at++; };
  const string = () => {
    const start = at++;
    while (at < raw.length) {
      if (raw[at] === "\\") { at += 2; continue; }
      if (raw[at++] === '"') {
        const decoded=JSON.parse(raw.slice(start,at));
        if(!decoded.isWellFormed())throw new Error("Malformed Unicode");
        return decoded;
      }
    }
    throw new Error("Unterminated string");
  };
  const value = depth => {
    if (depth > 16) throw new Error("JSON depth");
    space();
    if (raw[at] === '"') return string();
    if (raw[at] === "{") {
      at++; space(); const object = Object.create(null); let size = 0;
      if (raw[at] === "}") { at++; return object; }
      do {
        space(); if (raw[at] !== '"') throw new Error("Object key");
        const key = string(); if (Object.hasOwn(object,key) || ++size > 64) throw new Error("Duplicate or excessive object keys");
        space(); if (raw[at++] !== ":") throw new Error("Object colon");
        object[key] = value(depth+1); space();
        const end = raw[at++]; if (end === "}") return object;
        if (end !== ",") throw new Error("Object delimiter");
      } while (at < raw.length);
    }
    if (raw[at] === "[") {
      at++; space(); const array = [];
      if (raw[at] === "]") { at++; return array; }
      do {
        if (array.length >= 256) throw new Error("Array bound");
        array.push(value(depth+1)); space();
        const end = raw[at++]; if (end === "]") return array;
        if (end !== ",") throw new Error("Array delimiter");
      } while (at < raw.length);
    }
    const token = /^(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)/.exec(raw.slice(at));
    if (!token) throw new Error("JSON scalar");
    at += token[0].length; const result = JSON.parse(token[0]);
    if (typeof result === "number" && (!Number.isSafeInteger(result) || /[.eE]/.test(token[0]))) throw new Error("Inexact control number");
    return result;
  };
  const result = value(0); space(); if (at !== raw.length) throw new Error("Trailing JSON"); return result;
}
export function exactPrefix(a,b) {
  try { return canonical(parseReceipt(a,true)) === canonical(parseReceipt(b,true)); } catch { return false; }
}
export function committedSuccessor(previous,next,cursor) {
  observe(previous,next);
  if (uint(next.journal_generation) !== uint(previous.journal_generation)+1n ||
      uint(next.durable_sequence) !== uint(String(cursor.next_sequence)) || uint(next.durable_sample) !== uint(String(cursor.next_sample))) receiptError("unexpected_commit");
  return next;
}
export function handoff(previous,next,binding) {
  parseReceipt(previous,true); parseReceipt(next,true);
  if (!binding || binding.authenticated !== true || binding.quiescent !== true || binding.authority !== "authenticated_host" ||
      !exactPrefix(previous,binding.previous) || !exactPrefix(next,binding.successor) || !exactPrefix(previous,binding.imported) ||
      ["stream_id","source_epoch","descriptor_ref"].some(key=>previous[key]!==next[key]) ||
      previous.fence === next.fence || previous.journal_id === next.journal_id || next.journal_generation !== "1" ||
      previous.durable_sequence !== next.durable_sequence || previous.durable_sample !== next.durable_sample) receiptError("unverified_handoff");
  return next;
}
function verifyOpenHandoff(local, receipt, proof) {
  const ancestors = Object.hasOwn(proof,"ancestors") ? proof.ancestors : [];
  if (proof.asserted_by !== "authenticated_host" || !Array.isArray(ancestors) || ancestors.length >= 32 ||
      Object.keys(proof).some(key => !["asserted_by","previous","imported","successor","ancestors"].includes(key))) receiptError("unverified_handoff");
  const binding = {authority:"authenticated_host", authenticated:true, quiescent:true};
  let previous = parseReceipt(proof.previous,true);
  handoff(previous,receipt,{...binding,previous,successor:proof.successor,imported:proof.imported});
  for (const ancestor of ancestors) parseReceipt(ancestor,true);
  if (!local) return;
  for (const parent of ancestors) {
    if (local.fence === previous.fence) break;
    handoff(parent,previous,{...binding,previous:parent,successor:previous,imported:parent});
    previous = parent;
  }
  observe(local,previous);
}
function receiptError(code) { throw Object.assign(new Error(code),{code}); }
export function parseReceipt(value, durable = false) {
  try {
  if (!value || Array.isArray(value) || typeof value !== "object" || Object.keys(value).sort().join() !== [...keys].sort().join()) receiptError("invalid_receipt");
  for (const key of counters) uint(value[key]);
  for (const key of ["descriptor_ref","journal_digest"]) if (!hash.test(value[key])) receiptError("invalid_receipt");
  for (const key of ["stream_id","fence","journal_id"]) if (typeof value[key] !== "string" || !value[key].length || !value[key].isWellFormed() || new TextEncoder().encode(value[key]).length > 256) receiptError("invalid_receipt");
  if (uint(value.source_epoch) > 0xffffffffn || uint(value.journal_generation) < 1n || uint(value.journal_generation) > 100000n) receiptError("invalid_receipt");
  return value;
  } catch(error) { if(error.code)throw error; receiptError("invalid_receipt"); }
}
export function observe(previous, next) {
  parseReceipt(previous); parseReceipt(next, true);
  for (const key of ["stream_id","source_epoch","descriptor_ref","fence","journal_id"]) if (previous[key] !== next[key]) receiptError("receipt_identity");
  for (const key of ["durable_sequence","durable_sample","journal_generation"]) if (uint(next[key]) < uint(previous[key])) receiptError("receipt_rollback");
  if (next.journal_generation === previous.journal_generation && ["journal_digest","durable_sequence","durable_sample"].some(key => next[key] !== previous[key])) receiptError("receipt_conflict");
  if (uint(next.journal_generation) > uint(previous.journal_generation) && next.journal_digest === previous.journal_digest) receiptError("receipt_conflict");
  return next;
}
export function frameHeader(buffer, epoch, sequence, first, count, stream = 1, config = 0xffffffff) {
  if (!(buffer instanceof ArrayBuffer) || !Number.isInteger(count) || count < 1 || count * 2 > 65536 || buffer.byteLength < 48 + count * 2) throw new Error("Frame bound");
  const q = uint(String(sequence)), a = uint(String(first));
  if (a + BigInt(count) > MAX || !Number.isInteger(epoch) || epoch < 0 || epoch > 0xffffffff) throw new Error("Frame counter overflow");
  const view = new DataView(buffer);
  view.setUint32(0,0x4d455831); view.setUint8(4,1); view.setUint8(5,0); view.setUint16(6,48);
  view.setUint32(8,stream); view.setUint32(12,epoch); view.setUint32(16,config);
  view.setBigUint64(20,q); view.setBigUint64(28,a); view.setUint32(36,count); view.setUint32(40,count * 2); view.setUint32(44,0);
  return new Uint8Array(buffer,0,48 + count * 2);
}

export class BrowserAcquisition {
  constructor({encounter, deviceId = "", status = () => {}, csrf}) {
    this.encounter = encounter; this.deviceId = deviceId; this.status = status; this.csrf = csrf;
    this.page = crypto.randomUUID(); this.creationRequest = crypto.randomUUID(); this.epoch = crypto.getRandomValues(new Uint32Array(1))[0];
    this.pending = new Map(); this.waiters = new Map(); this.binding = null; this.receipt = null;
    this.inflight = 0; this.inflightBytes = 0; this.produced = null; this.stopping = false; this.closed = false; this.reconnecting = false;
    this.authorityDeadline=0;this.authorityTimer=null;
    this.poolCount = 30; this.maximumWireFrame = 1968; this.wsBudget = 0; this.controlBudget = 16384; this.drainPromise = null; this.gap = null; this.retryCount = 0;
    this.finishPromise=null;this.stopPromise=null;this.recoveryPromise=null;this.terminal=null;this.finalizing=false;
    this.finishDeadline=0;this.pumpTimer=null;this.deadlines=new Set();this.failure=null;
  }
  async start() {
    try {
    this.media = await navigator.mediaDevices.getUserMedia({audio: {channelCount: 1,echoCancellation: false,noiseSuppression: false,autoGainControl: false,...(this.deviceId ? {deviceId: {exact: this.deviceId}} : {})}});
    if(this.closed){this.stopTracks();throw new Error("Closed");}
    this.context = new AudioContext({sampleRate: 48000});
    this.context.onstatechange=()=>{if(this.worklet&&!this.stopping&&this.context?.state!=="running")this.interrupt("audio_context_suspended");};
    await this.context.audioWorklet.addModule("/assets/acquisition_worklet.js");
    if(this.closed)throw new Error("Closed");
    this.created = await this.create();
    this.descriptor = await this.makeDescriptor();
    await this.connect(this.created);
    if(this.closed||!this.authorityActive()||this.terminal)throw new Error("Producer admission ended");
    this.worklet = new AudioWorkletNode(this.context,"medfabric-acquisition-v3",{numberOfInputs: 1,numberOfOutputs: 1,outputChannelCount: [1]});
    this.worklet.port.onmessage = ({data}) => this.fromWorklet(data);
    for (let n=0;n<this.poolCount;n++) {
      const buffer = new ArrayBuffer(1968);
      this.worklet.port.postMessage({type: "buffer",buffer},[buffer]);
    }
    this.worklet.port.postMessage({type: "start"});
    this.input = this.context.createMediaStreamSource(this.media);
    this.input.connect(this.worklet); this.worklet.connect(this.context.destination);
    await this.context.resume();
    if(this.closed)throw this.failure||new Error("Closed");
    if(!this.stopping)this.status("capturing",{acquisition: this.created.acquisition});
    return this;
    } catch(error) { this.fail("Acquisition unavailable",error);throw error; }
  }
  async create(cutoff=performance.now()+35000) {
    // Retry only the exact current-page intent after an ambiguous reply. A
    // fresh page cannot inherit a producer or invent the previous unsent tail.
    const body=JSON.stringify({page:this.page,request_id:this.creationRequest});
    for(let attempt=0;attempt<2;attempt++) {
      if(this.closed||performance.now()>=cutoff)throw new Error("Creation deadline");
      const controller=this.creationAbort=new AbortController();
      try {
        return await this.bounded((async()=>{
          const response=await fetch(`/encounters/${encodeURIComponent(this.encounter)}/acquisitions/browser`,{method:"POST",cache:"no-store",signal:controller.signal,headers:{"content-type":"application/json","x-csrf-token":this.csrf},body});
          if(!response.ok){
            const error=new Error("Acquisition creation refused");
            error.definitive=!(response.status>=500);throw error;
          }
          return response.json();
        })(),cutoff-performance.now(),"Creation deadline");
      } catch(error) {
        if(error.definitive||this.closed||attempt===1||performance.now()>=cutoff)throw error;
      } finally {controller.abort();if(this.creationAbort===controller)this.creationAbort=null;}
    }
  }
  async makeDescriptor() {
    const settings = this.media.getAudioTracks()[0].getSettings();
    const fact=(name,value) => ({name,origin:"observed",value:Number.isInteger(value)?{integer:String(value)}:value});
    const descriptor={schema_version:"1",acquisition_id:this.created.acquisition,source_ref:this.created.source_ref,
      boot_id:this.page,stream_id:"audio",source_epoch:String(this.epoch),modality:"medex:browser_microphone",encoding:"s16le",
      channels:[{id:"mic",label:"microphone",unit:"unknown",calibration:"unknown"}],sample_rate:["48000","1"],layout:"interleaved",clock:"unknown",
      source_processing:[fact("context_sample_rate",this.context.sampleRate),fact("source_sample_rate",settings.sampleRate ?? "unknown"),fact("channel_count",settings.channelCount ?? "unknown"),
        fact("resampler",this.context.sampleRate===48000?"none":"continuous_linear_integer_phase_v1"),fact("echo_cancellation",settings.echoCancellation ?? "unknown"),
        fact("noise_suppression",settings.noiseSuppression ?? "unknown"),fact("auto_gain_control",settings.autoGainControl ?? "unknown"),fact("timing_uncertainty","uncalibrated_browser_clock")],
      capabilities:{encodings:["s16le"],max_frame_samples:"960",max_payload_bytes:"1920",replay:"none",commands:[]}};
    descriptor.descriptor_ref=await digest(canonical(descriptor));
    return descriptor;
  }
  async connect(created,cutoff=performance.now()+35000) {
    created=created||await this.create(cutoff);
    if(this.closed)throw this.failure||new Error("Closed");
    if(performance.now()>=cutoff)throw new Error("Connection deadline");
    if(created.acquisition!==this.created.acquisition||created.creation!==this.created.creation||created.source_ref!==this.created.source_ref)throw new Error("Renewal identity changed");
    const url=new URL(`/encounters/${encodeURIComponent(this.encounter)}/acquisitions/browser/stream`,location.href);
    url.protocol=location.protocol==="https:"?"wss:":"ws:"; url.searchParams.set("token",created.stream_token);
    const socket=this.socket=new WebSocket(url);
    await this.bounded(new Promise((resolve,reject)=>{socket.onopen=resolve;socket.onerror=()=>reject(this.transportError());socket.onclose=()=>reject(this.transportError());}),Math.max(0,cutoff-performance.now()),"Connection deadline");
    this.currentSocket(socket,cutoff);
    socket.onmessage=event=>this.message(socket,event.data);
    socket.onclose=()=>this.disconnected(socket);
    socket.onerror=()=>this.disconnected(socket);
    this.binding=null;
    const admitted=await this.request("hello",{api_revision:3,acquisition:created.acquisition,encounter:this.encounter,profile:"browser_microphone",boot:this.page,creation:created.creation,descriptors:{audio:this.descriptor},max_credit_frames:28,max_credit_bytes:262144},true,cutoff);
    this.currentSocket(socket,cutoff);
    if(admitted.binding?.acquisition!==created.acquisition||admitted.binding?.profile!=="browser_microphone"||
      uint(admitted.binding?.generation)<1n||typeof admitted.binding?.connection!=="string"||!/^[A-Za-z0-9_-]{1,96}$/.test(admitted.binding.connection)||
      Object.keys(admitted.binding).sort().join()!==["acquisition","connection","generation","profile"].join()||
      typeof admitted.lease!=="string"||!/^[A-Za-z0-9_-]{1,96}$/.test(admitted.lease)||
      !Number.isInteger(admitted.credit_frames)||admitted.credit_frames<1||admitted.credit_frames>28||
      !Number.isInteger(admitted.credit_bytes)||admitted.credit_bytes<1||admitted.credit_bytes>262144)throw new Error("Invalid admitted authority");
    this.binding=admitted.binding; this.lease=admitted.lease; this.frames=admitted.credit_frames; this.bytes=admitted.credit_bytes;
    const opened=await this.request("open_stream",{stream:"audio",descriptor_ref:this.descriptor.descriptor_ref,lease:this.lease,max_credit_frames:this.frames,max_credit_bytes:this.bytes},true,cutoff);
    this.currentSocket(socket,cutoff);
    const previous=this.receipt;
    if(!Number.isInteger(opened.credit_frames)||opened.credit_frames<(opened.type==="stream_closed"?0:1)||opened.credit_frames>this.frames||
      !Number.isInteger(opened.credit_bytes)||opened.credit_bytes<(opened.type==="stream_closed"?0:1)||opened.credit_bytes>this.bytes)throw new Error("Invalid stream credit");
    const candidateBinding=opened.binding;
    if(!this.authorityActive()||["acquisition","profile","generation"].some(key=>candidateBinding?.[key]!==admitted.binding?.[key])||candidateBinding.stream!=="audio"||
      Object.keys(candidateBinding).sort().join()!==["acquisition","connection","fence","generation","journal_id","profile","stream"].join()||
      ["connection","fence","journal_id"].some(key=>!this.identifier(candidateBinding[key])))throw new Error("Wrong stream authority");
    const receipt=parseReceipt(opened.receipt,true);
    if(receipt.descriptor_ref!==this.descriptor.descriptor_ref||receipt.source_epoch!==String(this.epoch)||receipt.stream_id!=="audio"||receipt.fence!==candidateBinding.fence||receipt.journal_id!==candidateBinding.journal_id)throw new Error("Wrong admitted receipt");
    if (opened.handoff && (!previous || previous.fence !== receipt.fence)) {
      verifyOpenHandoff(previous, receipt, opened.handoff);
    } else if (previous) {
      observe(previous, receipt);
    }
    if(this.terminal&&(opened.type!=="stream_closed"||opened.terminal!==this.terminal.terminal||!exactPrefix(receipt,this.terminal.receipt)))throw new Error("Terminal proof changed");
    if(opened.type==="stream_closed")this.verifyTerminal(opened,receipt);
    this.cover(receipt);
    this.binding=candidateBinding;this.receipt=receipt;this.frames=opened.credit_frames;this.bytes=opened.credit_bytes;
    this.wsBudget=Math.min(this.bytes,this.frames*this.maximumWireFrame);
    this.inflight=0;this.inflightBytes=0;
    for(const entry of this.pending.values()){entry.sent=false;}
    if(this.gapState){this.gapState.sent=false;}
    this.terminal=opened.type==="stream_closed"?opened:null;
    this.reconnecting=false;
    clearInterval(this.heartbeat);
    if(!this.finalizing)this.heartbeat=setInterval(()=>{const current=this.socket;this.request("heartbeat",{nonce:crypto.randomUUID()}).catch(()=>this.disconnected(current));},10000);
    else clearTimeout(this.authorityTimer);
    this.pump();
  }
  identifier(value){return typeof value==="string"&&/^[A-Za-z0-9_-]{1,96}$/.test(value);}
  transportError(){return Object.assign(new Error("Transport lost; outcome unknown"),{code:"transport_lost"});}
  currentSocket(socket,cutoff){if(this.closed||performance.now()>=cutoff||socket!==this.socket||socket.readyState!==WebSocket.OPEN)throw this.failure||this.transportError();}
  bounded(promise,ms,reason){
    let pending;
    const remaining=this.finishDeadline?Math.min(ms,Math.max(0,this.finishDeadline-performance.now())):ms;
    const timeout=new Promise((_,reject)=>{pending={reject,timer:setTimeout(()=>reject(new Error(reason)),remaining)};this.deadlines.add(pending);});
    return Promise.race([promise,timeout]).finally(()=>{clearTimeout(pending.timer);this.deadlines.delete(pending);});
  }
  authorityActive(){return !this.closed&&performance.now()<this.authorityDeadline;}
  grant(remaining,started){
    if(!Number.isInteger(remaining)||remaining<=0||remaining>30000||started+remaining<=performance.now())throw new Error("Invalid or delayed authority");
    this.authorityDeadline=started+remaining;clearTimeout(this.authorityTimer);
    const socket=this.socket;
    const timer=this.authorityTimer=setTimeout(()=>{if(this.authorityTimer===timer&&performance.now()>=this.authorityDeadline)this.disconnected(socket);},Math.max(0,this.authorityDeadline-performance.now()));
  }
  request(type,fields={},allowBindingChange=false,cutoff=Infinity) {
    if(this.closed)return Promise.reject(this.failure||new Error("Closed"));
    if(performance.now()>=cutoff)return Promise.reject(this.transportError());
    if(type!=="hello"&&!(type==="finish_acquisition"&&this.finalizing&&this.terminal)&&!this.authorityActive())return Promise.reject(this.transportError());
    if(!this.socket||this.socket.readyState!==WebSocket.OPEN||this.waiters.size>=4) return Promise.reject(this.transportError());
    const operation_id=fields.operation_id||(type === "gap" ? "gap-" + fields.id : crypto.randomUUID());
    const envelope={schema:SCHEMA,type,operation_id,...(this.binding?{binding:this.binding}:{}),...fields};
    const raw=canonical(envelope),socket=this.socket;
    const encodedBytes=new TextEncoder().encode(raw).length;
    if(encodedBytes>16384)return Promise.reject(new Error("profile_message_limit"));
    const queuedControl=[...this.waiters.values()].reduce((total,waiter)=>total+(waiter.controlBytes||0),0);
    if(type!=="gap"&&(queuedControl+encodedBytes>this.controlBudget||socket.bufferedAmount+encodedBytes>this.wsBudget+this.controlBudget))
      return Promise.reject(Object.assign(new Error("Control transport capacity"),{code:"capacity"}));
    if(this.waiters.has(operation_id))return Promise.reject(new Error("Operation already outstanding"));
    if(type==="gap"){
      const state=this.gapState,bytes=new TextEncoder().encode(raw).length;
      if(!state||state.sent||canonical(fields)!==canonical(this.gap))return Promise.reject(new Error("Invalid gap operation"));
      if(this.inflight>=this.frames||this.inflightBytes+bytes>this.bytes||socket.bufferedAmount+bytes>this.wsBudget)return Promise.reject(Object.assign(new Error("Gap credit unavailable"),{code:"capacity"}));
      state.sent=true;state.bytes=bytes;this.inflight++;this.inflightBytes+=bytes;
    }
    return new Promise((resolve,reject)=>{
      const timer=setTimeout(()=>{const current=this.waiters.get(operation_id);if(current?.socket!==socket||current.timer!==timer)return;this.waiters.delete(operation_id);reject(this.transportError());this.disconnected(socket);},Math.min(35000,Math.max(0,cutoff-performance.now()),this.finishDeadline?Math.max(0,this.finishDeadline-performance.now()):35000));
      this.waiters.set(operation_id,{resolve,reject,timer,allowBindingChange,type,socket,nonce:fields.nonce,started:performance.now(),controlBytes:type==="gap"?0:encodedBytes});
      try{socket.send(raw);}catch{clearTimeout(timer);this.waiters.delete(operation_id);reject(this.transportError());this.disconnected(socket);}
    });
  }
  message(socket,raw) {
    if(socket!==this.socket||this.closed)return;
    try{
      if(typeof raw!=="string"||raw.length>16384)throw new Error("Invalid reply");
      const msg=parseJSON(raw);if(msg.schema!==SCHEMA)throw new Error("Protocol mismatch");
      const waiter=this.waiters.get(msg.operation_id);
      if(msg.type==="error"&&msg.binding===undefined){this.replyShape(msg);throw new Error("Source operation denied");}
      if(!waiter?.allowBindingChange&&canonical(msg.binding)!==canonical(this.binding))return;
      if(!waiter?.allowBindingChange&&!(waiter?.type==="finish_acquisition"&&this.finalizing&&this.terminal)&&!this.authorityActive()){this.disconnected(socket);return;}
      this.replyShape(msg);
      if(waiter&&waiter.socket!==socket)return;
      if(msg.type==="admitted"){
        if(waiter?.type!=="hello"||msg.api_revision!==3||msg.binding.acquisition!==this.created.acquisition||msg.binding.profile!=="browser_microphone"||
          !this.identifier(msg.binding.connection)||uint(msg.binding.generation)<1n||Object.keys(msg.binding).sort().join()!==["acquisition","connection","generation","profile"].join())throw new Error("Unexpected admission");
        this.grant(msg.authority_ms,waiter.started);
      }
      if(msg.type==="heartbeat_reply"){
        if(waiter?.type!=="heartbeat"||msg.nonce!==waiter.nonce||msg.boot!==this.page||msg.generation!==this.binding?.generation)throw new Error("Wrong heartbeat binding");
        this.grant(msg.remaining_ms,waiter.started);
      }
      const expected={hello:["admitted"],open_stream:["durable","stream_closed"],heartbeat:["heartbeat_reply"],checkpoint:["durable"],gap:["durable","refused"],finish_stream:["stream_closed","refused"],finish_acquisition:["sealed","inventory_pending","settlement_pending","finalizing","verification_blocked","integrity_blocked"]};
      if(waiter&&!expected[waiter.type]?.includes(msg.type))throw new Error("Unexpected operation reply");
      if(msg.type==="error"||msg.type==="replay")throw new Error("Source operation denied");
      if(msg.type==="durable"&&!waiter?.allowBindingChange){
        if(msg.operation_id!==undefined&&!waiter)throw new Error("Unknown durable correlation");
        if(waiter?.type==="gap")this.matchFingerprint(msg,this.gapState);
        const r=parseReceipt(msg.receipt,true);observe(this.receipt,r);this.cover(r);this.receipt=r;this.pump();}
      if(msg.type==="refused"&&!this.refused(socket,msg,waiter))return;
      if(waiter){clearTimeout(waiter.timer);this.waiters.delete(msg.operation_id);waiter.resolve(msg);}
    }catch(error){this.fail("interrupted; invalid acquisition reply",error);}
  }
  replyShape(msg){
    const allowed={admitted:"api_revision lease credit_frames credit_bytes authority_ms phase stream_numbers descriptors handoff",heartbeat_reply:"nonce boot generation remaining_ms command_remaining_ms command stop_requested phase",
      durable:"receipt handoff credit_frames credit_bytes fingerprint",stream_closed:"receipt terminal reason handoff credit_frames credit_bytes",
      refused:"reason retry transport_sha256 fingerprint",sealed:"digest disposition",inventory_pending:"count digest",settlement_pending:"",finalizing:"",verification_blocked:"reason",integrity_blocked:"reason",error:"reason retry"};
    if(!Object.hasOwn(allowed,msg.type)||(msg.operation_id!==undefined&&!this.identifier(msg.operation_id))||
      (msg.type!=="durable"&&msg.type!=="error"&&!this.identifier(msg.operation_id))||(msg.type!=="error"&&(!msg.binding||typeof msg.binding!=="object"||Array.isArray(msg.binding)))||
      Object.keys(msg).some(key=>!["schema","type","operation_id","binding",...allowed[msg.type].split(" ")].includes(key)))throw new Error("Invalid reply shape");
    if(msg.type==="admitted"&&(msg.api_revision!==3||!this.identifier(msg.lease)||
      !["capturing","settlement_pending","finalizing","sealed","verification_blocked","integrity_blocked"].includes(msg.phase)||
      !Number.isInteger(msg.credit_frames)||msg.credit_frames<1||msg.credit_frames>28||
      !Number.isInteger(msg.credit_bytes)||msg.credit_bytes<1||msg.credit_bytes>262144||
      !Number.isInteger(msg.authority_ms)||msg.authority_ms<1||msg.authority_ms>30000))throw new Error("Invalid admission envelope");
    if(msg.type==="error"&&!this.identifier(msg.reason))throw new Error("Invalid error envelope");
    if(["durable","stream_closed"].includes(msg.type))parseReceipt(msg.receipt);
    if(msg.type==="durable"&&Object.hasOwn(msg,"fingerprint")&&(!String(msg.operation_id).startsWith("gap-")||!hash.test(msg.fingerprint)))throw new Error("Invalid gap correlation");
    if(msg.type==="stream_closed"&&(!["finished","interrupted","failed"].includes(msg.terminal)||
      (msg.credit_frames!==undefined&&msg.credit_frames!==0)||(msg.credit_bytes!==undefined&&msg.credit_bytes!==0)))throw new Error("Invalid terminal proof");
    if(msg.type==="sealed"&&(!hash.test(msg.digest)||!["finished","interrupted","failed","no_evidence"].includes(msg.disposition)))throw new Error("Invalid manifest proof");
    if(["verification_blocked","integrity_blocked"].includes(msg.type)&&(!this.identifier(msg.reason)))throw new Error("Invalid blocked reason");
    if(msg.type==="refused"&&(typeof msg.retry!=="boolean"||!this.identifier(msg.reason)))throw new Error("Invalid refusal");
  }
  recordState(id){
    if(this.gap&&id==="gap-"+this.gap.id)return this.gapState;
    for(const entry of this.pending.values())if(id===`frame-${entry.sequence}-${entry.first}`)return entry;
  }
  matchFingerprint(msg,state){
    const field=state===this.gapState?"fingerprint":"transport_sha256",other=field==="fingerprint"?"transport_sha256":"fingerprint";
    if(!hash.test(msg[field])||msg[field]!==state.fingerprint||Object.hasOwn(msg,other))throw new Error("Wrong operation fingerprint");
  }
  refused(socket,msg,waiter){
    const state=this.recordState(msg.operation_id);
    if(!state||!state.sent||(waiter&&waiter.type!=="gap"))throw new Error("Unexpected refusal");
    this.matchFingerprint(msg,state);
    // A fresh refusal retires the entire binding. No in-band suffix refund exists.
    if(msg.retry!==true)throw new Error("Source profile or budget refused");
    this.readmit();
    return false;
  }
  drain(){
    if(this.drainPromise)return this.drainPromise;
    if(this.inflight===0)return Promise.resolve(null);
    const promise=this.request("checkpoint");
    this.drainPromise=promise;
    promise.finally(()=>{if(this.drainPromise===promise){this.drainPromise=null;this.pump();}}).catch(()=>{});
    promise.catch(error=>{if(error.code!=="transport_lost"&&!this.closed)this.fail("interrupted; drain unavailable",error);});
    return promise;
  }
  fromWorklet(data) {
    if(this.closed)return;
    if(data.type==="frame"){
      if(this.pending.size>=this.poolCount) return this.fail("producer_budget_exceeded");
      const entry={...data,sent:false};uint(entry.sequence);uint(entry.first);
      if(this.pending.has(entry.sequence))return this.fail("interrupted; duplicate producer frame");
      frameHeader(entry.buffer,this.epoch,entry.sequence,entry.first,entry.count);
      this.pending.set(entry.sequence,entry);this.pump();
    } else if(data.type==="overflow") { this.interruption="producer_overflow";this.finish().catch(()=>{}); }
    else if(data.type==="stopped") { this.produced=data;this.stoppedResolve?.();this.stoppedResolve=null; }
  }
  cover(receipt) {
    parseReceipt(receipt,true);
    const wantedSequence=uint(receipt.durable_sequence),wantedSample=uint(receipt.durable_sample);
    let sequence=this.receipt?uint(this.receipt.durable_sequence):0n;
    let sample=this.receipt?uint(this.receipt.durable_sample):0n;
    if(wantedSequence<sequence||wantedSample<sample)throw new Error("Coverage rollback");
    const released=[];
    for(const [key,entry] of this.pending){
      const q=uint(key),first=uint(entry.first),end=first+BigInt(entry.count);
      if(q+1n<=wantedSequence&&end<=wantedSample){
        if(q!==sequence||first!==sample)throw new Error("Missing retained coverage");
        sequence=q+1n;sample=end;released.push([key,entry]);
      }
    }
    if(this.gap&&sample===uint(this.gap.first)&&sequence===uint(this.gap.first_sequence)&&
        uint(this.gap.end)<=wantedSample&&uint(this.gap.next_sequence)<=wantedSequence){
      sample=uint(this.gap.end);sequence=uint(this.gap.next_sequence);
    }
    if(sample!==wantedSample||sequence!==wantedSequence)throw new Error("Uncovered durable prefix");
    // Complete receipt/local-source proof precedes every destructive mutation.
    for(const [key,entry] of released){
      this.pending.delete(key);
      if(entry.sent){this.inflight--;this.inflightBytes-=48+entry.count*2;}
      if(this.worklet&&!this.produced)this.worklet.port.postMessage({type:"buffer",buffer:entry.buffer},[entry.buffer]);
    }
    if(this.gap&&this.gapState?.sent&&wantedSample>=uint(this.gap.end)&&wantedSequence>=uint(this.gap.next_sequence)){
      this.gapState.sent=false;this.inflight--;this.inflightBytes-=this.gapState.bytes;
    }
  }
  schedulePump(delay=10){
    if(this.pumpTimer||this.closed)return;
    this.pumpTimer=setTimeout(()=>{this.pumpTimer=null;this.pump();},Math.max(1,delay));
  }
  pump(){
    if(!this.binding||!this.authorityActive()||!this.socket||this.socket.readyState!==WebSocket.OPEN||this.reconnecting||this.drainPromise||this.gapState?.sent||this.terminal)return;
    for(const entry of this.pending.values()){
      const bytes=48+entry.count*2;
      if(entry.sent)continue;
      if(!entry.fingerprint){
        if(!entry.hashing)entry.hashing=digest(new Uint8Array(entry.buffer,0,bytes)).then(value=>{entry.fingerprint=value;if(!this.closed&&this.pending.get(entry.sequence)===entry)this.pump();},()=>this.fail("interrupted; source digest unavailable"));
        break;
      }
      if(this.inflight>=this.frames||this.inflightBytes+bytes>this.bytes){
        if(this.inflight>0)this.drain();else this.fail("credit_limit");break;
      }
      if(this.socket.bufferedAmount+bytes>this.wsBudget){this.schedulePump();break;}
      entry.sent=true;this.inflight++;this.inflightBytes+=bytes;
      try{this.socket.send(new Uint8Array(entry.buffer,0,bytes));}catch{this.disconnected(this.socket);break;}
      // Last-credit drain is an edge even when there is no next producer buffer.
      if(this.inflight===this.frames||this.inflightBytes===this.bytes){this.drain();break;}
    }
  }
  stopTracks(){if(this.media&&!this.tracksStopped){this.tracksStopped=true;this.media.getTracks().forEach(track=>track.stop());}}
  closeProducer(){
    if(!this.producerClosed){this.producerClosed=true;this.stopTracks();this.input?.disconnect();this.worklet?.disconnect();this.context?.close().catch(()=>{});}
  }
  stopProducer(){
    if(this.stopPromise)return this.stopPromise;
    this.stopTracks();
    this.stopPromise=(async()=>{
      if(!this.produced){
        if(!this.worklet)throw new Error("Producer was not admitted");
        await new Promise((resolve,reject)=>{
          this.stopTimer=setTimeout(()=>{this.stoppedResolve=null;this.stoppedReject=null;reject(new Error("Unaccounted producer tail"));},5000);
          this.stoppedReject=reject;this.stoppedResolve=()=>{clearTimeout(this.stopTimer);this.stoppedReject=null;resolve();};
          this.worklet.port.postMessage({type:"finish"});
        });
      }
      this.closeProducer();
    })();
    this.stopPromise.catch(()=>{});return this.stopPromise;
  }
  interrupt(reason){
    if(this.closed||this.stopping)return;
    this.interruption=this.interruption||reason;
    this.stopTracks();
    if(this.worklet)this.finish().catch(()=>{});else this.fail("interrupted; source unavailable");
  }
  finish(){
    if(this.finishPromise)return this.finishPromise;
    if(this.closed){this.finishPromise=Promise.reject(this.failure||new Error("Closed"));this.finishPromise.catch(()=>{});return this.finishPromise;}
    this.stopping=true;this.finishDeadline=performance.now()+35000;
    this.status("draining",{acquisition:this.created?.acquisition});
    this.finishPromise=this.bounded(this.drainAndSeal(),35000,"Durable drain timeout").catch(error=>{this.fail("interrupted; verified prefix preserved",error);throw error;});
    this.finishPromise.catch(()=>{});return this.finishPromise;
  }
  async drainAndSeal(){
    if(this.closed)throw this.failure||new Error("Closed");
    await this.stopProducer();
    if(!this.gap&&this.produced.loss&&this.produced.loss.first!==this.produced.loss.end){
      this.gap={id:crypto.randomUUID(),first:this.produced.loss.first,end:this.produced.loss.end,first_sequence:this.produced.sequence,next_sequence:this.produced.sequence,irreversible:true,cause:"producer_buffer_exhausted"};
      this.gapState={sent:false,fingerprint:await digest(canonical(this.gap))};
    }
    for(;;){
      if(this.closed)throw this.failure||new Error("Closed");
      if(performance.now()>=this.finishDeadline)throw new Error("Durable drain timeout");
      try{
        if(this.recoveryPromise)await this.recoveryPromise;
        if(!this.binding||(!this.finalizing&&!this.authorityActive()))await this.recover();
        if(this.pending.size){
          this.pump();if(this.inflight>0)await this.drain();
          else await this.pause(10);
          continue;
        }
        if(this.gap&&!this.gapCovered()){
          if(!this.gapState.sent){
            const result=await this.request("gap",this.gap);
            if(result.type==="refused")continue;
          }
          continue;
        }
        if(!this.terminal){
          const terminal=await this.request("finish_stream",{sequence:this.produced.sequence,sample:this.produced.sample,...(this.interruption?{interruption:this.interruption}:{})});
          const receipt=parseReceipt(terminal.receipt,true);
          committedSuccessor(this.receipt,receipt,{next_sequence:this.produced.sequence,next_sample:this.produced.sample});
          this.verifyTerminal(terminal,receipt);this.receipt=receipt;this.terminal=terminal;
        }
        this.finalizing=true;clearInterval(this.heartbeat);clearTimeout(this.authorityTimer);
        const sealed=await this.request("finish_acquisition",{operation_id:this.finalOperation||(this.finalOperation=crypto.randomUUID())});
        if(["inventory_pending","settlement_pending","finalizing"].includes(sealed.type)){
          this.status(sealed.type,{acquisition:this.created.acquisition});await this.pause(1000);continue;
        }
        if(["verification_blocked","integrity_blocked"].includes(sealed.type))throw new Error(sealed.type+": "+sealed.reason);
        if(sealed.type!=="sealed"||!hash.test(sealed.digest))throw new Error("Manifest not promoted");
        this.status("sealed",{acquisition:this.created.acquisition,digest:sealed.digest});this.cleanup(true);return sealed;
      }catch(error){
        if(error.code==="capacity"&&!this.closed){await this.pause(10);continue;}
        if(error.code!=="transport_lost"||this.closed)throw error;
        await this.recover();
      }
    }
  }
  gapCovered(){return this.receipt&&uint(this.receipt.durable_sample)>=uint(this.gap.end)&&uint(this.receipt.durable_sequence)>=uint(this.gap.next_sequence);}
  verifyTerminal(terminal,receipt){
    if(!this.produced||receipt.durable_sequence!==this.produced.sequence||receipt.durable_sample!==this.produced.sample||!["finished","interrupted"].includes(terminal.terminal))throw new Error("Terminal coverage mismatch");
  }
  pause(ms){return new Promise((resolve,reject)=>{
    const pending={reject,timer:setTimeout(()=>{this.deadlines.delete(pending);resolve();},ms)};
    this.deadlines.add(pending);
  });}
  invalidate(){
    this.drainPromise=null;this.reconnecting=true;this.binding=null;this.authorityDeadline=0;clearTimeout(this.authorityTimer);
    clearTimeout(this.pumpTimer);this.pumpTimer=null;
    const socket=this.socket;this.socket=null;socket?.close();
    for(const waiter of this.waiters.values()){clearTimeout(waiter.timer);waiter.reject(this.transportError());}this.waiters.clear();
    clearInterval(this.heartbeat);
  }
  disconnected(socket=this.socket){
    if(this.closed||socket!==this.socket)return;
    this.interruption=this.interruption||"transport_lost";this.invalidate();
    if(this.worklet)this.finish().catch(()=>{});
  }
  readmit(){
    this.invalidate();this.recover().catch(error=>this.fail("interrupted; verified prefix preserved",error));
  }
  recover(){
    if(this.recoveryPromise)return this.recoveryPromise;
    const cutoff=Math.min(performance.now()+35000,this.finishDeadline||Infinity);
    this.recoveryPromise=(async()=>{
      this.invalidate();this.status("recovering",{acquisition:this.created?.acquisition});
      while(!this.closed&&this.retryCount<3&&performance.now()<cutoff){
        this.retryCount++;
        await this.pause(Math.min(250*2**(this.retryCount-1),Math.max(0,cutoff-performance.now())));
        if(this.closed)throw this.failure||new Error("Closed");
        if(performance.now()>=cutoff)break;
        try{await this.connect(undefined,cutoff);this.status(this.stopping?"draining":"capturing",{acquisition:this.created.acquisition});return;}catch(error){if(this.closed)throw error;this.invalidate();}
      }
      throw this.failure||new Error("Recovery attempt bound");
    })().catch(error=>{this.fail("interrupted; verified prefix preserved",error);throw error;}).finally(()=>{this.recoveryPromise=null;});
    this.recoveryPromise.catch(()=>{});return this.recoveryPromise;
  }
  fail(reason,error=new Error(reason)){if(!this.closed){this.failure=error;this.status(reason,{acquisition:this.created?.acquisition});this.cleanup();}}
  cleanup(completed=false){
    if(this.closed)return;
    this.closed=true;this.authorityDeadline=0;clearTimeout(this.authorityTimer);clearInterval(this.heartbeat);clearTimeout(this.pumpTimer);clearTimeout(this.stopTimer);
    this.creationAbort?.abort();const socket=this.socket;this.socket=null;socket?.close();this.binding=null;
    this.closeProducer();const error=this.failure||new Error("Closed");
    for(const pending of this.deadlines){clearTimeout(pending.timer);if(!completed)pending.reject(error);}this.deadlines.clear();
    this.stoppedReject?.(error);this.stoppedReject=null;this.stoppedResolve=null;
    for(const waiter of this.waiters.values()){clearTimeout(waiter.timer);waiter.reject(error);}this.waiters.clear();
  }
}
