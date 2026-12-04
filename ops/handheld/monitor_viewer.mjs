import assert from "node:assert/strict";
import {access, readFile, writeFile} from "node:fs/promises";
import {setTimeout as delay} from "node:timers/promises";
import {chromium} from "playwright";
import {observeMedia, sawtoothContent} from "./media_oracle.mjs";

const [file, id, ready, stop, metrics, seconds = "60", sourceRoot, outageFile, outageBudget] = process.argv.slice(2);
const cfg = JSON.parse(await readFile(file, "utf8")), encounter = cfg.encounters[0];
const root = `http://localhost:${cfg.http_port}/encounters/${encounter.exam}`;
const browser = await chromium.launch({args: ["--autoplay-policy=no-user-gesture-required"]});
try {
  const page = await browser.newPage();
  const responses = [];
  page.on("response", response => {
    const endpoint = new URL(response.url()).pathname.split("/").at(-1);
    if (endpoint !== "preview" && endpoint !== "ice") return;
    const operation = endpoint === "preview" ? response.request().postDataJSON()?.operation : undefined;
    responses.push({endpoint, operation, status: response.status()});
  });

  let stage = "login", loginStatus, devicesStatus;
  try {
    loginStatus = (await page.goto(root + "?key=" + encodeURIComponent(encounter.clinician_key),
      {timeout: 5000}))?.status();
    assert.equal(loginStatus, 200, "Exam login HTTP status");
    stage = "devices";
    devicesStatus = (await page.goto(root + "/devices", {timeout: 5000}))?.status();
    assert.equal(devicesStatus, 200, "Devices page HTTP status");

    stage = "monitor-button";
    await page.locator("#monitor-" + id).locator("button").click({timeout: 5000});
    stage = "decoded-audio";
    await page.waitForFunction(id => {
      const monitor = document.getElementById("monitor-" + id);
      const audio = monitor?.querySelector("audio");
      return monitor?.querySelector("output").textContent.toLowerCase() === "connected" &&
        audio?.srcObject?.getAudioTracks()[0]?.readyState === "live" && audio.currentTime > 0.1;
    }, id, {timeout: 25000});
  } catch (error) {
    const playback = await page.evaluate(async id => {
      const monitor = document.getElementById("monitor-" + id);
      const audio = monitor?.querySelector("audio");
      const peer = monitor?.medExPeer;
      const stats = peer ? [...(await peer.getStats()).values()] : [];
      const inbound = stats.find(report => report.type === "inbound-rtp" && report.kind === "audio");
      return {
        devicesPage: location.pathname.endsWith("/devices"),
        monitorCount: document.querySelectorAll("[id^=monitor-]").length,
        targetPresent: Boolean(monitor),
        output: monitor?.querySelector("output")?.textContent,
        remoteDescription: Boolean(peer?.remoteDescription),
        ice: peer?.iceConnectionState,
        connection: peer?.connectionState,
        packets: inbound?.packetsReceived ?? 0,
        currentTime: audio?.currentTime
      };
    }, id).catch(() => null);
    console.error("preview-diagnostic", JSON.stringify({id, stage, loginStatus, devicesStatus, responses, playback}));
    throw new Error("Preview viewer failed at " + stage);
  }
  await page.evaluate(oracle => {
    window.medSawtoothContent = (0, eval)("(" + oracle + ")");
    const context = new AudioContext();
    const analyser = context.createAnalyser(); analyser.fftSize = 32768;
    const mute = context.createGain(); mute.gain.value = 0;
    analyser.connect(mute).connect(context.destination);
    window.medContentProbe = {context, analyser, source: null, stream: null};
    return context.resume();
  }, sawtoothContent.toString());
  await writeFile(ready, "received selected synthetic monitor stream\n");
  if (!stop) {
    await page.waitForFunction(id => {
      const output = document.querySelector("#monitor-" + id + " output");
      return output && /disconnected|closed|expired|unavailable/i.test(output.textContent);
    }, id, {timeout: 45000});
  } else {
    const observations = [];
    const started = performance.now();
    const startedAt = Date.now();
    const deadline = started + (Number(seconds) + 120) * 1000;
    let previous = null, outage = null;
    const sourceDone = async () => {
      if (!sourceRoot) return false;
      const marks = await Promise.all(["audio", "ecg"].map(name =>
        readFile(`${sourceRoot}/${name}/source.json`, "utf8")
          .then(bytes => JSON.parse(bytes)).catch(() => null)));
      return marks.every(mark => mark?.done === true && !mark.interruption);
    };
    let sourceCompleted = false, firstFailure = null, previousSource = null;
    while (performance.now() < deadline) {
      const done = await access(stop).then(() => true, () => false);
      sourceCompleted = await sourceDone();
      if (done || sourceCompleted) break;
      const sourceState = sourceRoot ? await readFile(`${sourceRoot}/audio/source.json`, "utf8")
        .then(bytes => JSON.parse(bytes)).catch(() => null) : null;
      if (sourceState?.done && !sourceState.interruption) { sourceCompleted = true; break; }
      const sample = await page.evaluate(async id => {
        const monitor = document.getElementById("monitor-" + id);
        const peer = monitor?.medExPeer;
        if (!peer || peer.connectionState !== "connected") return {connected: false};
        const stream = monitor.querySelector("audio")?.srcObject;
        const track = stream?.getAudioTracks()[0];
        const receiver = peer.getReceivers().find(item => item.track?.id === track?.id);
        if (!receiver) return {connected: true};
        const reports = [...(await receiver.getStats()).values()];
        const candidates = reports.filter(s => s.type === "inbound-rtp" && s.kind === "audio" &&
          (!s.trackIdentifier || s.trackIdentifier === track.id));
        if (candidates.length !== 1) return {connected: true};
        const audio = candidates[0], probe = window.medContentProbe;
        const {context, analyser} = probe;
        if (probe.stream !== stream) {
          probe.source?.disconnect();
          probe.source = context.createMediaStreamSource(stream);
          probe.source.connect(analyser);
          probe.stream = stream;
        }
        const values = new Float32Array(analyser.fftSize); analyser.getFloatTimeDomainData(values);
        const content = [];
        for (let start = 0; start < values.length; start += 4096) {
          content.push(window.medSawtoothContent(values.subarray(start, start + 4096), context.sampleRate));
        }
        return {connected: true, trackId: track.id, ssrc: String(audio.ssrc),
          decodedSamples: audio.totalSamplesReceived || 0,
          concealedSamples: audio.concealedSamples ?? null,
          packets: audio.packetsReceived || 0, bytes: audio.bytesReceived || 0,
          lost: audio.packetsLost || 0, jitterSeconds: audio.jitter || 0,
          content, contentSampleRate: context.sampleRate};
      }, id);
      sample.elapsedMs = Math.round(performance.now() - started);
      sample.atMs = startedAt + sample.elapsedMs;
      if (!sample.connected && await sourceDone()) { sourceCompleted = true; break; }
      if (outageFile && !outage) {
        const marker = await readFile(outageFile, "utf8").then(JSON.parse).catch(error => {
          if (error.code !== "ENOENT") throw error;
        });
        if (marker) outage = {started: marker.started_at_ms, deadline: marker.started_at_ms + Number(outageBudget)};
      }
      const active = !sourceState || !previousSource || sourceState.sample > previousSource.sample;
      sample.verdict = observeMedia(previous, sample, {active, done: sourceState?.done}, outage);
      if (sample.verdict.status === "media_failed") firstFailure ||= sample.verdict;
      observations.push(sample); previous = sample; previousSource = sourceState;
      await writeFile(metrics, JSON.stringify({startedAt,
        elapsedMs: sample.elapsedMs, observations, firstFailure, status:"incomplete"}));
      if (firstFailure) break;
      await delay(1000);
    }
    if (firstFailure) {
      await writeFile(metrics, JSON.stringify({startedAt, elapsedMs: performance.now() - started,
        observations, firstFailure, status:"failed", stopped:true, stopReason:"media_failure"}));
      throw Error("Preview media failed: " + firstFailure.cause);
    }
    assert.ok(sourceCompleted || await access(stop).then(() => true, () => false),
      "actual source completion or capture coordinator stopped viewer");
    assert.ok(observations.length >= 2, "multiple actual media observations");
    await writeFile(metrics, JSON.stringify({startedAt, elapsedMs: performance.now() - started,
      observations, status:"complete", firstFailure:null, stopped: true, stopReason: sourceCompleted ? "source_complete" : "coordinator"}));
  }
} finally { await browser.close(); }
