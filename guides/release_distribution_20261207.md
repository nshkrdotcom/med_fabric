# Public software distribution — 2026-12-07

The following six software packages were published and their official Hex archive SHA-256 values verified against the exact prepared artifacts. Tags point to the source commit for the package, not the later smoke-lock commit.

| Package | Version | Source commit | Official archive SHA-256 |
|---|---|---|---|
| `med_ex` | `0.7.1` | `6d6defa7491d251bd7a5ec15c910dad7fe440fd7` | `597ae4a864bee3f1c0fdf992787ea63480e67a6c8d109d33a05d76c9b7438911` |
| `med_ex_opus` | `0.4.1` | `6d6defa7491d251bd7a5ec15c910dad7fe440fd7` | `0b308b50cfb4b627b4d6724381417e617d044b792def1656a3b3b5342184a695` |
| `med_ex_rtc` | `0.3.3` | `6d6defa7491d251bd7a5ec15c910dad7fe440fd7` | `9eab2dff5e5adb15b5bd61f39a63e886a3da633dbc5c1579e4126acba322779e` |
| `mf_exam` | `0.6.1` | `91cbadb8cd8d53e7a158fcca4bd3f58059cfe01d` | `887f4126998fa6f3ad44a5cba53411d5c97a18812854f39111248a78955c47be` |
| `mf_handheld` | `0.6.1` | `91cbadb8cd8d53e7a158fcca4bd3f58059cfe01d` | `e9a7e2adf203ae24732deb6942b61f1adce031f604029494d873e3544245780e` |
| `mf_preview` | `0.6.1` | `91cbadb8cd8d53e7a158fcca4bd3f58059cfe01d` | `c25562e3200e6b972224df7fa89bd9e797f7105e9349d7af25160aa1b41ea7bd` |

The existing detached `examples/hex_smoke` consumer resolved all six exact official Hex locks, compiled and passed its smoke tests. This is package/API integration evidence only.

## Qualification boundary

The coordinated release qualification remains incomplete. The integrated run failed the Opus hard-BEAM-kill guardian-retirement test (a focused rerun passed; intermittent failure/root cause unresolved) and Preview formatting (pre-existing formatting corrected). The run was interrupted in the leaf graph. Both long soaks and remaining unexecuted native/installed gates were not run. The focused Opus rerun also emitted a build clock-skew warning. This distribution is not a qualified clinical deployment, physical durability result, or owner/DBA approval. Existing fail-closed recovery and authority requirements remain binding. Open source and deployment findings remain recorded in the reliability specification and implementation status.

The maintainer dependency advisory warnings for `hex_core` 0.21.1 remain open; no dependency security fix is claimed.

## Maintainer tooling security follow-up

The repository maintainer tooling now uses Weld 0.20.4 and Hex Core 0.22.0, addressing CVE-2026-141137 and CVE-2026-141265 in the former tooling dependency. The six published MED package artifacts, versions, release tags and clinical qualification boundaries are unchanged.
