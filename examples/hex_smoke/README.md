# Six-package installed smoke

This private Mix consumer checks dependency resolution, installed package
contents and API integration for the six coordinated release candidates:

| Package | Version | Artifact owner |
|---|---|---|
| med_ex | 0.6.0 | Weld prepared SDK |
| med_ex_opus | 0.4.0 | Direct Mix provider |
| med_ex_rtc | 0.3.2 | Direct Mix provider |
| mf_exam | 0.5.0 | Weld-composed clinical host |
| mf_handheld | 0.5.0 | Direct Mix client |
| mf_preview | 0.5.0 | Direct Mix sidecar |

Copy this directory to a directory outside both repositories. Resolve it against
the authenticated signed candidate registry during qualification, then against
the official registry after the separately authorized release. Keep exact locks
and archive/checksum identities. Candidate checksums are generated from actual
archives; no checksum is guessed or copied from an earlier release. The
checked-in smoke lock is from an older release; generate a genuine lock against
the selected authenticated candidate registry, or the official registry after
publication. Do not treat the old lock as proof of this package set.

```sh
mix deps.get
mix compile --warnings-as-errors
mix test --warnings-as-errors
```

Once the exact lock exists, repeat dependency resolution with `--check-locked`.
Elixir 1.20, compatible OTP, native compiler, make, pkg-config, OpenSSL development
headers and loopback UDP are required. The Opus package verifies its pinned source
before every cache use. An explicitly selected offline source must be absolute,
readable and match the pin.

Tests check API revision 3, Exam-owned browser assets, absence of SDK browser
assets, a synthetic PLX reading through the SDK typed-value codec, and actual PCM encoding
and RTP delivery through isolated Preview ownership and the concrete Opus/RTC
capabilities. Preview uses a bounded purpose/source/generation/viewer capability;
no application-global provider selection exists. The local test listener uses an
ephemeral port. These smoke tests require neither a database nor a browser; they
do not replace the detached native browser, PostgreSQL/HAPI, TLS, loss/recovery,
conditional-create or full duration ext4 qualification gates.

This combined consumer is a dependency-resolution and API smoke fixture. It is
not a production process layout or proof of OS process isolation. The authoritative
MedEx, Exam and Handheld closures add no application-owned or third-party NIF
dependencies; OTP itself can use native implementations. Opus uses an external
C Port process. RTC's `ex_webrtc` closure includes native `ex_dtls`, `ex_libsrtp`
and `shmex` code, so production Preview must run in its own OS BEAM, with no
clinical database or raw-evidence access. A separate supervisor within Exam's VM does
not provide OS process isolation.

The executable consumer must load safe Logger settings explicitly: dependency
project configuration is not automatically imported. Use `config :logger,
level: :info`, the installed Exam Phoenix parameter filters, and the installed
Exam/Preview runtime configuration. Each host installs its own narrow privacy
filter before listeners start; the SDK and providers do not configure Logger.

**License:** [MIT](LICENSE).
