import assert from "node:assert/strict";
import test from "node:test";
import {assessMedia, sawtoothContent} from "./media_oracle.mjs";
const point = {connected:true,trackId:"t1",ssrc:"42",elapsedMs:1000,packets:50,
  bytes:10000,decodedSamples:48000,concealedSamples:0,content:{rms:0.3,correlation:0.9}};
const next = {...point,elapsedMs:2000,packets:100,bytes:20000,decodedSamples:96000};
test("real packets, bytes and nonconcealed synthetic samples advance", () => {
  assert.equal(assessMedia(point,next).status,"progress");
});
test("samples rising while RTP packets stall fails", () => {
  assert.equal(assessMedia(point,{...next,packets:50,bytes:10000}).cause,"rtp_stalled");
});
test("concealment alone and byte stalls fail", () => {
  assert.equal(assessMedia(point,{...next,concealedSamples:48000}).cause,"concealment_only");
  assert.equal(assessMedia(point,{...next,bytes:10000}).cause,"rtp_stalled");
});
test("SSRC changes reset interval comparison without claiming progress", () => {
  assert.equal(assessMedia(point,{...point,ssrc:"43",packets:1}).status,"stream_changed");
});
test("upstream inactivity and completion are distinct from Preview failure", () => {
  assert.equal(assessMedia(point,{connected:false},{active:false}).status,"upstream_inactive");
  assert.equal(assessMedia(point,{connected:false},{done:true}).status,"source_complete");
});
test("genuine declared silence still requires actual RTP", () => {
  assert.equal(assessMedia(point,{...next,content:{rms:0}},{silence:true}).status,"silence");
  assert.equal(assessMedia(point,{...next,content:{rms:0}}).cause,"synthetic_content_mismatch");
});
test("independent source waveform matches phase and gain while silence does not", () => {
  const values = Array.from({length:4096},(_,i)=>0.5*((i*37+12345)%65536-32768)/32768);
  assert.ok(sawtoothContent(values,48000).correlation > 0.98);
  assert.equal(sawtoothContent(Array(4096).fill(0),48000).correlation,0);
});
