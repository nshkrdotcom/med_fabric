# 12 — Source inventory and reproducibility

Exact uploaded snapshot hashes (SHA-256). The inventory below is machine-generated from the extracted archives, organized by deepest Mix root. Root projects may compose child sources. This is scope evidence, not a claim of exhaustive manual line review. Generated/build/dependency directories were excluded from extraction.

- `med_ex-20261205-105649.zip` — `f49013da15d77f739c7f346d7d1a1868a5479657982e3a85e2cb5bf49c788727` (18,110,746 bytes)
- `med_fabric-20261205-105649.zip` — `b66d23dea435144f7c98d67e3e660ed3f1a62dfaa0d34779145c16e737f018be` (16,285,588 bytes)

## Mix project scope

| Repository | Mix root | .ex | .exs (including mix.exs) | .ex LOC |
|---|---|---:|---:|---:|
| `med_ex` | `/` | 0 | 44 | 0 |
| `med_ex` | `core/med_capture` | 10 | 17 | 4,061 |
| `med_ex` | `core/med_core` | 23 | 19 | 3,118 |
| `med_ex` | `examples/standalone_owner` | 2 | 5 | 580 |
| `med_ex` | `extensions/med_ex_opus` | 2 | 7 | 331 |
| `med_ex` | `extensions/med_ex_rtc` | 1 | 6 | 609 |
| `med_ex` | `tools/maintainer` | 0 | 5 | 0 |
| `med_fabric` | `/` | 0 | 39 | 0 |
| `med_fabric` | `apps/exam` | 37 | 56 | 8,591 |
| `med_fabric` | `apps/handheld` | 15 | 23 | 6,169 |
| `med_fabric` | `apps/preview` | 7 | 14 | 1,797 |
| `med_fabric` | `core/domain` | 5 | 6 | 472 |
| `med_fabric` | `core/interop` | 4 | 8 | 512 |
| `med_fabric` | `core/store` | 17 | 12 | 4,585 |
| `med_fabric` | `examples/clinical_core` | 0 | 3 | 0 |
| `med_fabric` | `examples/hex_smoke` | 0 | 4 | 0 |
| `med_fabric` | `tools/maintainer` | 0 | 1 | 0 |

**Total:** 17 Mix roots; 30,825 `.ex` lines (physical files counted once). Counts include all `.ex` files, not only library directories.


## med_ex — /

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `.credo.exs`
- `.formatter.exs`
- `.tool-versions`
- `build_support/archive_registry.exs`
- `build_support/boundary_check.exs`
- `build_support/candidate_resume_test.py`
- `build_support/characterize_release.exs`
- `build_support/check_architecture.exs`
- `build_support/check_architecture.sh`
- `build_support/check_consumers.exs`
- `build_support/check_consumers.sh`
- `build_support/check_srtp_source.sh`
- `build_support/composition.exs`
- `build_support/consumer_smoke.exs`
- `build_support/detached_artifacts.exs`
- `build_support/ecosystem_graph.exs`
- `build_support/ecosystem_graph_test.exs`
- `build_support/ecosystem_report.exs`
- `build_support/host_inputs.py`
- `build_support/host_inputs_test.py`
- `build_support/module_ownership.exs`
- `build_support/prepare_candidates.sh`
- `build_support/prepare_qualification.sh`
- `build_support/prepare_srtp_input.sh`
- `build_support/project_qc.exs`
- `build_support/public_api.exs`
- `build_support/qualification_command.sh`
- `build_support/qualification_process.py`
- `build_support/qualification_receipt.exs`
- `build_support/qualification_scope.exs`
- `build_support/qualification_sources.exs`
- `build_support/qualification_sources_test.exs`
- `build_support/qualify_ecosystem.exs`
- `build_support/qualify_ecosystem.sh`
- `build_support/qualify_projects.sh`
- `build_support/qualify_sources.sh`
- `build_support/receipt_fixture.sh`
- `build_support/release_inputs.exs`
- `build_support/release_launcher_test.py`
- `build_support/release_report.exs`
- `build_support/release_resume_test.py`
- `build_support/run_project_qc.exs`
- `build_support/seed_srtp.exs`
- `build_support/source_matrix_report.exs`
- `build_support/stage_srtp_payload.py`
- `build_support/stage_srtp_payload_test.py`
- `build_support/weld.exs`
- `build_support/with_host_lock.sh`
- `build_support/workspace.exs`
- `build_support/workspace_test.exs`
- `mix.exs`
- `mix.lock`
- `qualification/benchmark_reconnect.exs`
- `qualification/benchmark_reconnect_worker.exs`
- `qualification/check_installed.sh`
- `qualification/check_ordering_model.py`
- `qualification/generate_vectors.py`
- `qualification/golden_vectors_test.mjs`
- `qualification/power_loss_fixture.py`
- `qualification/power_loss_worker.exs`
- `qualification/test_power_loss_fixture.py`
- `qualification/test_verify_artifact.py`
- `qualification/verify_artifact.py`
- `qualification/verify_outputs.py`
- `qualification/with_enospc_fixture.sh`
- `test/architecture/boundary_test.exs`
- `test/architecture/cli_recorder_test.exs`
- `test/architecture/consumer_check_test.exs`
- `test/architecture/docs_hook_test.exs`
- `test/architecture/public_api_test.exs`
- `test/architecture/qualification_receipt_test.exs`
- `test/architecture/qualification_scope_test.exs`
- `test/prepare_candidates_test.py`
- `test/projection/sdk_test.exs`
- `test/projection/test_helper.exs`
- `test/qualification_command_test.py`
- `test/qualify_projects_test.py`
- `test/receipt_fixture_test.py`
- `test/test_helper.exs`
- `tools/cli_recorder.exs`

## med_ex — core/med_capture

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `core/med_capture/lib/med_ex/recording_plan.ex`
- `core/med_capture/lib/med_ex/storage/effective_uid.ex`
- `core/med_capture/lib/med_ex/storage/file.ex`
- `core/med_capture/lib/med_ex/storage/journal.ex`
- `core/med_capture/lib/med_ex/storage/objects.ex`
- `core/med_capture/lib/med_ex/storage/preflight.ex`
- `core/med_capture/lib/med_ex/storage/records.ex`
- `core/med_capture/lib/med_ex/storage/root_authority.ex`
- `core/med_capture/lib/med_ex/storage.ex`
- `core/med_capture/lib/med_ex/stream_writer.ex`
- `core/med_capture/mix.exs`
- `core/med_capture/test/base_only_test.exs`
- `core/med_capture/test/bounded_regular_file_test.exs`
- `core/med_capture/test/effective_uid_test.exs`
- `core/med_capture/test/host_integration_test.exs`
- `core/med_capture/test/recording_plan_test.exs`
- `core/med_capture/test/root_authority_test.exs`
- `core/med_capture/test/staging_headroom_test.exs`
- `core/med_capture/test/startup_privacy_test.exs`
- `core/med_capture/test/storage_conformance_test.exs`
- `core/med_capture/test/storage_contract_test.exs`
- `core/med_capture/test/storage_enospc_test.exs`
- `core/med_capture/test/storage_v4_test.exs`
- `core/med_capture/test/stream_writer_test.exs`
- `core/med_capture/test/support/fixture_helper.exs`
- `core/med_capture/test/test_helper.exs`
- `core/med_capture/test/wav_test.exs`

## med_ex — core/med_core

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `core/med_core/lib/med_ex/canonical_json.ex`
- `core/med_core/lib/med_ex/checkpoint_schedule.ex`
- `core/med_core/lib/med_ex/clock_align.ex`
- `core/med_core/lib/med_ex/contract.ex`
- `core/med_core/lib/med_ex/contract_rules.ex`
- `core/med_core/lib/med_ex/control_interlock.ex`
- `core/med_core/lib/med_ex/format/wav.ex`
- `core/med_core/lib/med_ex/frame_fingerprint.ex`
- `core/med_core/lib/med_ex/integrity_span.ex`
- `core/med_core/lib/med_ex/measurement_event.ex`
- `core/med_core/lib/med_ex/receipt.ex`
- `core/med_core/lib/med_ex/recording_limits.ex`
- `core/med_core/lib/med_ex/sample_frame.ex`
- `core/med_core/lib/med_ex/segment_ref.ex`
- `core/med_core/lib/med_ex/serialization.ex`
- `core/med_core/lib/med_ex/signal_format.ex`
- `core/med_core/lib/med_ex/staged.ex`
- `core/med_core/lib/med_ex/status_event.ex`
- `core/med_core/lib/med_ex/stream_cursor.ex`
- `core/med_core/lib/med_ex/stream_index.ex`
- `core/med_core/lib/med_ex/stream_spec.ex`
- `core/med_core/lib/med_ex/wire/credit.ex`
- `core/med_core/lib/med_ex/wire/frame_v1.ex`
- `core/med_core/mix.exs`
- `core/med_core/test/canonical_json_test.exs`
- `core/med_core/test/clock_align_test.exs`
- `core/med_core/test/contracts_test.exs`
- `core/med_core/test/control_interlock_test.exs`
- `core/med_core/test/core_properties_test.exs`
- `core/med_core/test/credit_test.exs`
- `core/med_core/test/current_format_golden_test.exs`
- `core/med_core/test/frame_binding_test.exs`
- `core/med_core/test/frame_properties_test.exs`
- `core/med_core/test/receipt_progress_test.exs`
- `core/med_core/test/recording_limits_test.exs`
- `core/med_core/test/revision3_contract_test.exs`
- `core/med_core/test/semantic_vectors_test.exs`
- `core/med_core/test/signal_format_test.exs`
- `core/med_core/test/stream_cursor_test.exs`
- `core/med_core/test/test_helper.exs`
- `core/med_core/test/validation_shape_test.exs`
- `core/med_core/test/wire_frame_v1_test.exs`

## med_ex — examples/standalone_owner

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `examples/standalone_owner/capture.exs`
- `examples/standalone_owner/lib/root_owner.ex`
- `examples/standalone_owner/lib/standalone_owner.ex`
- `examples/standalone_owner/mix.exs`
- `examples/standalone_owner/test/owner_test.exs`
- `examples/standalone_owner/test/root_owner_test.exs`
- `examples/standalone_owner/test/test_helper.exs`

## med_ex — extensions/med_ex_opus

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `extensions/med_ex_opus/.formatter.exs`
- `extensions/med_ex_opus/c_src/build_native.sh`
- `extensions/med_ex_opus/c_src/opus_encoder.c`
- `extensions/med_ex_opus/lib/med_ex/opus/operation.ex`
- `extensions/med_ex_opus/lib/med_ex/opus/provider.ex`
- `extensions/med_ex_opus/mix.exs`
- `extensions/med_ex_opus/mix.lock`
- `extensions/med_ex_opus/test/build_test.py`
- `extensions/med_ex_opus/test/characterization/busy_port_driver.c`
- `extensions/med_ex_opus/test/characterization/port_submit.exs`
- `extensions/med_ex_opus/test/decode.c`
- `extensions/med_ex_opus/test/decoder_input_test.py`
- `extensions/med_ex_opus/test/native_io_test.c`
- `extensions/med_ex_opus/test/native_io_test.py`
- `extensions/med_ex_opus/test/native_protocol_test.py`
- `extensions/med_ex_opus/test/operation_test.exs`
- `extensions/med_ex_opus/test/provider_lifecycle_test.exs`
- `extensions/med_ex_opus/test/provider_test.exs`
- `extensions/med_ex_opus/test/test_helper.exs`

## med_ex — extensions/med_ex_rtc

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `extensions/med_ex_rtc/.formatter.exs`
- `extensions/med_ex_rtc/lib/med_ex/rtc/provider.ex`
- `extensions/med_ex_rtc/mix.exs`
- `extensions/med_ex_rtc/mix.lock`
- `extensions/med_ex_rtc/test/characterization/lifecycle_faults.exs`
- `extensions/med_ex_rtc/test/provider_test.exs`
- `extensions/med_ex_rtc/test/support/source_barrier.exs`
- `extensions/med_ex_rtc/test/test_helper.exs`

## med_ex — tools/maintainer

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `tools/maintainer/.formatter.exs`
- `tools/maintainer/mix.exs`
- `tools/maintainer/mix.lock`
- `tools/maintainer/test/projected_registry_test.exs`
- `tools/maintainer/test/test_helper.exs`
- `tools/maintainer/weld_evidence.exs`

## med_fabric — /

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `.formatter.exs`
- `.tool-versions`
- `build_support/archive_registry.exs`
- `build_support/check_srtp_source.sh`
- `build_support/host_inputs.py`
- `build_support/host_inputs_test.py`
- `build_support/prepare_qualification.sh`
- `build_support/prepare_srtp_input.sh`
- `build_support/project_qc.exs`
- `build_support/qualification_process.py`
- `build_support/receipt_fixture.sh`
- `build_support/run_project_qc.exs`
- `build_support/seed_srtp.exs`
- `build_support/stage_srtp_payload.py`
- `build_support/stage_srtp_payload_test.py`
- `build_support/weld.exs`
- `build_support/with_host_lock.sh`
- `build_support/workspace.exs`
- `build_support/workspace_test.exs`
- `config/runtime_test.exs`
- `config/sources.exs`
- `config/sources_test.exs`
- `mix.exs`
- `mix.lock`
- `onboard.sh`
- `ops/browser/check.mjs`
- `ops/browser/endpoint.mjs`
- `ops/browser/media.mjs`
- `ops/browser/microphone.mjs`
- `ops/browser/preview.mjs`
- `ops/check_hardening.exs`
- `ops/check_hardening_test.exs`
- `ops/core_host_fixture.sh`
- `ops/detached_artifacts.exs`
- `ops/detached_artifacts_test.exs`
- `ops/detached_consumers.sh`
- `ops/dev.sh`
- `ops/docs_hook_test.mjs`
- `ops/enroll_device.exs`
- `ops/handheld/browser_capture.mjs`
- `ops/handheld/cold_reconnect_client.exs`
- `ops/handheld/cold_reconnect_seed.exs`
- `ops/handheld/fault_build.exs`
- `ops/handheld/lab.exs`
- `ops/handheld/media_oracle.mjs`
- `ops/handheld/media_oracle_test.mjs`
- `ops/handheld/monitor_viewer.mjs`
- `ops/handheld/oracle.exs`
- `ops/handheld/oracle_test.exs`
- `ops/handheld/paired_review.mjs`
- `ops/handheld/process_lab.exs`
- `ops/handheld/process_lab_test.exs`
- `ops/handheld/soak.exs`
- `ops/handheld/soak_client.exs`
- `ops/handheld/soak_test.exs`
- `ops/handheld_acceptance.exs`
- `ops/handheld_demo.exs`
- `ops/installed_contracts.exs`
- `ops/lab_fhir.exs`
- `ops/local_services.sh`
- `ops/local_services_test.py`
- `ops/pg_lock_observer.py`
- `ops/pg_lock_observer_test.py`
- `ops/preview_browser_fixture.exs`
- `ops/prove_fabric_sources.exs`
- `ops/qc_detached_release.sh`
- `ops/qc_fabric_sources.sh`
- `ops/qc_native.sh`
- `ops/qc_native_test.py`
- `ops/qc_preflight.sh`
- `ops/qc_services.sh`
- `ops/qc_sources.sh`
- `ops/qualification_leaf.sh`
- `ops/qualification_outputs.py`
- `ops/qualification_outputs_test.py`
- `ops/qualify_core_host.sh`
- `ops/qualify_release.sh`
- `ops/qualify_release_stages.sh`
- `ops/qualify_release_test.py`
- `ops/run_exam.exs`
- `ops/seed_exam.exs`
- `ops/soak.sh`
- `ops/source_context.exs`
- `ops/source_lane_cache.sh`
- `ops/timing_collector_benchmark.exs`
- `ops/timing_collector_test.exs`
- `ops/trace_capture.py`
- `ops/trace_capture_test.py`
- `ops/verify_asset_hashes.py`
- `ops/verify_browser.sh`
- `ops/verify_soak_report_test.py`
- `ops/with_enospc_fixture.sh`

## med_fabric — apps/exam

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `apps/exam/.formatter.exs`
- `apps/exam/config/config.exs`
- `apps/exam/config/runtime.exs`
- `apps/exam/config/test.exs`
- `apps/exam/integration/background_isolation_test.exs`
- `apps/exam/integration/chunk_reclamation_test.exs`
- `apps/exam/integration/control_capability_test.exs`
- `apps/exam/integration/device_review_test.exs`
- `apps/exam/integration/device_root_lock_test.exs`
- `apps/exam/integration/effect_isolation_test.exs`
- `apps/exam/integration/encounter_scope_test.exs`
- `apps/exam/integration/explicit_root_expiry_test.exs`
- `apps/exam/integration/finalization_deadline_test.exs`
- `apps/exam/integration/frame_binding_test.exs`
- `apps/exam/integration/ingress_bounds_test.exs`
- `apps/exam/integration/manifest_enospc_test.exs`
- `apps/exam/integration/manifest_read_fault_test.exs`
- `apps/exam/integration/outbox_test.exs`
- `apps/exam/integration/playback_budget_test.exs`
- `apps/exam/integration/preview_isolation_test.exs`
- `apps/exam/integration/read_lane_consumers_test.exs`
- `apps/exam/integration/recording_test.exs`
- `apps/exam/integration/schema_recovery_test.exs`
- `apps/exam/integration/settlement_reservation_test.exs`
- `apps/exam/integration/support/device_root_owner.exs`
- `apps/exam/integration/support/max_manifest_fixture.exs`
- `apps/exam/integration/support/measure_manifest_body.exs`
- `apps/exam/integration/support/measurement_fixture.exs`
- `apps/exam/integration/support/prepare_playback_fixture.py`
- `apps/exam/integration/support/prepare_playback_fixture_test.py`
- `apps/exam/integration/support/slow_playback_measurement.py`
- `apps/exam/integration/support/slow_playback_measurement_test.py`
- `apps/exam/lib/mf_exam/acquisition_expiry.ex`
- `apps/exam/lib/mf_exam/acquisition_finalizer.ex`
- `apps/exam/lib/mf_exam/acquisition_ingress.ex`
- `apps/exam/lib/mf_exam/acquisition_manifest.ex`
- `apps/exam/lib/mf_exam/acquisition_recovery.ex`
- `apps/exam/lib/mf_exam/acquisition_reviews.ex`
- `apps/exam/lib/mf_exam/acquisition_wire.ex`
- `apps/exam/lib/mf_exam/acquisition_workflow.ex`
- `apps/exam/lib/mf_exam/chunk_reclamation.ex`
- `apps/exam/lib/mf_exam/clock_observations.ex`
- `apps/exam/lib/mf_exam/context.ex`
- `apps/exam/lib/mf_exam/delivery_worker.ex`
- `apps/exam/lib/mf_exam/device_root_lock/control.ex`
- `apps/exam/lib/mf_exam/device_root_lock/filesystem.ex`
- `apps/exam/lib/mf_exam/device_root_lock/gate.ex`
- `apps/exam/lib/mf_exam/device_root_lock/ledger.ex`
- `apps/exam/lib/mf_exam/device_root_lock.ex`
- `apps/exam/lib/mf_exam/exam_application.ex`
- `apps/exam/lib/mf_exam/ice.ex`
- `apps/exam/lib/mf_exam/log_privacy.ex`
- `apps/exam/lib/mf_exam/persisted_frame.ex`
- `apps/exam/lib/mf_exam/preview_gateway.ex`
- `apps/exam/lib/mf_exam.ex`
- `apps/exam/lib/mf_exam_web/acquisition_socket.ex`
- `apps/exam/lib/mf_exam_web/browser_stream_socket.ex`
- `apps/exam/lib/mf_exam_web/device_action.ex`
- `apps/exam/lib/mf_exam_web/device_live.ex`
- `apps/exam/lib/mf_exam_web/device_segment.ex`
- `apps/exam/lib/mf_exam_web/device_socket.ex`
- `apps/exam/lib/mf_exam_web/endpoint.ex`
- `apps/exam/lib/mf_exam_web/error_html.ex`
- `apps/exam/lib/mf_exam_web/exam_live.ex`
- `apps/exam/lib/mf_exam_web/layout.ex`
- `apps/exam/lib/mf_exam_web/proxy_identity.ex`
- `apps/exam/lib/mf_exam_web/router.ex`
- `apps/exam/lib/mf_exam_web/talkback_channel.ex`
- `apps/exam/lib/mf_exam_web/user_socket.ex`
- `apps/exam/mix.exs`
- `apps/exam/mix.lock`
- `apps/exam/priv/static/acquisition.js`
- `apps/exam/priv/static/acquisition_worklet.js`
- `apps/exam/priv/static/exam.js`
- `apps/exam/test/acquisition_socket_receipt_test.exs`
- `apps/exam/test/acquisition_wire_test.exs`
- `apps/exam/test/background_workers_test.exs`
- `apps/exam/test/browser_acquisition_recovery_test.mjs`
- `apps/exam/test/browser_acquisition_test.mjs`
- `apps/exam/test/browser_device_monitor_test.mjs`
- `apps/exam/test/chunk_reclamation_test.exs`
- `apps/exam/test/clock_observations_test.exs`
- `apps/exam/test/context_test.exs`
- `apps/exam/test/effective_uid_test.exs`
- `apps/exam/test/endpoint_test.exs`
- `apps/exam/test/gap_correlation_test.exs`
- `apps/exam/test/installed_resources_test.exs`
- `apps/exam/test/log_privacy_filter_test.exs`
- `apps/exam/test/log_privacy_test.exs`
- `apps/exam/test/manifest_limit_test.exs`
- `apps/exam/test/persisted_frame_test.exs`
- `apps/exam/test/playback_admission_test.exs`
- `apps/exam/test/preview_gateway_concurrency_test.exs`
- `apps/exam/test/preview_signal_transport_test.exs`
- `apps/exam/test/proxy_identity_test.exs`
- `apps/exam/test/receipt_vectors_test.exs`
- `apps/exam/test/root_budget_test.exs`
- `apps/exam/test/root_fail_stop_test.exs`
- `apps/exam/test/root_ownership_test.exs`
- `apps/exam/test/root_policy_test.exs`
- `apps/exam/test/root_startup_privacy_test.exs`
- `apps/exam/test/support/integration_fixtures.exs`
- `apps/exam/test/support/source_barrier.exs`
- `apps/exam/test/test_helper.exs`

## med_fabric — apps/handheld

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `apps/handheld/.formatter.exs`
- `apps/handheld/integration/local_monitor_fault.exs`
- `apps/handheld/integration/network_denials.exs`
- `apps/handheld/lib/mf_handheld/device_control.ex`
- `apps/handheld/lib/mf_handheld/diagnostics.ex`
- `apps/handheld/lib/mf_handheld/monitor.ex`
- `apps/handheld/lib/mf_handheld/paired.ex`
- `apps/handheld/lib/mf_handheld/plx_adapter.ex`
- `apps/handheld/lib/mf_handheld/plx_peripheral.ex`
- `apps/handheld/lib/mf_handheld/rdp1.ex`
- `apps/handheld/lib/mf_handheld/reference_peripheral.ex`
- `apps/handheld/lib/mf_handheld/session.ex`
- `apps/handheld/lib/mf_handheld/spool/batch.ex`
- `apps/handheld/lib/mf_handheld/spool/metadata.ex`
- `apps/handheld/lib/mf_handheld/spool/plan.ex`
- `apps/handheld/lib/mf_handheld/spool.ex`
- `apps/handheld/lib/mf_handheld/transport.ex`
- `apps/handheld/lib/mf_handheld/wire.ex`
- `apps/handheld/mix.exs`
- `apps/handheld/mix.lock`
- `apps/handheld/test/crash_privacy_test.exs`
- `apps/handheld/test/device_control_release_test.exs`
- `apps/handheld/test/diagnostics_test.exs`
- `apps/handheld/test/effective_uid_test.exs`
- `apps/handheld/test/monitor_test.exs`
- `apps/handheld/test/open_deadline_test.exs`
- `apps/handheld/test/plx_test.exs`
- `apps/handheld/test/receipt_vectors_test.exs`
- `apps/handheld/test/session_cleanup_test.exs`
- `apps/handheld/test/source_test.exs`
- `apps/handheld/test/spool_enospc_test.exs`
- `apps/handheld/test/spool_event_test.exs`
- `apps/handheld/test/spool_lifecycle_test.exs`
- `apps/handheld/test/spool_metadata_test.exs`
- `apps/handheld/test/spool_ownership_test.exs`
- `apps/handheld/test/spool_receipt_test.exs`
- `apps/handheld/test/startup_privacy_test.exs`
- `apps/handheld/test/test_helper.exs`
- `apps/handheld/test/wire_test.exs`

## med_fabric — apps/preview

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `apps/preview/.formatter.exs`
- `apps/preview/config/config.exs`
- `apps/preview/config/runtime.exs`
- `apps/preview/lib/mf_preview/application.ex`
- `apps/preview/lib/mf_preview/capability.ex`
- `apps/preview/lib/mf_preview/endpoint.ex`
- `apps/preview/lib/mf_preview/feed.ex`
- `apps/preview/lib/mf_preview/log_privacy.ex`
- `apps/preview/lib/mf_preview/peer.ex`
- `apps/preview/lib/mf_preview/timeline.ex`
- `apps/preview/mix.exs`
- `apps/preview/mix.lock`
- `apps/preview/test/application_test.exs`
- `apps/preview/test/capability_test.exs`
- `apps/preview/test/feed_concurrency_test.exs`
- `apps/preview/test/feed_test.exs`
- `apps/preview/test/log_privacy_filter_test.exs`
- `apps/preview/test/log_privacy_test.exs`
- `apps/preview/test/peer_faults_test.exs`
- `apps/preview/test/peer_test.exs`
- `apps/preview/test/test_helper.exs`
- `apps/preview/test/timeline_test.exs`

## med_fabric — core/domain

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `core/domain/.formatter.exs`
- `core/domain/lib/mf_domain/device_measurement.ex`
- `core/domain/lib/mf_domain/evidence.ex`
- `core/domain/lib/mf_domain/native_value.ex`
- `core/domain/lib/mf_domain/review.ex`
- `core/domain/lib/mf_domain.ex`
- `core/domain/mix.exs`
- `core/domain/mix.lock`
- `core/domain/test/device_measurement_test.exs`
- `core/domain/test/mf_domain_test.exs`
- `core/domain/test/support/measurement_fixture.exs`
- `core/domain/test/test_helper.exs`

## med_fabric — core/interop

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `core/interop/.formatter.exs`
- `core/interop/integration/device_fhir_test.exs`
- `core/interop/integration/hapi_integration_test.exs`
- `core/interop/integration/support/native_fhir.exs`
- `core/interop/lib/mf_interop/fhir_client.ex`
- `core/interop/lib/mf_interop/json.ex`
- `core/interop/lib/mf_interop/observation.ex`
- `core/interop/lib/mf_interop.ex`
- `core/interop/mix.exs`
- `core/interop/mix.lock`
- `core/interop/test/device_observation_test.exs`
- `core/interop/test/observation_test.exs`
- `core/interop/test/test_helper.exs`

## med_fabric — core/store

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `core/store/.formatter.exs`
- `core/store/integration/device_admission_test.exs`
- `core/store/integration/effect_lock_order_test.exs`
- `core/store/integration/encounter_exports_test.exs`
- `core/store/integration/postgres_test.exs`
- `core/store/integration/support/fixture.exs`
- `core/store/lib/mf_store/acquisition_sessions/attempts.ex`
- `core/store/lib/mf_store/acquisition_sessions/authority.ex`
- `core/store/lib/mf_store/acquisition_sessions/effects.ex`
- `core/store/lib/mf_store/acquisition_sessions/policy.ex`
- `core/store/lib/mf_store/acquisition_sessions/settlement.ex`
- `core/store/lib/mf_store/acquisition_sessions.ex`
- `core/store/lib/mf_store/control_retry.ex`
- `core/store/lib/mf_store/deliveries.ex`
- `core/store/lib/mf_store/device_commands.ex`
- `core/store/lib/mf_store/device_sessions.ex`
- `core/store/lib/mf_store/encounters.ex`
- `core/store/lib/mf_store/json.ex`
- `core/store/lib/mf_store/measurement_events.ex`
- `core/store/lib/mf_store/postgres.ex`
- `core/store/lib/mf_store/records.ex`
- `core/store/lib/mf_store/recovery.ex`
- `core/store/lib/mf_store.ex`
- `core/store/mix.exs`
- `core/store/mix.lock`
- `core/store/priv/sql/001_schema_v3.sql`
- `core/store/test/control_retry_test.exs`
- `core/store/test/deliveries_test.exs`
- `core/store/test/json_test.exs`
- `core/store/test/postgres_admission_test.exs`
- `core/store/test/test_helper.exs`

## med_fabric — examples/clinical_core

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `examples/clinical_core/mix.exs`
- `examples/clinical_core/test/independent_host_test.exs`
- `examples/clinical_core/test/test_helper.exs`

## med_fabric — examples/hex_smoke

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `examples/hex_smoke/config/config.exs`
- `examples/hex_smoke/mix.exs`
- `examples/hex_smoke/mix.lock`
- `examples/hex_smoke/test/published_packages_test.exs`
- `examples/hex_smoke/test/test_helper.exs`

## med_fabric — tools/maintainer

Library, tests, scripts and relevant native/browser source paths (relative to repository):

- `tools/maintainer/mix.exs`
- `tools/maintainer/mix.lock`
