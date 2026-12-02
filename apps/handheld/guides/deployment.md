# Deployment

Build `mf_handheld` directly with Mix for the device host. Its runtime
dependencies are MedEx and Gun/OTP TLS; Weld is not required. It has no dependency on Exam, private Fabric
components, Opus or RTC. Package-relative code and the CLI run from a relocated
consumer without either source checkout.

Use the pinned supported Elixir/OTP toolchain, a service-owned local spool and
an OS with verified `flock` semantics. Restrict the credential/CA files and root
to the service user. Use explicit approved endpoints, peer/hostname verification
and finite source/byte/session budgets. Monitoring is optional and may be absent.
Do not place an evidence spool under an untrusted writer's directory or allow
multiple writable processes for the same acquisition.

Before upgrading from an earlier revision, inventory databases, spool and
evidence roots and credential authorities by metadata only. Protect non-disposable state in
approved checksummed offline archives and verify recoverability. Provision a
new namespace for revision 3. A reset or deletion requires explicit operator
approval; the application never performs one.

A coordinated restore compares deployment identity, server journal/index and
manifest inventory, database receipt projection, local ACK/source watermark and
retained coverage. An older server backup can omit bytes already reclaimed by a
device. Account for post-backup acquisitions, decisions and external effects,
including missing newer intent rows. Do not resume writable acquisition when
those facts cannot be established. Preserve and quarantine the affected scope;
if its extent is unknown, keep the deployment non-writable.

Qualify the actual direct package tar, exact dependency locks and source oracle.
Required system lanes include TLS denial, two competing spool owners, lost ACK,
source/ACK/install/deletion crashes, real filesystem exhaustion, monitor kill and
suspension, unknown command/readback, reconnect, and clean 1,740-second ext4 runs
with Preview off and isolated Preview on. Exercise the 16-operation stream
credit cap, independent audio/ECG owners, five-frame immutable audio batches,
one-frame ECG batches, the 2,000 ms lag guard,
and measured bounded wake/reclamation work. Include partially covered batch
recovery, P ahead of L, source/indexed wake races, zero-credit drain without a
next frame, and loss of the mandatory DeviceControl owner.
Record outcomes as PASS/FAIL/BLOCKED/NOT RUN with exact artifact identities. A
synthetic source test does not establish clinical or physical-device readiness.
