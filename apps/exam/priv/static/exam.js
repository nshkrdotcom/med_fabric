import {Socket} from "/assets/phoenix.mjs";
import {LiveSocket} from "/assets/phoenix_live_view.esm.js";
import {BrowserAcquisition} from "/assets/acquisition.js";
const csrf=()=>document.querySelector('meta[name="csrf-token"]').content;
const jsonHeaders=()=>({"content-type":"application/json","x-csrf-token":csrf()});
async function listInputs(select){try{const selected=select.value;select.replaceChildren(new Option("System default",""));for(const device of await navigator.mediaDevices.enumerateDevices())if(device.kind==="audioinput"&&device.deviceId&&device.deviceId!=="default")select.add(new Option(device.label||`Input ${select.length}`,device.deviceId));if([...select.options].some(option=>option.value===selected))select.value=selected;}catch{}}
async function rtcConfig(el,signal){const response=await fetch(`/encounters/${encodeURIComponent(el.dataset.encounter)}/ice`,{cache:"no-store",signal});if(!response.ok)throw new Error("Media configuration unavailable");return response.json();}
async function localSDP(peer,description,signal){
 signal?.throwIfAborted();
 await peer.setLocalDescription(description);
 signal?.throwIfAborted();
 if(peer.iceGatheringState!=="complete")await new Promise((resolve,reject)=>{
  const finish=error=>{clearTimeout(timer);peer.removeEventListener("icegatheringstatechange",check);signal?.removeEventListener("abort",abort);if(error)reject(error);else resolve();};
  const check=()=>{if(peer.iceGatheringState==="complete")finish();};
  const abort=()=>finish(new Error("ICE cancelled"));
  const timer=setTimeout(()=>finish(new Error("ICE deadline")),5000);
  peer.addEventListener("icegatheringstatechange",check);
  signal?.addEventListener("abort",abort,{once:true});
  if(signal?.aborted)abort();else check();
 });
 signal?.throwIfAborted();
 return peer.localDescription.sdp;
}
const Capture={
 mounted(){
  const start=this.el.querySelector("[data-start]"),finish=this.el.querySelector("[data-finish]"),input=this.el.querySelector("[data-input]"),status=this.el.querySelector('[role="status"]');
  void listInputs(input);input.onfocus=()=>void listInputs(input);this.el.dataset.samples="0";
  const idle=()=>!this.current||this.current.closed;
  const availability=enabled=>{start.disabled=input.disabled=!enabled;};
  this.refresh=async()=>{
    if(!idle()||this.statusAbort||this.destroyedCapture)return;
    availability(false);
    const controller=this.statusAbort=new AbortController();
    const timer=setTimeout(()=>controller.abort(),5000);
    try{
      const response=await fetch(`/encounters/${encodeURIComponent(this.el.dataset.encounter)}/acquisitions/browser/status`,{cache:"no-store",signal:controller.signal});
      if(!response.ok)throw new Error("Status unavailable");
      const prior=await response.json();
      controller.signal.throwIfAborted();
      if(!idle()||this.destroyedCapture)return;
      if(!prior||typeof prior.active!=="boolean"||(prior.acquisition===null&&prior.active)||(prior.acquisition!==null&&(typeof prior.acquisition!=="string"||!prior.acquisition||typeof prior.state!=="string"||!Array.isArray(prior.committed_prefixes))))throw new Error("Invalid acquisition status");
      if(prior.acquisition){
        this.el.dataset.acquisition=prior.acquisition;
        const prefixes=prior.committed_prefixes.map(p=>`attempt ${p.attempt}: ${p.durable_sample} committed samples`).join("; ");
        const tail=prior.unsent_tail==="unknown"?"; previous page's unsent tail unknown":"";
        status.textContent=`Previous acquisition: ${prior.state}${prior.disposition?" / "+prior.disposition:""}${prefixes?"; "+prefixes:""}${tail}${prior.active?". Await stop/expiry and settlement before starting again.":""}`;
        this.el.dataset.state=prior.state==="sealed"?"ready":prior.state;
        if(prior.digest)this.el.dataset.digest=prior.digest;else delete this.el.dataset.digest;
      }else{status.textContent="No prior acquisition found. Start explicitly to capture.";this.el.dataset.state="idle";}
      availability(!prior.active);
    }catch{if(idle()&&!this.destroyedCapture)status.textContent="Acquisition status unknown; capture unavailable until checked.";}
    finally{clearTimeout(timer);if(this.statusAbort===controller)this.statusAbort=null;}
  };
  start.onclick=async()=>{
    if(start.disabled)return;
    availability(false);this.statusAbort?.abort();this.current?.cleanup();
    this.current=new BrowserAcquisition({encounter:this.el.dataset.encounter,deviceId:input.value,csrf:csrf(),status:(state,meta)=>{status.textContent=state;this.el.dataset.state=state==="sealed"?"ready":state;if(meta.acquisition)this.el.dataset.acquisition=meta.acquisition;if(meta.digest)this.el.dataset.digest=meta.digest;finish.disabled=state!=="capturing";}});
    try{await this.current.start();}catch{this.current.fail("Acquisition unavailable");void this.refresh();}
  };
  finish.onclick=()=>{finish.disabled=true;this.current?.finish().catch(()=>{}).finally(()=>void this.refresh());};
  this.visibility=()=>{if(document.visibilityState!=="visible")this.current?.interrupt("page_hidden");else void this.refresh();};
  this.pagehide=()=>this.current?.interrupt("page_suspended");
  document.addEventListener("visibilitychange",this.visibility);window.addEventListener("pagehide",this.pagehide);
  this.observe=setInterval(()=>{if(this.current){let samples=this.current.produced?.sample||this.current.receipt?.durable_sample||"0";for(const entry of this.current.pending.values())samples=String(BigInt(entry.first)+BigInt(entry.count));this.el.dataset.samples=samples;this.el.dataset.pending=String(this.current.pending.size);this.el.dataset.websocketBytes=String(this.current.socket?.bufferedAmount||0);}},100);
  this.statusPoll=setInterval(()=>void this.refresh(),3000);void this.refresh();
 },destroyed(){this.destroyedCapture=true;this.statusAbort?.abort();clearInterval(this.statusPoll);clearInterval(this.observe);document.removeEventListener("visibilitychange",this.visibility);window.removeEventListener("pagehide",this.pagehide);this.current?.cleanup();}
};
const Talkback={
 mounted(){const button=this.el.querySelector("button"),audio=this.el.querySelector("audio"),status=this.el.querySelector('[role="status"]'),input=this.el.querySelector("[data-input]"),role=this.el.dataset.role;void listInputs(input);input.onfocus=()=>void listInputs(input);
  this.leave=(reason="disconnected")=>{const call=this.call;this.call=null;if(call){clearTimeout(call.expiry);clearTimeout(call.renew);call.channel?.push("close",{call_id:call.id});call.peer?.close();call.stream?.getTracks().forEach(track=>track.stop());call.socket?.disconnect();}this.el.medExPeer=null;audio.srcObject=null;status.textContent=reason;button.textContent="Join conversation";this.el.dataset.state="closed";};
  const active=call=>this.call===call&&performance.now()<call.deadline;
  const assertActive=call=>{if(!active(call)){if(this.call===call)this.leave("Conversation authority expired");throw new Error("Expired authority");}};
  const acceptGrant=(call,grant,nonce,started)=>{if(this.call!==call||grant.call_id!==call.id||grant.session!==this.el.dataset.session||grant.nonce!==nonce||grant.purpose!=="talkback"||!Number.isInteger(grant.remaining_ms)||grant.remaining_ms<=0||grant.remaining_ms>30000)throw new Error("Invalid authority grant");const deadline=started+grant.remaining_ms;if(performance.now()>=deadline)throw new Error("Delayed authority grant");call.deadline=deadline;this.el.dataset.authorizedAt=String(started);this.el.dataset.authorityDeadline=String(deadline);clearTimeout(call.expiry);call.expiry=setTimeout(()=>{if(this.call===call)this.leave("Conversation authority expired");},Math.max(0,deadline-performance.now()));clearTimeout(call.renew);call.renew=setTimeout(()=>renew(call),10000);};
  const renew=call=>{try{assertActive(call);if(call.pendingRenew)throw new Error("Renewal already pending");call.pendingRenew=true;const nonce=crypto.randomUUID(),started=performance.now();call.channel.push("renew",{call_id:call.id,nonce},5000).receive("ok",grant=>{try{call.pendingRenew=false;assertActive(call);acceptGrant(call,grant,nonce,started);}catch{if(this.call===call)this.leave("Renewal refused");}}).receive("error",()=>{if(this.call===call)this.leave("Renewal refused");}).receive("timeout",()=>{if(this.call===call)this.leave("Renewal unavailable");});}catch{if(this.call===call)this.leave("Conversation authority expired");}};
  this.visibility=()=>{if(document.visibilityState!=="visible"&&this.call)this.leave("Conversation paused");};this.resume=()=>{if(this.call)this.leave("Fresh conversation authorization required");};document.addEventListener("visibilitychange",this.visibility);window.addEventListener("pageshow",this.resume);
  button.onclick=async()=>{if(this.call)return this.leave();const call=this.call={id:crypto.randomUUID(),deadline:0};button.textContent="Leave conversation";try{
    const config=await rtcConfig(this.el);if(this.call!==call)return;
    const socket=call.socket=new Socket("/socket",{params:{token:this.el.dataset.token}});socket.connect();const nonce=crypto.randomUUID(),started=performance.now();const channel=call.channel=socket.channel("talkback:"+this.el.dataset.encounter,{call_id:call.id,nonce,purpose:"talkback"});
    const unavailable=()=>{if(this.call===call)this.leave("Conversation unavailable");};socket.onError(unavailable);socket.onClose(unavailable);channel.onError(unavailable);channel.onClose(unavailable);channel.on("authority_end",unavailable);
    const send=(type,fields={},peer)=>{assertActive(call);const failed=()=>{if(!peer||call.peer===peer)unavailable();};channel.push("signal",{type,id:call.id,...fields},5000).receive("error",failed).receive("timeout",failed);};
    const current=peer=>active(call)&&call.peer===peer;
    const reset=()=>{assertActive(call);const previous=call.peer;call.peer=null;previous?.close();audio.srcObject=null;const peer=call.peer=new RTCPeerConnection(config);this.el.medExPeer=peer;call.stream.getAudioTracks().forEach(track=>{assertActive(call);peer.addTrack(track,call.stream);});peer.ontrack=({streams})=>{if(call.peer!==peer)return;if(current(peer))audio.srcObject=streams[0];else unavailable();};peer.onconnectionstatechange=()=>{if(call.peer!==peer)return;if(!current(peer))return unavailable();status.textContent=peer.connectionState;this.el.dataset.state=peer.connectionState;if(["failed","closed","disconnected"].includes(peer.connectionState))unavailable();};return peer;};
    channel.on("signal",async signal=>{
     if(this.call!==call||signal.role===role||!call.stream)return;
     let peer;
     try{
      assertActive(call);
      if(signal.type==="ready"&&role==="patient")send("ready");
      if(signal.type==="ready"&&role==="clinician"&&call.remote!==signal.id){
       call.remote=signal.id;call.offer=crypto.randomUUID();peer=reset();
       const offer=await peer.createOffer();if(!current(peer))return;
       const sdp=await localSDP(peer,offer);assertActive(call);
       if(current(peer))send("offer",{offer:call.offer,target:signal.id,sdp},peer);
      }
      if(signal.type==="offer"&&role==="patient"&&signal.target===call.id&&signal.offer!==call.offer){
       call.remote=signal.id;call.offer=signal.offer;peer=reset();
       await peer.setRemoteDescription({type:"offer",sdp:signal.sdp});
       assertActive(call);if(!current(peer))return;
       const answer=await peer.createAnswer();if(!current(peer))return;
       const sdp=await localSDP(peer,answer);assertActive(call);
       if(current(peer))send("answer",{offer:signal.offer,target:signal.id,sdp},peer);
      }
      if(signal.type==="answer"&&role==="clinician"&&signal.target===call.id&&signal.offer===call.offer&&signal.id===call.remote){
       assertActive(call);peer=call.peer;
       if(peer.signalingState==="have-local-offer")await peer.setRemoteDescription({type:"answer",sdp:signal.sdp});
      }
     }catch{if(!peer||call.peer===peer)unavailable();}
    });
    await new Promise((resolve,reject)=>channel.join().receive("ok",grant=>{try{acceptGrant(call,grant,nonce,started);resolve();}catch(error){reject(error);}}).receive("error",reject).receive("timeout",reject));
    assertActive(call);const stream=await navigator.mediaDevices.getUserMedia({audio:input.value?{deviceId:{exact:input.value}}:true});if(!active(call)){stream.getTracks().forEach(track=>track.stop());return unavailable();}call.stream=stream;send("ready");
   }catch{if(this.call===call)this.leave("Conversation unavailable");}};
 },destroyed(){this.leave();document.removeEventListener("visibilitychange",this.visibility);window.removeEventListener("pageshow",this.resume);}
};
const DeviceMonitor={
 mounted(){
  const audio=this.el.querySelector("audio"),output=this.el.querySelector("output"),button=this.el.querySelector("button");
  let queue=Promise.resolve(),monitor=null,disposed=false;
  const active=owner=>monitor===owner&&!disposed;
  const close=owner=>{
   if(monitor!==owner)return;
   monitor=null;
   if(owner){clearTimeout(owner.renew);clearTimeout(owner.status);owner.controller.abort();owner.peer?.close();}
   this.el.medExPeer=null;audio.srcObject=null;
  };
  const bounded=async(run,ms,parent)=>{
   const controller=new AbortController(),deadline=performance.now()+ms;
   const abort=()=>controller.abort(),timer=setTimeout(abort,ms);
   parent?.addEventListener("abort",abort,{once:true});
   if(parent?.aborted)abort();
   try{
    controller.signal.throwIfAborted();
    const result=await run(controller.signal);
    controller.signal.throwIfAborted();
    if(performance.now()>=deadline)throw new Error("Preview deadline");
    return result;
   }finally{clearTimeout(timer);parent?.removeEventListener("abort",abort);}
  };
  const request=(owner,operation,fields={})=>{
   const run=()=>{
    if(owner&&!active(owner))throw new Error("Preview retired");
    // Await dispatched operations even after retirement: abort is not proof
    // that the sidecar finished. Its existing request gate owns unknown work.
    // Allow the gateway's 8s offer / 11s close budgets plus network overhead.
    return bounded(async signal=>{
     const response=await fetch(this.el.dataset.endpoint,{method:"POST",headers:jsonHeaders(),body:JSON.stringify({operation,...fields}),signal});
     if(!response.ok)throw new Error("Preview unavailable");
     return response.json();
    },operation==="offer"?10000:operation==="close"?12000:5000);
   };
   const next=queue.then(run,run);queue=next.catch(()=>{});return next;
  };
  const connect=async restarts=>{
   if(disposed)return;
   close(monitor);
   const owner=monitor={controller:new AbortController(),peer:null};
   try{
    output.textContent="Connecting";
    const config=await bounded(signal=>rtcConfig(this.el,signal),5000,owner.controller.signal);
    if(!active(owner))return;
    const peer=owner.peer=new RTCPeerConnection(config);this.el.medExPeer=peer;
    peer.addTransceiver("audio",{direction:"recvonly"});
    peer.ontrack=event=>{if(active(owner)){audio.srcObject=new MediaStream([event.track]);audio.play().catch(()=>{});}};
    const offer=await peer.createOffer();
    if(!active(owner))return;
    const sdp=await localSDP(peer,offer,owner.controller.signal);
    if(!active(owner))return;
    const answer=await request(owner,"offer",{sdp});
    if(!active(owner))return;
    await peer.setRemoteDescription({type:"answer",sdp:answer.sdp});
    if(!active(owner))return;
    const repeat=(operation,delay,failure,update)=>{
     owner[operation]=setTimeout(async()=>{
      if(!active(owner))return;
      try{
       const value=await request(owner,operation);
       if(!active(owner))return;
       update(value);
       if(active(owner))repeat(operation,delay,failure,update);
      }catch{if(active(owner)){output.textContent=failure;close(owner);}}
     },delay);
    };
    repeat("renew",10000,"Authority unavailable",()=>{});
    repeat("status",2000,"Disconnected",status=>{
     if(status.state==="source_changed"){
      if(restarts>0){void connect(restarts-1);return;}
      output.textContent="Source changed";close(owner);return;
     }
     output.textContent=status.state||"Monitoring";
    });
   }catch{if(active(owner)){output.textContent="Preview unavailable";close(owner);}}
  };
  button.onclick=()=>connect(3);
  this.dispose=()=>{if(disposed)return;disposed=true;button.onclick=null;close(monitor);void request(null,"close").catch(()=>{});};
 },
 destroyed(){this.dispose();}
};
// Persist only the opaque request key, never evidence or a submission queue.
const ManualPulse={mounted(){
 const storageKey="mf-manual-pulse-request:"+JSON.stringify([this.el.dataset.encounter,this.el.dataset.actor]);
 const button=this.el.querySelector("button"),output=this.el.querySelector("output");
 let key=null,busy=false;
 const status=(text,disabled)=>{output.textContent=text;button.disabled=disabled;busy=disabled;};
 const clear=()=>{sessionStorage.removeItem(storageKey);key=null;};
 const saved=()=>{try{clear();this.el.reset();status("Evidence saved. Enter a new measurement only if intended.",false);}catch{status("Cannot retire request identity",true);}};
 const lookup=()=>{if(!key){status("",false);return;}status("Checking previous request",true);this.pushEvent("pulse_status",{request_id:key},reply=>{
  if(reply.status==="saved")saved();else if(reply.status==="missing")status("Previous request not found; re-enter the same measurement to retry.",false);else status("Previous outcome unavailable; reconnect to check",true);
 });};
 this.lookup=lookup;
 try{key=sessionStorage.getItem(storageKey);lookup();}catch{status("Request identity storage unavailable",true);}
 this.el.onsubmit=event=>{event.preventDefault();if(busy)return;
  try{if(!key){key=crypto.randomUUID();sessionStorage.setItem(storageKey,key);} }catch{status("Request identity storage unavailable",true);return;}
  status("Saving evidence",true);
  this.pushEvent("pulse",{value:String(new FormData(this.el).get("value")),request_id:key},reply=>{
   if(reply.status==="saved")saved();else lookup();
  });
 };
},reconnected(){this.lookup();},disconnected(){this.el.querySelector("button").disabled=true;}};
const NativeReview={mounted(){this.requestId=crypto.randomUUID();this.el.querySelector("[data-accept]")?.addEventListener("click",()=>this.pushEvent("accept",{id:this.el.dataset.id,request_id:this.requestId}));}};
const AcquisitionReview={mounted(){
 this.requestId=crypto.randomUUID();this.reviewBusy=false;this.reviewSaved=false;
 let knownMissing=false,pendingChoice=null;
 const output=this.el.querySelector("output"),button=this.el.querySelector("button[type=submit]");
 const post=body=>fetch(this.el.dataset.endpoint,{method:"POST",cache:"no-store",headers:jsonHeaders(),body:JSON.stringify({...body,digest:this.el.dataset.digest})});
 const saved=result=>{this.reviewSaved=true;if(button)button.disabled=true;output.textContent="Clinical decision saved"+(result?.actor?" by "+result.actor:"")+(result?.choice?.decision?": "+result.choice.decision:"");};
 const lookup=async()=>{knownMissing=false;try{const response=await post({action:"review_status"});if(response.ok){const body=await response.json();if(body.result==="missing"){knownMissing=true;return "missing";}if(body.result){saved(body.result);return "saved";}}}catch{}output.textContent="Review status unavailable; retry status check";return "unknown";};
 const idle=()=>{this.reviewBusy=false;if(button&&!this.reviewSaved)button.disabled=false;};
 this.el.onsubmit=async event=>{event.preventDefault();if(this.reviewBusy||this.reviewSaved)return;this.reviewBusy=true;if(button)button.disabled=true;
 try{
  if(!knownMissing){if(await lookup()==="missing")output.textContent="No saved decision found; submit the intended decision";return;}
  if(!pendingChoice){const data=new FormData(this.el),range=String(data.get("range")||"").split(":");
   pendingChoice={decision:data.get("decision"),note:String(data.get("note")||""),metrics:["pulse_rate","spo2"].filter(key=>data.has(key)),event_id:data.get("event_id")||null,ranges:range.length===3?[{stream:range[0],first:range[1],end:range[2]}]:[],acknowledged:data.has("acknowledged")?JSON.parse(this.el.dataset.defects):[]};}
  knownMissing=false;
  try{const response=await post({action:"review",request_id:this.requestId,choice:pendingChoice});if(response.ok){saved((await response.json()).result);return;}}catch{}
  if(await lookup()==="missing")output.textContent="Review not confirmed; retry the same decision";
 }finally{idle();}
 };
 this.reviewBusy=true;if(button)button.disabled=true;lookup().finally(idle);
}};
const liveSocket=new LiveSocket("/live",Socket,{params:{_csrf_token:csrf()},hooks:{Capture,Talkback,DeviceMonitor,ManualPulse,NativeReview,AcquisitionReview}});liveSocket.connect();
