# Pinned playback response handoff review

This is a source review, not an A12 measurement or qualification receipt. The
actual sources below were retrieved from the official Hex package endpoint and
their archive SHA-256 values were checked against the existing Exam lock. The
BEAM, PostgreSQL and HTTP qualification runs have not been executed here.

## Exact dependency inputs

The outer archive hashes are the final checksum fields of the corresponding
entries in `apps/exam/mix.lock`. Recheck the committed lock before reproducing
this review. A dependency update invalidates the conclusions until reviewed.

| Package | Official source archive | Verified outer archive SHA-256 |
| --- | --- | --- |
| Plug 1.20.4 | `https://repo.hex.pm/tarballs/plug-1.20.4.tar` | `96ee42c0b8b35bcb14e3e65afb85abe9bb7745a8576e8c602802bbb01e5acf72` |
| Bandit 1.15.0 | `https://repo.hex.pm/tarballs/bandit-1.15.0.tar` | `e3b29c4a5107f4bf7dfaa263c50b9b97ddcc132622197c110e2e10a921641c44` |
| Thousand Island 1.6.0 | `https://repo.hex.pm/tarballs/thousand_island-1.6.0.tar` | `4d4720470f091fc21a1311777c2ac66916c43621bffc068590c9f9bb3cd057a3` |

These are dependency archive identities, not hashes of built Fabric artifacts.
The release resolver must still produce and verify its real target lock and
installed dependencies. Review the selected installed versions again if they
differ from these inputs.

## HTTP/1.1

`Plug.Conn.send_resp/1` in Plug `lib/plug/conn.ex` calls the selected adapter
synchronously. It replaces `resp_body` with the body returned by the adapter
and marks the connection sent only after that call returns.

Bandit `lib/bandit/adapter.ex`, `send_resp/4`, computes the encoded response,
calls `send_headers` followed by `send_data`, and returns `{:ok, nil, adapter}`.
The HTTP/1 transport in `lib/bandit/http1/socket.ex`, `send_data/3`, submits the
combined header and body data to `ThousandIsland.Socket.send/2` synchronously.
Its returned socket has an empty `send_buffer`. Thousand Island
`lib/thousand_island/socket.ex`, `send/2`, calls the transport directly; TCP
delegates to `:gen_tcp.send/2`, and TLS delegates to `:ssl.send/2`.

There is no separately enqueued Bandit HTTP/1 response body after this return
in the reviewed path. `Bandit.Pipeline.run/5` returns the transport to
`Bandit.HTTP1.Handler`, which can reuse the connection. The handler's default
garbage collection cadence is every five keep-alive requests. Unreachable
request heap data can therefore remain allocated after local handoff; releasing
a playback quota is not proof that its former request heap has been collected.

This establishes the application callback boundary. It does not establish the
OTP socket driver's buffering, TLS retention, kernel send queues, resident
memory, peer receipt or clinical delivery. Those remain host measurements.

## HTTP/2

Bandit `lib/bandit/http2/stream.ex`, `send_data/3`, converts iodata to a binary
and synchronously calls the connection process through `do_send_data/4`.
`lib/bandit/http2/handler.ex` retains the call's reply function while
`lib/bandit/http2/connection.ex` sends or queues the flow-controlled remainder.
`finish_data/7` replies successfully only when that remainder is empty. The
stream separately waits for its own send-window updates. A queued connection
send therefore keeps the stream's callback and playback reservation blocked
until completion or an error; it is not an immediate successful handoff to a
detached uncharged body worker.

There is a further limit to that acknowledgement: the reviewed connection's
`do_send_data/8` invokes `ThousandIsland.Socket.send/2` without matching its
return value before continuing to `finish_data/7`. Its successful reply alone
must not be interpreted as proof of a successful underlying socket send. The
HTTP/1 `send!` path explicitly handles a transport error. This observation does
not authorize a dependency patch or establish runtime fault behavior.

The connection has a 15-second pending-send budget, with progress-dependent
extension, and the stream uses its configured read timeout for its own window
wait. These are dependency flow-control mechanisms, not Fabric latency or
memory qualification. This review does not substitute for a real TLS/HTTP/2
measurement when that protocol is used for qualification.

## Apply the findings to A12

The production `AcquisitionWorkflow.with_segment/9` retains its root token
through the actual synchronous `send_resp` callback and sends token release in
an `after` clause. A keep-alive HTTP owner may remain alive after release.
The real HTTP driver must observe fresh root samples and prove a subsequent
request on the same connection succeeds without an inherited reservation.

`max_manifest_fixture.exs` exercises both actual 16 MiB index admission
boundaries and the ordinary native Store evidence budget. Its report makes no
global maximum-shape claim. The separate 64 MiB canonical grammar stress input
also remains necessary, along with the candidate SQL exact-cap and
cap-minus-one tests and the escaping/parity derivation.

`slow_playback_measurement.py` exercises actual HTTP/1.1 requests, a stopped
reader followed by a slow drain, real slot refusal, urgent control and exact
SDK-verified WAV bytes. The single legal segment can fit transport buffers
entirely before the reader resumes. A stopped reader alone does not prove
socket send-queue saturation. Preserve the observed samples, host/runtime
identity, actual response size, buffer values and source classification; report
only the lifetime and resource costs that were observed. Account for heap,
binary, driver/TLS and kernel retention, and requalify the 512 MiB quota unit
from evidence before marking A12 complete.
