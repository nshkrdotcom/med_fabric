# Isolation model

For the complete runtime and package integration diagrams, see the repository
[architecture guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/architecture_and_roadmap.md).

This guide defines the data, authorization and resource boundaries that keep
monitoring independent of authoritative recording.

## Authority and data

Run Preview in a separate BEAM and service user with its installed code and
private relay credential. Do not mount evidence/spool roots or give it database
credentials. It imports no Exam, Domain or Store owner. Raw capture, source
queues, protected durable groups, finalization and clinical review operate with
Preview absent, stalled, denied or killed.

The only feed form is derived mono 48 kHz s16le, 960 samples, 1,968 MEX1 bytes,
stream number 3. Authenticate the private bearer, acquisition, source kind and
profile, generation, source epoch and descriptor before fanout. Full
`Capability.source/1` identity indexes matching viewer tickets. A feed with no
eligible viewer is dropped without retaining a frame or allocating a peer.
Gain affects a disclosed derived rendition; it never changes raw source PCM.

Exam browser ingress may store a fresh, untrusted candidate in a bounded slot.
Its independent relay worker performs current source authorization before
publication. A staged frame is not a durable receipt or media authority.
Handheld instead offers its optional monitor only after a known local commit,
under a separately authorized monitor connection. Neither route uses preview
packets or RTP timestamps to establish evidence continuity or clinical clocks.

## Resource limits

| Boundary | Limit and ownership |
|---|---|
| Listener | Loopback HTTP/1; one acceptor and 12 finite connections; bounded request line, headers and body |
| Feed HTTP | Try-only eight requests, body ≤1,968 bytes, no feed allocation on excess |
| Signaling HTTP | Four independent requests, bounded SDP/JSON body and read deadline |
| Signaling operation | One request per viewer, four total; 8-second offer/close and 2-second status/renew absolute budgets |
| Peers | Default 32 total / four per exact source; configurable maxima 128 / 16, including pending creation |
| Per viewer | One latest frame, one coalesced wake, one pending encode, one encoder and one RTC handle |
| Frame rate | Atomic per-peer admission at most 100 frames per second |

The feed path looks up only the exact source index; it never scans every peer
for each packet or creates a fanout task. Each latest slot and wake is keyed by
viewer and unique registration ticket. Clearing the wake before taking the slot ensures a concurrent offer is either
consumed or leaves another wake. Stale releases cannot remove a
replacement ticket. A one-second sweep handles bounded incomplete negotiations
and dead request owners; it does not poll media.

The peer consumes its latest frame on a wake. While an encode is pending, it
retains at most one replacement. Matching completion triggers consumption of
that replacement. It checks exact operation ID, sample, current grant claims,
source identity and ≤200 ms local age before submission. A tokenized timer
closes expired or idle peers even without incoming traffic. The native RTC
lease independently expires at the signed grant deadline, including before
the first packet. A known stale packet is dropped without consuming a sequence
or shortening the lease; an unknown submission or renewal retires the peer.

## Retirement and uncertainty

Before allocating native resources, Feed marks the peer's reservation active.
A caller timeout does not return that capacity or spawn a replacement. It marks
the exact request retiring; the real owner remains responsible while its bounded
call settles. An admitted close has an eight-second physical cleanup budget, including RTC's
three-second observation, the encoder stop and matching DOWN, and Feed's bounded
quiescence acknowledgement. Its HTTP caller can stop waiting sooner when the
grant expires; this does not shorten physical ownership. Exam reserves an
eleven-second close watchdog for the proxy path. Temporary peers have a
nine-second supervisor shutdown allowance. Explicit close selects its response
after cleanup and carries the cleaned state into termination, so successful
cleanup runs once. Unknown cleanup stops the Preview OS domain and cannot turn into a
release during termination. Known cleanup releases the reservation. When native or RTC cleanup cannot be confirmed, its capacity remains
unavailable. An owner
exit alone is not substituted for proof that every native resource is quiescent.

Replacement closes the opaque RTC handle and stops/monitors the Opus owner. Only
after acknowledged retirement are old untagged encode messages drained and a
new encoder ID sequence started. Unknown stop/submit or an unexpected completion
retires the temporary peer. No resource is silently adopted by another viewer.

These bounds cover retained application payload and admitted work. They do not
assert a fixed kernel/network/runtime overhead or instantaneous remote packet
revocation. Qualification measures real sockets, Ports, processes, mailboxes
and memory under never-reply intake, ICE churn, stopped workers and cleanup
uncertainty. Persistent quarantine is visible unavailable capacity, not permission to allocate another native owner.

## Time and grants

The first successfully submitted source frame establishes media tick zero and
emitted packet sequence zero. Source sample gaps advance elapsed 48 kHz ticks
without consuming packet sequence. Only known RTC submission increments sequence;
RTC maps these counters modulo 2^16 and 2^32. Backward coordinates or changed
source identity require fresh origins; no source continuity is invented.

Signed grants last at most 25 seconds. Verified clock uncertainty ≤2 seconds is
subtracted once when deriving local monotonic expiry. A newer issue time and
nonce are required for renewal of the exact source/viewer/session. Replayed
capabilities, feed and status do not extend deadlines. Wall-clock discontinuity
invalidates a grant. Every allocation, signaling request, feed, encode and RTP
submission checks current authority independently. Already admitted work may
settle after expiry, and packets already in flight cannot be recalled.

## Required evidence

Qualify real PCM → pinned libopus → RTC → independent receiver, sequence/timestamp
gaps, independent viewers and changed grants, direct and relay-only TURN, exact
source fanout, coalesced wake races, malformed/oversized intake, viewer churn,
capacity saturation, provider kill/stall and actual cleanup. Run Preview in a
different OS process during both device and browser acquisition; kill/stall it
and verify sealed raw bytes and review playback remain exact. Talkback has its
own purpose, grant and transport and never reuses a monitor capability.

## Local package qualification entry points

The independent browser gate uses the actual Preview application, codec and RTC
in one disposable BEAM and a local Chromium receiver. It needs no Exam database:

```sh
node ops/browser/preview.mjs --project apps/preview --evidence /private/new/direct.json
python3 build_support/host_inputs.py relay --mode static -- node ops/browser/preview.mjs --project apps/preview --evidence /private/new/relay.json --relay
```

Run these from the Fabric repository root with pre-provisioned Mix dependencies,
Playwright/Chromium and, for the second command, the owned Coturn fixture. The
`--project` argument also accepts an independent installed-consumer project.
The harness signs synthetic authority, submits real MEX1 PCM, checks decoded
997 Hz audio using the existing browser oracle, verifies both selected relay
candidates in relay mode, and observes exact PC, ICE and DTLS DOWN plus Port,
viewer and reservation cleanup. Source projects load their existing dependency
selector policy before Mix; installed consumers do not need a sibling checkout.
It writes a result only after the behavioral assertions run. The existing remote
browser mode remains a separate deployment gate.

Run the deterministic A18 concurrency regression suites in isolated VMs:

```sh
(cd apps/preview && mix test test/feed_concurrency_test.exs)
(cd apps/preview && mix test test/peer_faults_test.exs)
(cd apps/exam && mix test test/preview_gateway_concurrency_test.exs)
```

`MF_FAULT_SOURCE_ROOT=/absolute/pinned/fabric` selects the pinned production
source for baseline reproduction. The test-only source-barrier helper instruments
exact real operations, not simulated ETS outcomes. It refuses missing or repeated
anchors. Kill/retirement scenarios check reusable capacity, transferred ownership,
late publication, clear fencing, changed-claims revocation and wake delivery.
Feed's bounded update/publish/take workload and Gateway's 64-registration churn
emit actual row, wake, queue and worker high-water records. The separate Peer
harness drives the real Endpoint, encoder and RTC receiver through identical
claims at accept_media, signed renewal during publication, revoked authority
and an answer delayed past grant/caller expiry. An assertion failure at an
observed barrier is defect evidence; a missing barrier is inconclusive. The
conditional slot/registration rewrite must wait for that evidence, then pass
the same external assertions. Source inspection or an uneventful soak cannot
qualify those interleavings.
