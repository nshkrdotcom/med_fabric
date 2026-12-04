import assert from "node:assert/strict";
import test from "node:test";
import {assessMedia, observeMedia, sawtoothContent} from "./media_oracle.mjs";
const signal = {rms:0.3,correlation:0.9};
const silence = {rms:0,correlation:0};
const point = {connected:true,trackId:"t1",ssrc:"42",elapsedMs:1000,packets:50,
  bytes:10000,decodedSamples:48000,concealedSamples:0,content:Array(8).fill(signal)};
const next = {...point,elapsedMs:2000,packets:100,bytes:20000,decodedSamples:96000};
test("real packets, bytes and nonconcealed synthetic samples advance", () => {
  assert.equal(assessMedia(point,next).status,"progress");
});
test("samples rising while RTP packets stall fails", () => {
  assert.equal(assessMedia(point,{...next,packets:50,bytes:10000}).cause,"rtp_stalled");
});
test("a controlled transport outage records its cause only within the declared window", () => {
  const stalled = {...next,packets:50,bytes:10000,atMs:4001};
  const window = {started:4000,deadline:24000};
  assert.equal(observeMedia(point,stalled,{},null).status,"media_failed");
  const recorded = observeMedia(point,stalled,{},window);
  assert.equal(recorded.status,"controlled_transport_outage");
  assert.equal(recorded.cause,"rtp_stalled");
  assert.equal(observeMedia(point,{...stalled,atMs:24000},{},window).status,"media_failed");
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
  const silent = {...next,content:Array(8).fill(silence)};
  assert.equal(assessMedia(point,silent,{silence:true}).status,"silence");
  assert.equal(assessMedia(point,silent).cause,"synthetic_content_mismatch");
});
test("content windows span the interval and require a majority of matches", () => {
  const content = [...Array(5).fill(signal), ...Array(3).fill(silence)];
  const sample = {...next,content,concealedSamples:12330};
  assert.equal(assessMedia(point,sample).status,"progress");
  content[0] = silence;
  assert.equal(assessMedia(point,sample).cause,"synthetic_content_mismatch");
  assert.equal(assessMedia(point,{...sample,content:[signal]}).cause,"synthetic_content_mismatch");
});
test("independent source waveform matches phase and gain while silence does not", () => {
  const values = Array.from({length:4096},(_,i)=>0.5*((i*37+12345)%65536-32768)/32768);
  assert.ok(sawtoothContent(values,48000).correlation > 0.98);
  assert.equal(sawtoothContent(Array(4096).fill(0),48000).correlation,0);
});
