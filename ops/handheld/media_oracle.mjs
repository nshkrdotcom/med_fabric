// Pure qualification policy. Counter growth caused only by concealment is not RTP.
export function assessMedia(previous, point, source = {}) {
  if (source.done) return {status: "source_complete"};
  if (source.active === false) return {status: "upstream_inactive"};
  if (!point.connected) return {status: "media_failed", cause: "peer_disconnected"};
  if (!point.trackId || !point.ssrc) return {status: "media_failed", cause: "missing_audio_identity"};
  if (!previous) return {status: "startup"};
  if (point.trackId !== previous.trackId || point.ssrc !== previous.ssrc)
    return {status: "stream_changed"};
  const intervalMs = point.elapsedMs - previous.elapsedMs;
  if (!(intervalMs > 0)) return {status: "media_failed", cause: "invalid_interval"};
  const packets = point.packets - previous.packets, bytes = point.bytes - previous.bytes;
  const samples = point.decodedSamples - previous.decodedSamples;
  const concealed = point.concealedSamples == null || previous.concealedSamples == null ? null :
    point.concealedSamples - previous.concealedSamples;
  const progress = {intervalMs, packets, bytes, samples, concealed};
  if (!(packets > 0 && bytes > 0 && samples > 0))
    return {status: "media_failed", cause: "rtp_stalled", ...progress};
  if (concealed != null && samples <= concealed)
    return {status: "media_failed", cause: "concealment_only", ...progress};
  const windows = Array.isArray(point.content) ? point.content : [];
  if (source.silence === true) {
    if (!(windows.length === 8 && windows.every(window => window.rms <= 0.01)))
      return {status: "media_failed", cause: "unexpected_non_silence", ...progress};
    return {status: "silence", ...progress};
  }
  // Cover most of the RTP observation interval. A single window may land
  // entirely inside concealment even while the interval carries real audio.
  const matches = windows.filter(window => window.rms > 0.01 && window.correlation >= 0.55);
  if (!(windows.length === 8 && matches.length >= 5))
    return {status: "media_failed", cause: "synthetic_content_mismatch", ...progress};
  return {status: "progress", ...progress};
}

export function observeMedia(previous, point, source, outage) {
  const verdict = assessMedia(previous, point, source);
  if (verdict.status === "media_failed" && outage &&
      verdict.cause !== "invalid_interval" &&
      point.atMs >= outage.started && point.atMs < outage.deadline) {
    return {...verdict, status: "controlled_transport_outage"};
  }
  return verdict;
}

// Independent RDP1 source: sample step 37 modulo 65536 at 48 kHz.
// Phase and gain are unknown across RTP startup; normalized correlation is not.
export function sawtoothContent(values, sampleRate) {
  if (!values.length || !(sampleRate > 0)) return {rms: 0, correlation: 0};
  const mean = values.reduce((a, b) => a + b, 0) / values.length;
  const centered = Float64Array.from(values, value => value - mean);
  const energy = centered.reduce((sum, value) => sum + value * value, 0);
  const offsets = centered.map((_, i) => (i * 37 * 48000 / sampleRate) % 65536);
  let correlation = 0;
  for (let phase = 0; phase < 65536; phase += 512) {
    let cross = 0, sum = 0, squared = 0;
    for (let i = 0; i < offsets.length; i++) {
      const shifted = phase + offsets[i];
      const x = shifted >= 65536 ? shifted - 65536 : shifted;
      cross += centered[i] * x;
      sum += x;
      squared += x * x;
    }
    const referenceEnergy = squared - sum * sum / offsets.length;
    if (energy > 0 && referenceEnergy > 0)
      correlation = Math.max(correlation, cross / Math.sqrt(energy * referenceEnergy));
  }
  return {rms: Math.sqrt(energy / values.length), correlation};
}
