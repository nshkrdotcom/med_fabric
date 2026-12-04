// Independent Preview browser proof; no Exam, SQL or remote browser needed.
import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {createHmac, randomBytes} from "node:crypto";
import {once} from "node:events";
import {mkdtemp, writeFile, rm, stat} from "node:fs/promises";
import {createServer} from "node:http";
import {tmpdir} from "node:os";
import {dirname, isAbsolute, join, resolve} from "node:path";
import {fileURLToPath} from "node:url";
import {setTimeout as delay} from "node:timers/promises";
import {chromium} from "playwright";
import {previewSignal, rtpStats} from "./media.mjs";
import {toneHz} from "./microphone.mjs";

const args = process.argv.slice(2);
function option(name) {
  const index = args.indexOf(name);
  assert.ok(index >= 0 && args[index + 1] && !args[index + 1].startsWith("--"), `${name} VALUE required`);
  return args[index + 1];
}
const project = resolve(option("--project")), evidence = option("--evidence");
assert.ok(isAbsolute(evidence), "--evidence must be an absolute new JSON path");
const relay = args.includes("--relay"), secret = randomBytes(32).toString("hex");
const identity = randomBytes(12).toString("hex");
const source = {acquisition: `preview-${identity}`, source_kind: "device", profile: "paired_exam",
  generation: "1", source_epoch: "0", descriptor_ref: "a".repeat(64)};
const iceServers = relay ? [{urls: process.env.MED_EX_RTC_TURN_URL,
  username: process.env.MED_EX_RTC_TURN_USERNAME, credential: process.env.MED_EX_RTC_TURN_CREDENTIAL}] : [];
if (relay) for (const value of Object.values(iceServers[0])) assert.ok(value, "owned relay credentials required");
const privateDir = await mkdtemp(join(tmpdir(), "mf-preview-browser-"));
const configPath = join(privateDir, "fixture.json");
let child, browser, web, feedRunning = false, feedTask, renewTimer;
let lineBuffer = "", lines = [], pending = [], childExit;
let issued = 0, token = "", feeds = 0, feedFailures = 0, previewPort;
const started = Date.now();
let interrupted = false;
function interrupt() {
  interrupted = true; process.exitCode = 130; feedRunning = false;
  child?.kill("SIGTERM"); void browser?.close().catch(() => {});
  for (const item of pending) { clearTimeout(item.timer); item.reject(Error("Preview fixture interrupted")); }
  pending = [];
}
process.once("SIGINT", interrupt); process.once("SIGTERM", interrupt);

function sign() {
  issued = Math.max(Date.now(), issued + 1);
  const claims = {...source, purpose: "monitor", viewer: "browser", viewer_session: identity,
    issued_at_ms: String(issued), expires_at_ms: String(issued + 25_000), nonce: randomBytes(8).toString("hex")};
  // All values are strings; canonical object keys use code-point ordering.
  const payload = Buffer.from(JSON.stringify(Object.fromEntries(Object.entries(claims).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0))));
  token = `${payload.toString("base64url")}.${createHmac("sha256", secret).update(payload).digest("base64url")}`;
}
function fixtureLine(prefix, timeout = 20_000) {
  const existing = lines.findIndex(line => line.startsWith(prefix));
  if (existing >= 0) return Promise.resolve(lines.splice(existing, 1)[0].slice(prefix.length));
  return new Promise((resolveLine, reject) => {
    const item = {prefix, resolveLine, reject};
    item.timer = setTimeout(() => {
      pending = pending.filter(other => other !== item);
      reject(Error(`fixture response missing: ${prefix}`));
    }, timeout);
    pending.push(item);
  });
}
function stdout(chunk) {
  lineBuffer += chunk;
  if (lineBuffer.length > 65_536) { child.kill("SIGTERM"); return; }
  for (;;) {
    const newline = lineBuffer.indexOf("\n"); if (newline < 0) break;
    const line = lineBuffer.slice(0, newline); lineBuffer = lineBuffer.slice(newline + 1);
    if (!line.startsWith("PREVIEW_FIXTURE_")) continue;
    const index = pending.findIndex(item => line.startsWith(item.prefix));
    if (index >= 0) {
      const [item] = pending.splice(index, 1); clearTimeout(item.timer);
      item.resolveLine(line.slice(item.prefix.length));
    } else if (lines.length < 16) lines.push(line);
  }
}
async function freePort() {
  const server = createServer(); server.listen(0, "127.0.0.1"); await once(server, "listening");
  const port = server.address().port; await new Promise(done => server.close(done)); return port;
}
async function request(operation, body, extra = {}) {
  const response = await fetch(`http://127.0.0.1:${previewPort}/${operation}`, {
    method: "POST", headers: {authorization: `Bearer ${secret}`, connection: "close", "x-acquisition": source.acquisition,
      "content-type": operation === "feed" ? "application/octet-stream" : "application/json", ...extra},
    body: operation === "feed" ? body : JSON.stringify({...body, token}),
    signal: AbortSignal.timeout(operation === "close" ? 11_000 : operation === "offer" ? 13_000 : 2_000)
  });
  const bytes = await response.text(); assert.ok(bytes.length <= 65_536, "bounded fixture response");
  assert.equal(response.status, 200, `Preview ${operation} accepted`); return JSON.parse(bytes);
}
function frame(sequence) {
  const bytes = Buffer.alloc(1_968); bytes.write("MEX1"); bytes[4] = 1;
  bytes.writeUInt16BE(48, 6); bytes.writeUInt32BE(3, 8);
  bytes.writeBigUInt64BE(BigInt(sequence), 20); bytes.writeBigUInt64BE(BigInt(sequence * 960), 28);
  bytes.writeUInt32BE(960, 36); bytes.writeUInt32BE(1_920, 40);
  for (let sample = 0; sample < 960; sample++)
    bytes.writeInt16LE(Math.round(8_000 * Math.sin(2 * Math.PI * toneHz * (sequence * 960 + sample) / 48_000)), 48 + sample * 2);
  return bytes;
}
async function feed() {
  let sequence = 0;
  while (feedRunning) {
    try {
      await request("feed", frame(sequence++), {"x-source-kind": source.source_kind, "x-profile": source.profile,
        "x-generation": source.generation, "x-source-epoch": source.source_epoch, "x-descriptor-ref": source.descriptor_ref});
      feeds++;
    } catch { feedFailures++; }
    await delay(20);
  }
}

try {
  await stat(evidence).then(() => { throw Error("evidence path must be new"); }, error => {
    if (error.code !== "ENOENT") throw error;
  });
  await stat(join(project, "mix.exs")); previewPort = await freePort();
  await writeFile(configPath, JSON.stringify({port: previewPort, secret, relay, ice_servers: iceServers}), {mode: 0o600, flag: "wx"});
  const fixture = resolve(dirname(fileURLToPath(import.meta.url)), "../preview_browser_fixture.exs");
  // Source projects load their existing selector policy before Mix reads the
  // project. Installed consumers have no workspace selector module.
  const selector = resolve(project, "../../config/sources.exs");
  const sourceProject = await stat(selector).then(value => value.isFile(), error => {
    if (error.code === "ENOENT") return false; throw error;
  });
  const command = sourceProject ? "elixir" : "mix";
  const commandArgs = sourceProject ? ["-r", selector, "-S", "mix"] : [];
  const env = {...process.env, MIX_ENV: "test"};
  // A detached consumer has a fresh test build. Keep native compilation
  // outside the deadline for the live fixture to come up.
  child = spawn("timeout", ["--signal=TERM", "--kill-after=10s", "300s", command, ...commandArgs, "compile"],
    {cwd: project, env, stdio: "inherit"});
  childExit = once(child, "exit").then(([code, signal]) => ({code, signal}));
  assert.equal((await childExit).code, 0, "Preview fixture test build completed");

  child = spawn(command, [...commandArgs, "run", "--no-start", "--no-compile", fixture], {cwd: project,
    env: {...env, MF_PREVIEW_FIXTURE_INPUT: configPath}, stdio: ["pipe", "pipe", "pipe"]});
  child.stdout.setEncoding("utf8"); child.stdout.on("data", stdout);
  child.stderr.on("data", () => {}); // Do not echo configuration or SDP.
  childExit = new Promise(resolveExit => {
    child.once("exit", (code, signal) => {
      resolveExit({code, signal});
      for (const item of pending) { clearTimeout(item.timer); item.reject(Error("Mix fixture exited before its response")); }
      pending = [];
    });
    child.once("error", error => { resolveExit({error: error.code}); for (const item of pending) item.reject(Error("Mix fixture failed to start")); });
  });
  const ready = JSON.parse(await fixtureLine("PREVIEW_FIXTURE_READY "));
  assert.equal(ready.port, previewPort); sign();
  web = createServer(async (req, res) => {
    try {
      if (req.method === "GET" && req.url === "/") {
        res.writeHead(200, {"content-type": "text/html", "cache-control": "no-store"});
        res.end('<!doctype html><title>Preview qualification</title><section id="live-preview"><audio autoplay></audio></section>');
      } else if (req.method === "POST" && req.url === "/offer") {
        const parts = []; let count = 0;
        for await (const chunk of req) { count += chunk.length; assert.ok(count <= 40_960); parts.push(chunk); }
        const answer = await request("offer", JSON.parse(Buffer.concat(parts)));
        res.writeHead(200, {"content-type": "application/json", "cache-control": "no-store"}); res.end(JSON.stringify(answer));
      } else { res.writeHead(404); res.end(); }
    } catch { res.writeHead(503); res.end("Fixture refused"); }
  });
  web.listen(0, "127.0.0.1"); await once(web, "listening");
  browser = await chromium.launch({args: ["--autoplay-policy=no-user-gesture-required"]});
  const page = await browser.newPage(); await page.goto(`http://127.0.0.1:${web.address().port}/`);
  await page.evaluate(async options => {
    const element = document.querySelector("#live-preview");
    const pc = new RTCPeerConnection(options); element.medExPeer = pc;
    pc.ontrack = event => { element.querySelector("audio").srcObject = new MediaStream([event.track]); };
    pc.addTransceiver("audio", {direction: "recvonly"}); await pc.setLocalDescription(await pc.createOffer());
    await new Promise((done, reject) => {
      if (pc.iceGatheringState === "complete") return done();
      const timer = setTimeout(() => reject(Error("gathering deadline")), 7_000);
      pc.addEventListener("icegatheringstatechange", () => {
        if (pc.iceGatheringState === "complete") { clearTimeout(timer); done(); }
      });
    });
    const response = await fetch("/offer", {method: "POST", body: JSON.stringify({sdp: pc.localDescription.sdp})});
    if (!response.ok) throw Error("Preview offer refused");
    const answer = await response.json(); await pc.setRemoteDescription({type: "answer", sdp: answer.sdp});
  }, {iceServers, iceTransportPolicy: relay ? "relay" : "all"});
  renewTimer = setInterval(() => { sign(); void request("renew", {}).catch(() => { feedFailures++; }); }, 8_000);
  feedRunning = true; feedTask = feed();
  const rtp = await rtpStats(page, "#live-preview", relay), signal = await previewSignal(page);
  clearInterval(renewTimer); renewTimer = null; feedRunning = false; await feedTask;
  child.stdin.write("snapshot\n");
  const active = JSON.parse(await fixtureLine("PREVIEW_FIXTURE_SNAPSHOT "));
  assert.equal(active.native_peers, 1); assert.equal(active.native_pending_down, 3);
  assert.equal(active.viewers, 1); assert.equal(active.reservations, 1);
  const closed = await request("close", {}); assert.equal(closed.state, "closed");
  await page.evaluate(() => document.querySelector("#live-preview").medExPeer.close());
  let cleanup;
  const cleanupDeadline = performance.now() + 3_000;
  do {
    child.stdin.write("snapshot\n");
    cleanup = JSON.parse(await fixtureLine("PREVIEW_FIXTURE_SNAPSHOT ", Math.max(1, cleanupDeadline - performance.now())));
    if (Object.values(cleanup).every(value => value === 0)) break;
    await delay(20);
  } while (performance.now() < cleanupDeadline);
  assert.deepEqual(cleanup, {native_peers: 0, native_pending_down: 0, ports: 0, viewers: 0, reservations: 0});
  child.stdin.write("stop\n"); await fixtureLine("PREVIEW_FIXTURE_STOPPED", 15_000);
  const exit = await childExit; assert.equal(exit.code, 0);
  assert.ok(feeds > 10 && feedFailures === 0, "all admitted feeds and renewals succeeded");
  assert.ok(!interrupted, "qualification was not interrupted");
  const report = {schema: 1, status: "PASS", topology: "isolated-preview-local-browser", relay,
    started_at: new Date(started).toISOString(), completed_at: new Date().toISOString(),
    versions: ready.versions, browser: browser.version(), rtp, signal, feeds, feed_failures: feedFailures, active, cleanup};
  await writeFile(evidence, JSON.stringify(report, null, 2) + "\n", {mode: 0o600, flag: "wx"});
  process.stdout.write(`Preview ${relay ? "relay" : "direct"} browser proof completed.\n`);
} finally {
  if (renewTimer) clearInterval(renewTimer); feedRunning = false; if (feedTask) await feedTask;
  if (browser) await browser.close(); if (web) await new Promise(done => web.close(done));
  if (child?.pid && child.exitCode === null && child.signalCode === null) {
    child.kill("SIGTERM");
    const stopped = await Promise.race([childExit.then(() => true), delay(3_000).then(() => false)]);
    if (!stopped) { child.kill("SIGKILL"); await childExit; }
  }
  for (const item of pending) clearTimeout(item.timer);
  await rm(privateDir, {recursive: true, force: true});
  process.removeListener("SIGINT", interrupt); process.removeListener("SIGTERM", interrupt);
}
