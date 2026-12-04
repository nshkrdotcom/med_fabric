"""Report-verifier regressions; synthetic JSON is not native qualification evidence."""
import json
from pathlib import Path
import subprocess
import unittest

VERIFIER = Path(__file__).with_name('verify_soak_report.jq')
REQUIRED_STAGES = (
    'checkpoint', 'writer_checkpoint', 'authorization', 'submission',
    'physical_commit', 'projection', 'successor_open', 'first_durable',
)
VIEWER_START_MS = 100000


def preview_report():
    observations = []
    for second in range(1702):
        verdict = dict(status='startup') if second == 0 else dict(
            status='progress', intervalMs=1000, packets=50, bytes=10000,
            samples=48000, concealed=0)
        observations.append(dict(
            connected=True, trackId='selected-track', ssrc='42',
            elapsedMs=second * 1000, atMs=VIEWER_START_MS + second * 1000,
            packets=(second + 1) * 50,
            bytes=(second + 1) * 10000, decodedSamples=(second + 1) * 48000,
            concealedSamples=0, contentSampleRate=44100,
            content=[dict(rms=0.3, correlation=0.95) for _ in range(8)],
            verdict=verdict))
    return dict(stopped=True, startedAt=VIEWER_START_MS, elapsedMs=1710000, observations=observations,
                status='complete', firstFailure=None, stopReason='source_complete')


def reconnect_report(at=1700):
    phases = {phase: {} for phase in ('before', 'during', 'after')}
    for stream, rate in (('audio', 48000), ('ecg', 250)):
        baseline = at * rate
        for phase, delta, observed, generation in (
                ('before', -rate, False, 1), ('during', rate, True, 1),
                ('after', 5 * rate, False, 2)):
            wire = baseline - rate if phase != 'after' else baseline + 5 * rate
            phases[phase][stream] = dict(
                produced_watermark=baseline + delta,
                local_spooled_lower_bound=baseline + delta if observed else wire,
                local_spool_observed=observed, server_durable=wire,
                confirmed_wire=wire, generation=generation)
    return dict(at_seconds=at, capture_ms=at * 1000, outage_ms=1100,
                started_at_ms=VIEWER_START_MS + at * 1000,
                settled_capture_ms=(at + 6) * 1000, status='complete',
                mechanism='owned_tls_proxy_disconnect', executable_kind='installed-candidate',
                source_continued=True, **phases)


def report():
    limits = dict(frame_bytes=65536, wire_frame_bytes=65584, pending_bytes=262144,
                  pending_frames=16, spool_bytes=67108864, metadata_records=100000)
    timing = dict(count=20, p50_us=100, p95_us=200, p99_us=300, max_us=400)
    versions = {p['name']: p['version'] for p in json.loads((VERIFIER.parent.parent / 'build_support/release_matrix.json').read_text())['packages']}
    packages = {name: dict(version=versions[name], origin='released' if name == 'med_ex_opus' else 'candidate', requirement='~> '+versions[name],
        sha256='a'*64, source_revision=('b' if name.startswith('med_ex') else 'c')*40,
        build='weld' if name in ('med_ex', 'mf_exam') else 'mix',
        prepared=dict(identity='d'*64, release_sha256='e'*64)
          if name in ('med_ex', 'mf_exam') else None)
        for name in ('med_ex', 'med_ex_opus', 'med_ex_rtc', 'mf_exam', 'mf_handheld', 'mf_preview')}
    roles = dict(exam=('med_ex', 'mf_exam'), handheld=('med_ex', 'mf_handheld'),
                 preview=('med_ex', 'med_ex_opus', 'med_ex_rtc', 'mf_preview'))
    installed = [dict(role=role, packages={name: packages[name] for name in names},
                      lock_sha256='f'*64) for role, names in roles.items()]
    return dict(installed_artifacts=installed, artifact_manifest_sha256='9'*64,
                registry='candidate', registry_origin=dict(kind='candidate', url='https://candidate.example.test'),
                schema='medfabric.acceptance.v2', storage_revision=4,
                runner='elixir-native', passed=True,
                required_suites=['soak'], skipped_required=[], bounds_respected=True,
                configured_limits=limits, measured_maxima=dict(limits),
                scenarios=dict(soak=dict(requested_seconds=1740, stage='complete',
                    client_exit=0, progress=dict(state='sealed'),
                    streams=dict(audio=dict(samples=83520000), ecg=dict(samples=435000)),
                    raw_payload_digests=dict(audio='a'*64, ecg='b'*64),
                    oracle_payload_digests=dict(audio='a'*64, ecg='b'*64),
                    performance=dict(failures=[], sustained_lag_check_possible=True,
                        collector=dict(schema='medfabric.timings.v1', status='complete',
                            dropped_events=0, pending_events=0, written_events=100000,
                            capacity=4096),
                        policy=dict(sample_interval_ms=5000, warmup_ms=10000, startup_budget_ms=15000,
                                    lag_budget_ms=2000, consecutive_limit=2),
                        sampled_timings=[dict(timing, stream=stream, stage=stage)
                            for stream in ("audio", "ecg") for stage in REQUIRED_STAGES]),
                    reclamation=dict(source_records=104400, visits=34800, max_visits=208800,
                        streams=dict(audio=dict(source_records=87000, visits=17400, remaining_bytes=0),
                                     ecg=dict(source_records=17400, visits=17400, remaining_bytes=0))),
                    preview=dict(enabled=False))))


class SoakReportTest(unittest.TestCase):
    def check(self, value, accepted, preview='off', approved=None, reconnect=0):
        pristine = report() if approved is None else approved
        packages = {k:v for role in pristine['installed_artifacts'] for k,v in role['packages'].items()}
        expected = [dict(schema='medfabric.detached_verified.v3', expected_keys=sorted(packages), packages=packages, manifest_sha256=pristine['artifact_manifest_sha256'])]
        result = subprocess.run(['jq', '-e', '--argjson', 'expected', json.dumps(expected),
                                 '--arg', 'preview', preview, '--arg', 'reconnect', str(reconnect),
                                 '-f', str(VERIFIER)], input=json.dumps(value),
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode == 0, accepted, result.stdout+result.stderr)

    def test_exact_clean_shape_and_both_preview_modes(self):
        value = report()
        self.check(value, True)
        self.check(value, False, 'isolated')
        value['preview_role_isolation_verified'] = True
        value['scenarios']['soak']['preview'] = preview_report()
        self.check(value, True, 'isolated')
        value['scenarios']['soak']['preview']['observations'][1]['decodedSamples'] = 1000
        self.check(value, False, 'isolated')

    def test_collector_loss_drops_and_missing_terminal_drain_refuse(self):
        for field, bad in [('status', 'incomplete'), ('status', 'failed'),
                           ('dropped_events', 1), ('pending_events', 1),
                           ('written_events', 0), ('written_events', 250001),
                           ('capacity', 0), ('capacity', 4097)]:
            with self.subTest(field=field, value=bad):
                changed = report()
                changed['scenarios']['soak']['performance']['collector'][field] = bad
                self.check(changed, False)
        changed = report()
        del changed['scenarios']['soak']['performance']['collector']
        self.check(changed, False)

    def test_every_required_phase_and_stream_must_be_measured(self):
        for stream in ('audio', 'ecg'):
            for stage in REQUIRED_STAGES:
                with self.subTest(stream=stream, stage=stage):
                    changed = report()
                    timings = changed['scenarios']['soak']['performance']['sampled_timings']
                    changed['scenarios']['soak']['performance']['sampled_timings'] = [
                        point for point in timings
                        if (point['stream'], point['stage']) != (stream, stage)]
                    self.check(changed, False)
        for invalid in ([], None):
            changed = report()
            changed['scenarios']['soak']['performance']['sampled_timings'] = invalid
            self.check(changed, False)

    def test_declared_reconnect_requires_retire_and_confirm_measurements(self):
        changed = report()
        soak = changed['scenarios']['soak']
        soak['forced_reconnect'] = reconnect_report()
        self.check(changed, False, reconnect=1700)
        timing = dict(count=1, p50_us=10, p95_us=20, p99_us=20, max_us=20)
        soak['performance']['sampled_timings'].extend(
            dict(timing, stream=stream, stage=stage)
            for stream in ('audio', 'ecg')
            for stage in ('retirement', 'prefix_confirmation'))
        self.check(changed, True, reconnect=1700)
        self.check(changed, False, reconnect=400)
        self.check(changed, False)

    def test_controlled_reconnect_requires_actual_custody_progress_and_bounded_settlement(self):
        for at in (400, 1700):
            changed = report()
            soak = changed['scenarios']['soak']
            soak['forced_reconnect'] = reconnect_report(at)
            timing = dict(count=1, p50_us=10, p95_us=20, p99_us=20, max_us=20)
            soak['performance']['sampled_timings'].extend(
                dict(timing, stream=stream, stage=stage)
                for stream in ('audio', 'ecg')
                for stage in ('retirement', 'prefix_confirmation'))
            self.check(changed, True, reconnect=at)
            for mutation in ('late', 'pending', 'source_stopped', 'same_generation',
                             'unobserved_local', 'unreplayed_local', 'invented_confirmation'):
                with self.subTest(at=at, mutation=mutation):
                    invalid = json.loads(json.dumps(changed))
                    fault = invalid['scenarios']['soak']['forced_reconnect']
                    if mutation == 'late':
                        fault['settled_capture_ms'] = fault['capture_ms'] + 20001
                    elif mutation == 'pending':
                        fault['status'] = 'pending'
                    elif mutation == 'source_stopped':
                        fault['during']['audio']['produced_watermark'] = (
                            fault['before']['audio']['produced_watermark'])
                    elif mutation == 'same_generation':
                        fault['after']['ecg']['generation'] = 1
                    elif mutation == 'unobserved_local':
                        fault['during']['audio']['local_spool_observed'] = False
                    elif mutation == 'unreplayed_local':
                        fault['after']['audio']['confirmed_wire'] = (
                            fault['during']['audio']['local_spooled_lower_bound'] - 1)
                    else:
                        fault['during']['audio']['confirmed_wire'] = (
                            fault['during']['audio']['server_durable'] + 1)
                    self.check(invalid, False, reconnect=at)

        self.check(report(), False, reconnect=1700)

    def test_selected_media_requires_real_packets_bytes_and_content(self):
        for field, bad in [('packets', 50), ('bytes', 10000),
                           ('decodedSamples', 48000), ('concealedSamples', 48000),
                           ('trackId', ''), ('ssrc', ''), ('connected', False),
                           ('content', [dict(rms=0, correlation=0)] * 8),
                           ('content', [dict(rms=0.3, correlation=0.1)] * 8),
                           ('content', [dict(rms=0.3, correlation=0.95)] * 7)]:
            with self.subTest(field=field):
                changed = report()
                changed['preview_role_isolation_verified'] = True
                preview = preview_report()
                preview['observations'][1][field] = bad
                changed['scenarios']['soak']['preview'] = preview
                self.check(changed, False, 'isolated')

    def test_transport_outage_requires_declared_window_and_timely_preview_recovery(self):
        value = report()
        value['preview_role_isolation_verified'] = True
        soak = value['scenarios']['soak']
        soak['forced_reconnect'] = reconnect_report(400)
        timing = dict(count=1, p50_us=10, p95_us=20, p99_us=20, max_us=20)
        soak['performance']['sampled_timings'].extend(
            dict(timing, stream=stream, stage=stage)
            for stream in ('audio', 'ecg')
            for stage in ('retirement', 'prefix_confirmation'))
        soak['preview'] = preview_report()
        points = soak['preview']['observations']
        cut = dict(status='controlled_transport_outage', cause='rtp_stalled')
        points[401]['verdict'] = cut
        self.check(value, True, 'isolated', reconnect=400)

        points[399]['verdict'] = cut
        self.check(value, False, 'isolated', reconnect=400)
        points[399] = preview_report()['observations'][399]
        for point in points[402:420]:
            point['verdict'] = cut
        self.check(value, False, 'isolated', reconnect=400)

    def test_failure_is_preserved_even_if_capture_passed_and_counters_recover(self):
        changed = report()
        changed['preview_role_isolation_verified'] = True
        preview = preview_report()
        changed['scenarios']['soak']['preview'] = preview
        preview['firstFailure'] = dict(status='media_failed', cause='rtp_stalled')
        self.check(changed, False, 'isolated')
        del preview['firstFailure']
        self.check(changed, False, 'isolated')
        preview['firstFailure'] = None
        preview['observations'][50]['verdict'] = dict(status='media_failed', cause='rtp_stalled')
        self.check(changed, False, 'isolated')

    def test_short_preview_sparse_samples_and_upstream_inactivity_are_not_full_proof(self):
        for mutation in ('short', 'sparse', 'inactive', 'incomplete'):
            with self.subTest(mutation=mutation):
                changed = report()
                changed['preview_role_isolation_verified'] = True
                preview = preview_report()
                changed['scenarios']['soak']['preview'] = preview
                if mutation == 'short':
                    preview['elapsedMs'] = 60000
                elif mutation == 'sparse':
                    preview['observations'] = preview['observations'][::20]
                elif mutation == 'incomplete':
                    preview['status'] = 'incomplete'
                else:
                    for point in preview['observations']:
                        point['verdict'] = dict(status='upstream_inactive')
                self.check(changed, False, 'isolated')

    def test_storage_revision_is_required_and_current(self):
        for invalid in (None, 3, '4'):
            changed = report()
            changed['storage_revision'] = invalid
            self.check(changed, False)

    def test_short_duration_and_weakened_performance_policy_are_not_full_gates(self):
        for key, value in [('requested_seconds', 60), ('client_exit', 1)]:
            changed = report(); changed['scenarios']['soak'][key] = value
            self.check(changed, False)
        for key, value in [('lag_budget_ms', 2001), ('consecutive_limit', 3), ('startup_budget_ms', 15001)]:
            changed = report(); changed['scenarios']['soak']['performance']['policy'][key] = value
            self.check(changed, False)

    def test_missing_measurements_cannot_pass_vacuous_all(self):
        for value in [None, {}, {'frame_bytes': 1}]:
            changed = report(); changed['measured_maxima'] = value
            self.check(changed, False)
        changed = report(); changed['configured_limits']['pending_frames'] = 1000
        self.check(changed, False)

    def test_missing_or_inconsistent_installed_identity_refuses(self):
        changed = report(); del changed['installed_artifacts']
        self.check(changed, False)
        changed = report(); changed['installed_artifacts'][0]['packages']['med_ex']['version'] = '0.3.1'
        self.check(changed, False)
        changed = report(); changed['installed_artifacts'][2]['packages']['med_ex_rtc']['version'] = '0.3.0'
        self.check(changed, False)
        changed = report(); changed['diagnostic_only'] = True
        self.check(changed, False)
        changed = report(); changed['installed_artifacts'][0]['packages']['mf_exam']['prepared'] = None
        self.check(changed, False)
        changed = report(); changed['artifact_manifest_sha256'] = 'unverified'
        self.check(changed, False)
        for url in ['https://repo.hex.pm/', 'https://repo.hex.pm', 'https://REPO.HEX.PM./path', 'https://repo.hex.pm:443', 'https://user:secret@candidate.test',
                    'https://candidate.test/?key=secret', 'http://remote.test']:
            changed = report(); changed['registry_origin']['url'] = url
            self.check(changed, False)
        changed = report(); changed['registry'] = 'official'
        changed['registry_origin'] = dict(kind='official', url='https://repo.hex.pm')
        self.check(changed, True)
        changed['registry_origin']['kind'] = 'candidate'
        self.check(changed, False)

    def test_coherent_substituted_identities_do_not_define_expectations(self):
        for field, value in [('version', '9.9.9'), ('source_revision', '0'*40),
                             ('sha256', '0'*64), ('origin', 'released')]:
            changed = report()
            for role in changed['installed_artifacts']:
                if 'med_ex' in role['packages']:
                    role['packages']['med_ex'][field] = value
            self.check(changed, False)

    def test_conditional_opus_version_requires_independent_approved_identity(self):
        # Both permitted release decisions are supported, but a report cannot
        # change the approved package identity by changing all copies of it.
        approved = report()
        expected_opus = approved['installed_artifacts'][2]['packages']['med_ex_opus']
        expected_opus.update(version='0.4.1', requirement='~> 0.4.1',
                             origin='candidate', source_revision='7'*40,
                             sha256='8'*64)
        actual = json.loads(json.dumps(approved))
        self.check(actual, False)
        self.check(actual, True, approved=approved)
        actual['installed_artifacts'][2]['packages']['med_ex_opus']['sha256'] = '0'*64
        self.check(actual, False, approved=approved)

    def test_new_diagnostics_cannot_replace_a_missing_checkpoint_series(self):
        changed = report()
        changed['scenarios']['soak']['performance']['sampled_timings'][0]['stage'] = 'frame_scope'
        self.check(changed, False)

    def test_wrong_source_bytes_or_unbounded_reclaim_refuse(self):
        changed = report(); changed['scenarios']['soak']['oracle_payload_digests']['audio'] = 'c'*64
        self.check(changed, False)
        changed = report(); changed['scenarios']['soak']['reclamation']['visits'] = 208801
        self.check(changed, False)
        changed = report(); changed['scenarios']['soak']['streams']['audio']['samples'] -= 1
        self.check(changed, False)

    def test_reclamation_counts_batch_files_and_requires_drained_streams(self):
        value = report()
        self.check(value, True)
        for stream, field, bad in [('audio', 'visits', 17399), ('ecg', 'visits', 17399),
                                   ('audio', 'remaining_bytes', 1), ('ecg', 'source_records', 17399)]:
            changed = report(); reclaim = changed['scenarios']['soak']['reclamation']
            reclaim['streams'][stream][field] = bad
            reclaim['visits'] = sum(s['visits'] for s in reclaim['streams'].values())
            self.check(changed, False)


if __name__ == '__main__':
    unittest.main()
