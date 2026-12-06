<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_fabric/main/apps/preview/assets/preview.svg" alt="Med Fabric Preview logo" width="200" />
</p>

# Med Fabric Preview

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_fabric/tree/main/apps/preview"><img src="https://img.shields.io/badge/GitHub-mf__preview-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_fabric/blob/main/apps/preview/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/mf_preview"><img src="https://img.shields.io/hexpm/v/mf_preview" alt="mf_preview Hex version" /></a>
  <a href="https://hexdocs.pm/mf_preview/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="mf_preview HexDocs documentation" /></a>
</p>

> **Release note.** `mf_preview` 0.6.0 pairs the isolated monitoring,
> capability-grant, and fail-stop media-cleanup contracts with MedEx 0.7.0,
> `med_ex_opus` 0.4.0, and `med_ex_rtc` 0.3.2. These core interfaces are
> settling, though targeted refinements may still occur as operational
> experience grows.

`mf_preview` 0.6.0 provides optional, lossy live monitoring of an examination.
Run it in a separate OS BEAM without access to clinical databases, evidence
roots or source queues. It uses `med_ex_opus ~> 0.4.0` for encoding,
`med_ex_rtc ~> 0.3.2` for WebRTC and `med_ex ~> 0.7.0` for technical contracts.
It has no recording authority.

## Runtime and authority

The loopback Bandit listener, source-indexed `Feed`, `Registry` and temporary
peer supervisor enforce finite admission limits. Defaults are 32 total peers and
four per exact source. Each viewer has its own latest frame slot, coalesced wake,
encoder and opaque RTC handle. A frame feed never creates a peer. Only mono
48 kHz s16le, 960-sample, 1,968-byte MEX1 monitor frames are eligible.

Exam signs a capability for acquisition, source kind/profile, generation,
source epoch, descriptor, viewer and viewer session. Its lifetime is at most
25 seconds. Preview requires a verified relative clock uncertainty of at most
two seconds and subtracts it from the monotonic deadline. Feed, status, replayed
tokens and media activity never extend authority. Renewal requires a newer
Exam check for the exact same scope and a new nonce.

Preview checks authority and the local 200 ms freshness limit before encoding
and again before RTC submission. Replacing a grant invalidates pending encoded
packets. A tokenized authority deadline and a 65-second idle bound close silent
peers. RTC independently enforces the lease even before the first packet.
Previously admitted work may settle or emit after expiry.

## Bounded lifecycle

Feed admission is capped at eight HTTP requests; signaling has four independent
HTTP and operation slots. Authentication and admission precede body accumulation.
The listener has a finite 12-connection HTTP/1 budget. Feed fanout visits only
matching source tickets, overwrites one latest slot, and sends at most one wake.
There is no periodic media polling, per-frame task or raw-payload mailbox stream.

A peer admits one encode and one synchronous RTC submission at a time. Opus IDs
are consecutive positive u64 integers, starting at 1 in each encoder incarnation;
only successful admission consumes an ID. Replacement requires acknowledged
old-media retirement and old completion drain before a new encoder exists.
The RTP sequence/media timeline advances only after known successful submission.

A signaling timeout retires admission while the actual owner settles and cleans
up. It does not kill the owner and return a fresh slot. If resource quiescence
cannot be proved, the disposable Preview OS domain stops. Native/provider
failures are disposable media failures and never block acquisition or change
source evidence. Peers do not automatically restart with an old capability.

See [Getting started](https://github.com/nshkrdotcom/med_fabric/blob/main/apps/preview/guides/getting_started.md) and
[Isolation model](guides/isolation_model.md). Build and package directly with
Mix. Actual native encoder/receiver, separate-process failure isolation and
relay-only TURN require their own qualified environment; unit tests alone do
not establish those results.

**License:** [MIT](LICENSE).
