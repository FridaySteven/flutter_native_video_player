"""Host-only checks for virtual targeting, staging and playback evidence."""
import base64
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import test_playback as runner
import test_local_movies as movies
import test_range_playback as ranges
import playback_report as report
from playback_report import memory_row


class TargetTests(unittest.TestCase):
    @patch.object(ranges, 'target_profile', return_value={})
    @patch.object(ranges, 'capture', return_value='4567')
    @patch.object(ranges, 'crash_signals', side_effect=[set(), {'codec service died'}])
    def test_aborted_range_test_checks_crashes_and_closes_its_port(self, crash, capture, target):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'input.mp4'
            path.write_bytes(b'fixture')
            with patch('sys.argv', ['test_range_playback.py', 'android', 'emulator-5580', str(path)]), \
                    patch.object(ranges, 'ThreadingHTTPServer') as server, \
                    patch.object(ranges.subprocess, 'Popen') as launch, \
                    patch.object(ranges.subprocess, 'run') as cleanup, patch('builtins.print'):
                host = server.return_value.__enter__.return_value
                host.server_port = 3456
                run = launch.return_value.__enter__.return_value
                run.returncode = 79
                run.stdout = []
                with self.assertRaisesRegex(RuntimeError, 'New Android crash signal'):
                    ranges.main()
                host.shutdown.assert_called_once()
                cleanup.assert_called_once_with(
                    ['adb', '-s', 'emulator-5580', 'reverse', '--remove', 'tcp:4567'],
                    check=True, timeout=15)
                self.assertEqual(crash.call_count, 2)

    @patch.object(movies, 'target_profile')
    def test_movie_runner_rejects_incompatible_checks_before_using_an_emulator(self, target):
        for flags in [['--compare', '--play-through'], ['--fps', '30'], ['--timeline'],
                      ['--play-through', '--fps', '-1'], ['--expect-rejected', '--compare'],
                      ['--expect-rejected', '--play-through'], ['--expect-rejected', '--labels'],
                      ['--seek-ms', '-1'], ['--play-through', '--seek-ms', '500']]:
            with self.subTest(flags=flags), patch('sys.argv', [
                    'test_local_movies.py', 'android', 'emulator-5580', *flags]), patch('sys.stderr'):
                with self.assertRaises(SystemExit):
                    movies.main()
        target.assert_not_called()

    @patch.object(movies, 'capture')
    def test_movie_staging_requires_a_fresh_test_directory_inside_the_example(self, capture):
        with self.assertRaises(ValueError):
            movies.stage('android', 'emulator-5580', '../other', [])
        capture.assert_not_called()
        capture.return_value = './unexpected/player-lab-abc'
        with self.assertRaises(ValueError):
            movies.stage('android', 'emulator-5580', 'player-lab-abc', [])

    @patch('builtins.print')
    @patch.object(movies.subprocess, 'check_output')
    def test_transport_stream_reference_starts_at_the_beginning(self, output, _):
        rgb = bytes([84, 103, 219] * 192)
        output.return_value = rgb
        sample = {'at': 12991, 'stage': 'seek', 'rgb': base64.b64encode(rgb)}
        self.assertTrue(movies.compare_picture('ffmpeg', Path('sample.ts'), sample))
        args = output.call_args.args[0]
        self.assertNotIn('-ss', args[:args.index('-i')])
        self.assertAlmostEqual(float(args[args.index('-ss') + 1]), 12.591)

    @patch('builtins.print')
    @patch.object(movies.subprocess, 'check_output')
    def test_movie_colour_comparison_rejects_equal_brightness_with_wrong_chroma(self, output, _):
        sample = {'at': 1200, 'stage': 'seek', 'rgb': base64.b64encode(bytes([100, 100, 100])*192)}
        output.return_value = bytes([151, 65, 147])*192
        self.assertFalse(movies.compare_picture('ffmpeg', Path('video.mp4'), sample))
        output.return_value += bytes([100, 99, 100])*192
        self.assertTrue(movies.compare_picture('ffmpeg', Path('video.mp4'), sample))
        output.return_value = b''
        with self.assertRaises(RuntimeError):
            movies.compare_picture('ffmpeg', Path('video.mp4'), sample)

    @patch.object(runner, 'capture')
    def test_codec_service_loss_can_be_absent_from_crash_buffer(self, capture):
        loss = "init : Service 'android-hardware-media-c2-goldfish-hal-1-0' (pid 5800) received signal 31"
        software = "init : Service 'media.swcodec' (pid 270) received signal 6"
        restart = "init : starting service 'android-hardware-media-c2-goldfish-hal-1-0'..."
        unrelated = "init : Service 'unrelated' (pid 85) received signal 9"
        app = "AndroidRuntime: FATAL EXCEPTION: main"
        capture.side_effect = ['', '\n'.join([restart, loss, unrelated]),
                               app, '\n'.join([restart, loss, software])]
        before = runner.crash_signals('emulator-5580')
        self.assertEqual(before, {loss})
        self.assertEqual(runner.crash_signals('emulator-5580') - before, {app, software})
        for call in capture.call_args_list:
            self.assertEqual(call.args[:4], ('adb', '-s', 'emulator-5580', 'logcat'))

    @patch.object(runner, 'target_profile')
    def test_rejects_unbounded_mixed_bursts_before_touching_a_target(self, target):
        for count in ['0', '-1', '241', '1.5']:
            with self.subTest(count=count), patch('sys.argv', [
                    'test_playback.py', 'android', 'emulator-5580', '--suite', 'mixed',
                    '--mixed-waves', count]), patch('sys.stderr'):
                with self.assertRaises(SystemExit) as result:
                    runner.main()
                self.assertEqual(result.exception.code, 2)
        target.assert_not_called()

    @patch.object(runner, 'capture')
    def test_rejects_physical_serial_before_calling_adb(self, capture):
        for serial in ['', 'phone', '192.0.2.1:5555', 'emulator-1-more']:
            with self.assertRaises(ValueError):
                runner.verify_virtual('android', serial)
        capture.assert_not_called()
        capture.return_value = 'FeedPlayer_API36\nOK'
        runner.verify_virtual('android', 'emulator-5580')
        capture.assert_called_once_with('adb', '-s', 'emulator-5580', 'emu', 'avd', 'name')

    @patch.object(runner, 'capture')
    def test_requires_the_exact_booted_ios_simulator(self, capture):
        capture.return_value = json.dumps({'devices': {
            'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                {'name': 'Test', 'state': 'Booted', 'udid': 'SIM'},
                {'name': 'Other', 'state': 'Shutdown', 'udid': 'OFF'}],
            'com.apple.CoreSimulator.SimRuntime.tvOS-26-0': [
                {'name': 'TV', 'state': 'Booted', 'udid': 'TV'}],
        }})
        for identifier in ['phone', 'Test', 'OFF', 'TV']:
            with self.assertRaises(ValueError):
                runner.verify_virtual('ios', identifier)
        self.assertEqual(runner.target_profile('ios', 'SIM'),
                         {'kind': 'iOS simulator', 'model': 'Test', 'runtime': '27.0'})
        capture.assert_called_with('xcrun', 'simctl', 'list', 'devices', 'booted', '-j')

    @patch.object(runner, 'capture')
    def test_measurements_are_bound_to_a_verified_android_configuration(self, capture):
        capture.side_effect = ['Test\nOK', '36\narm64-v8a\n4\n16384\nMemTotal:  5810000 kB']
        self.assertEqual(runner.target_profile('android', 'emulator-5580'),
                         {'kind': 'Android emulator', 'api': 36, 'abi': 'arm64-v8a', 'cores': 4,
                          'pageBytes': 16384, 'memoryKiB': 5810000, 'media3Pin': runner.media3_pin()})
        for call in capture.call_args_list:
            self.assertEqual(call.args[:3], ('adb', '-s', 'emulator-5580'))


class PlaybackToolsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_memory_summary_requires_every_swipe_checkpoint(self):
        series = [dict(step=i * 50, rssBytes=i * 1024**2) for i in range(1, 21)]
        self.assertEqual(memory_row('Test', series), ['Test', 3, 18, 20, 20])
        for bad in [series[1:], series[::-1], [dict(series[0], rssBytes=0), *series[1:]]]:
            with self.assertRaises(ValueError):
                memory_row('Test', bad)

    def test_controller_report_requires_matching_virtual_runs_and_playback_paths(self):
        android = {'kind': 'Android emulator', 'api': 36, 'pageBytes': 4096,
                   'media3Pin': runner.media3_pin()}
        ios = {'kind': 'iOS simulator', 'model': 'Test', 'runtime': '27.0'}
        a, b = 'Android API 36 (4 KiB)', 'Test simulator (iOS 27.0)'
        matrix = [['platform', 'file', 'sha256', 'route', 'width', 'height'],
                  [a, 'video', 'hash', 'encoded', 320, 180],
                  [b, 'video', 'hash', 'original', 640, 360]]
        pixels = [400, 1100, 50, 50, 60, 100, 0]
        pictures = [['platform', 'id', 'alternative', 'fromMs', 'toMs', 'before', 'after',
                     'changed', 'pixels', 'rotation', 'route', 'width', 'height', 'sha256'],
                    [a, 'video', True, *pixels, 'encoded', 320, 180, 'hash'],
                    [b, 'video', False, *pixels, 'original', 640, 360, 'hash']]
        raw = dict(outcome='rejected', error='unsupported', sha256='hash', peak=1, attempts=1,
                   converted=False, remuxed=False, preparationMs=0, decoder=None, width=0, height=0,
                   audioSelected=False, firstMs=None, durationMs=None, frames=0, drops=0, stalls=0)

        def rows(samples, guest=android, original=raw):
            with patch.object(report, 'single', side_effect=[guest, ios, android, ios]), \
                    patch.object(report, 'records', return_value={'video': original}), \
                    patch.object(report, 'adaptive_feed', return_value=([], matrix)), \
                    patch.object(report, 'texture_output', return_value=([], samples)):
                return report.controller_rows([{'file': 'video', 'sha256': 'hash'}], 'checked')

        header, first, second = rows(pictures)
        self.assertEqual(len(header), len(first))
        self.assertEqual(first[header.index('originalOnlyOutcome')], 'rejected')
        self.assertEqual(first[header.index('readbackRoute')], 'encoded')
        self.assertEqual(second[header.index('readbackRoute')], 'original')
        for mismatch in [pictures[:-1], [pictures[0], pictures[2], pictures[1]],
                         pictures[:2] + [[b, 'video', False, *pixels, 'original', 640, 360, 'different']],
                         pictures[:2] + [[b, 'video', True, *pixels, 'original', 640, 360, 'hash']],
                         pictures[:2] + [[b, 'video', False, *pixels, 'original', 360, 640, 'hash']],
                         [pictures[0], [a, 'video', True, *pixels, 'remuxed', 320, 180, 'hash'], pictures[2]]]:
            with self.assertRaises(ValueError):
                rows(mismatch)
        for change in [dict(sha256='other'), dict(converted=True), dict(peak=2), dict(preparationMs=10)]:
            with self.assertRaises(ValueError):
                rows(pictures, original=dict(raw, **change))
        with self.assertRaises(ValueError):
            rows(pictures, dict(android, media3Pin='other'))
        with self.assertRaises(ValueError):
            rows(pictures, dict(android, pageBytes=16384))
        with self.assertRaises(ValueError):
            report.controller_rows([], '../outside')

    def test_display_coverage_preserves_orientation_and_excludes_degraded_originals(self):
        cases = [dict(file='bench-a', width=320, height=240),
                 dict(file='bench-b', width=320, height=240),
                 dict(file='bench-c', width=240, height=320)]

        def trial(*labels):
            return ({c['file']: {'outcome': label} for c, label in zip(cases, labels)}, {}, {})

        runs = {'ios': trial('smooth', 'rejected', 'degraded'),
                'android': trial('smooth', 'smooth', 'rejected'),
                'android-next': trial('smooth', 'degraded', 'rejected')}
        lines = report.original_coverage(cases, runs, {k: k for k in runs})
        self.assertIn('| 320×240 | 2 | 2 | 1 | 1 |', lines)
        self.assertIn('| 240×320 | 1 | 0 | 0 | 0 |', lines)
        self.assertEqual(lines[2].count('**1**'), 3)
        self.assertIn('`c`', lines[4])
        self.assertIn('`b`', lines[6])

    def test_preload_stress_requires_validated_handoffs_on_same_player_build(self):
        profile = {'kind': 'Android emulator', 'media3Pin': runner.media3_pin()}
        summary = dict(commits=1000, preloaded=1000, warm=17, peak=2, p50=35,
                       p95=80, max=105, retries=0)
        samples = [dict(step=n, rssBytes=1024, peak=2, retries=0) for n in range(50, 1001, 50)]

        def run(item, target=profile, signals=0):
            events = [('TARGET', target), *(('ENDURANCE', s) for s in samples),
                      ('PRELOAD_SUMMARY', item), ('CRASH_CHECK', {'newSignals': signals})]
            path = self.root / 'android-endurance-race.log'
            path.write_text('All tests passed!\n' + ''.join(
                f'FEED_{kind} {json.dumps(data)}\n' for kind, data in events))
            return report.preload_trials({'android': profile}, {'android': 'Android'})

        with patch.object(report, 'BUILD', self.root):
            self.assertIn('| Android | 1000 | 17 |', '\n'.join(run(summary)))
            for change in [dict(commits=100), dict(preloaded=999), dict(peak=3), dict(retries=1)]:
                with self.assertRaises(ValueError):
                    run(dict(summary, **change))
            with self.assertRaises(ValueError):
                run(summary, dict(profile, media3Pin='1.9.2'))
            with self.assertRaises(ValueError):
                run(summary, signals=1)

    def test_manifest_detects_replaced_fixture_before_playback(self):
        clip = self.root / 'bench-test.mp4'
        clip.write_bytes(b'original fixture')
        metadata = dict(file=clip.name, transfer=None, sha256=runner.fingerprint(clip))
        manifest = self.root / 'bench-matrix.json'
        with patch.object(runner, 'FIXTURES', self.root):
            manifest.write_text(json.dumps([metadata]))
            self.assertEqual(runner.manifest(), [metadata])
            clip.write_bytes(b'another fixture')
            with self.assertRaisesRegex(ValueError, 'Stale'):
                runner.manifest()
            manifest.write_text(json.dumps([dict(file=clip.name)]))
            with self.assertRaisesRegex(ValueError, 'Stale'):
                runner.manifest()

    def test_stale_results_cannot_be_attributed_to_replacement_clips(self):
        case = dict(file='bench-test.mp4', sha256='new')
        for outcome in ['smooth', 'degraded', 'rejected']:
            for item in [dict(outcome=outcome), dict(outcome=outcome, sha256='old')]:
                with self.assertRaisesRegex(ValueError, 'Stale'):
                    report.verify_smooth(case, item)

    def test_audio_comparison_rejects_mismatched_hardware(self):
        profile = {'kind': 'Android emulator', 'pageBytes': 4096}
        def write(prefix, suffix, event, count, enabled, target):
            data = dict(commits=count, retries=0, audioSelections=count if enabled else 0,
                        p50=50, p95=80, p99=90, max=100, warm=0, peak=1)
            path = self.root / f'{prefix}-endurance{suffix}.log'
            path.write_text('FEED_TARGET ' + json.dumps(target) + '\nFEED_' + event + ' ' +
                            json.dumps(data) + '\nAll tests passed!\nFEED_CRASH_CHECK {"newSignals":0}\n')
        with patch.object(report, 'BUILD', self.root):
            for prefix in ['android', 'android-audio']:
                write(prefix, '', 'ENDURANCE_SUMMARY', 1000, prefix.endswith('audio'), profile)
                write(prefix, '-preloaded', 'PRELOAD_SUMMARY', 100, prefix.endswith('audio'), profile)
            rows = report.audio_trials('android', 'Android', profile)
            self.assertEqual([r[2] for r in rows], ['Muted', 'On', 'Muted', 'On'])
            write('android-audio', '', 'ENDURANCE_SUMMARY', 1000, True, dict(profile, pageBytes=16384))
            with self.assertRaises(ValueError):
                report.audio_trials('android', 'Android', profile)

    def test_adaptive_report_requires_original_first_and_bounded_pool(self):
        profile = {'kind': 'iOS simulator', 'model': 'Test', 'runtime': '27.0'}
        case = dict(file='bench-ts.ts', codec='h264', audio='aac', width=480, height=320,
                    fps=30, seconds=2.4, pixel='yuv420p')
        item = dict(id=case['file'], state='ended', converted=True, remuxed=True, outcome='smooth',
                    decoder='AVPlayer/avc1', width=480, height=320, firstMs=100, durationMs=2400,
                    elapsedMs=2500, frames=72, drops=0, stalls=0, attempts=2, peak=2, cache=False,
                    warm=False, audioSelected=True, aspectOk=True, audioOk=True, rssBytes=1024**2,
                    preparationMs=0)
        recovery = dict(id='recovery', state='playing', frames=6, width=270, height=480)

        def summary(row):
            path = self.root / 'ios-format_matrix-adaptive.log'
            path.write_text('FEED_TARGET ' + json.dumps(profile) + '\nFEED_MATRIX ' + json.dumps(row) +
                            '\nFEED_RECOVERY ' + json.dumps(recovery) + '\nAll tests passed!\n')
            return report.adaptive_feed([case], {'ios': profile}, {'ios': 'iOS'})

        with patch.object(report, 'BUILD', self.root):
            _, (header, result) = summary(item)
            self.assertEqual(len(header), len(result))
            self.assertEqual('remuxed', result[header.index('route')])
            for change in [dict(peak=3), dict(attempts=1), dict(preparationMs=20),
                           dict(outcome='degraded'), dict(stalls=1), dict(width=241),
                           dict(frames=4), dict(frames=73), dict(firstMs=-1),
                           dict(width=240, height=160), dict(durationMs=1919),
                           dict(durationMs=2881), dict(audioSelected=False)]:
                with self.assertRaises(ValueError):
                    summary(dict(item, **change))

    def test_only_conversion_can_fill_an_extra_partial_frame(self):
        case = dict(file='bench-avi.avi', width=640, height=480, fps=30, seconds=2.4, audio='mp3')
        record = dict(outcome='smooth', converted=True, remuxed=False, frames=73, firstMs=180,
                      stalls=0, durationMs=2534, height=480, width=640, audioSelected=True, attempts=2)
        report.verify_smooth(case, record)
        for change in [dict(frames=74), dict(remuxed=True), dict(converted=False, attempts=1),
                       dict(converted=False, attempts=1, frames=72, width=320, height=240)]:
            with self.assertRaises(ValueError):
                report.verify_smooth(case, dict(record, **change))

    def test_prepared_8k_evidence_must_use_a_smaller_fresh_copy(self):
        profile = {'kind': 'iOS simulator'}
        case = dict(file='bench-avc-4320.mp4', width=7680, height=4320, fps=30, seconds=2.4,
                    audio='aac', sha256='current')
        original = dict(id=case['file'], sha256='current', state='ended', outcome='smooth',
                        width=7680, height=4320, frames=72, firstMs=320, durationMs=2500,
                        audioSelected=True, audioOk=True, drops=0, stalls=0, attempts=1, peak=1,
                        converted=False, remuxed=False, preparationMs=0)
        copy = dict(original, width=854, height=480, converted=True, preparationMs=2500)
        recovery = dict(id='recovery', state='playing', frames=6, width=270, height=480)

        def write(suffix, row):
            path = self.root / f'ios-format_matrix-large{suffix}.log'
            path.write_text('FEED_TARGET ' + json.dumps(profile) + '\nFEED_MATRIX ' +
                            json.dumps(row) + '\nFEED_RECOVERY ' + json.dumps(recovery) +
                            '\nAll tests passed!\n')

        with patch.object(report, 'BUILD', self.root):
            write('', original)
            write('-prepared', copy)
            args = [case], {'ios': profile}, {'ios': 'Simulator'}
            self.assertIn('854×480', '\n'.join(report.large_budget(*args)))
            for change in [dict(converted=False), dict(sha256='stale'), dict(preparationMs=0),
                           dict(attempts=2), dict(peak=2), dict(width=1280, height=720)]:
                write('-prepared', dict(copy, **change))
                with self.assertRaises(ValueError):
                    report.large_budget(*args)

    def test_rendered_output_rejects_missing_colour_motion_or_feed_recovery(self):
        profile = {'kind': 'iOS simulator'}
        case = {'file': 'bench-rotated.mp4'}
        item = dict(id=case['file'], alternative=False, fromMs=510, toMs=1210,
                    before=50, after=48, changed=200, pixels=30000, rotation=270)
        path = self.root / 'ios-output.log'

        def check(row, frames=6):
            recovery = dict(id='recovery', state='playing', frames=frames)
            path.write_text('FEED_TARGET ' + json.dumps(profile) + '\nFEED_OUTPUT ' + json.dumps(row) +
                            '\nFEED_RECOVERY ' + json.dumps(recovery) + '\nAll tests passed!\n')
            return report.texture_output([case], {'ios': profile}, {'ios': 'iOS'})

        with patch.object(report, 'BUILD', self.root):
            _, (header, result) = check(item)
            self.assertEqual(len(header), len(result))
            for change in [dict(id='other'), dict(sha256='old'), dict(before=35), dict(after=12), dict(changed=0),
                           dict(changed=30001), dict(toMs=540), dict(fromMs=190)]:
                with self.assertRaises(ValueError):
                    check(dict(item, **change))
            with self.assertRaises(ValueError):
                check(item, frames=0)

    def test_partial_staging_preserves_preexisting_file(self):
        media = self.root / 'fixtures'
        assets = self.root / 'example' / 'assets'
        media.mkdir()
        assets.mkdir(parents=True)
        for name in ['bench-matrix.json', 'bench-a.mp4', 'bench-b.mp4']:
            (media / name).write_bytes(b'generated')
        original = assets / 'bench-b.mp4'
        original.write_bytes(b'host')
        with patch.object(runner, 'FIXTURES', media), patch.object(runner, 'EXAMPLE', assets.parent):
            with self.assertRaises(FileExistsError):
                with runner.stage(['bench-a.mp4', 'bench-b.mp4']):
                    self.fail('A pre-existing asset should prevent staging')
            self.assertEqual([original], list(assets.iterdir()))
            self.assertEqual(b'host', original.read_bytes())
            with self.assertRaises(RuntimeError):
                with runner.stage(['bench-a.mp4']):
                    self.assertTrue((assets / 'bench-a.mp4').samefile(media / 'bench-a.mp4'))
                    raise RuntimeError('interrupted run')
            self.assertEqual([original], list(assets.iterdir()))
            self.assertEqual(b'generated', (media / 'bench-a.mp4').read_bytes())

    def test_automatic_fallback_excludes_oversize_and_degraded_inputs(self):
        cases = [dict(file=name, width=size, height=size) for name, size in
                 [('regular', 400), ('unsupported', 720), ('large', 4320), ('slow', 1080)]]
        native = dict(regular={'outcome': 'smooth'}, unsupported={'outcome': 'rejected'},
                      large={'outcome': 'rejected'}, slow={'outcome': 'degraded'})
        self.assertEqual((['unsupported'], ['large', 'slow']), runner.plan(cases, native))

    def test_flutter_success_cannot_hide_a_codec_service_crash(self):
        path = self.root / 'android.log'
        prefix = 'FEED_TARGET {"kind":"Android emulator"}\nAll tests passed!\n'
        for suffix in ['', 'FEED_CRASH_CHECK {"newSignals":1}\n',
                       'FEED_RUN_FAILED {"code":1}\nFEED_CRASH_CHECK {"newSignals":0}\n']:
            path.write_text(prefix + suffix)
            with self.assertRaises(ValueError):
                runner.read_events(path, 'TARGET')
        path.write_text(prefix + 'FEED_CRASH_CHECK {"newSignals":0}\n')
        self.assertEqual(runner.read_events(path, 'CRASH_CHECK'), [{'newSignals': 0}])

    def test_incomplete_runs_and_blank_outputs_never_count_as_success(self):
        path = self.root / 'results.log'
        recovery = dict(id='recovery', state='playing', frames=6, width=270, height=480)

        def write(item, healthy=recovery, complete=True):
            path.write_text('FEED_MATRIX ' + json.dumps(item) + '\nFEED_RECOVERY ' +
                            json.dumps(healthy) + ('\nAll tests passed!\n' if complete else ''))

        played = dict(id='a', outcome='smooth', state='ended', frames=72, firstMs=40)
        write(played)
        self.assertEqual({'a': played}, runner.records(path, ['a']))
        with self.assertRaises(ValueError):
            runner.records(path, ['a', 'b'])
        for invalid in [dict(played, frames=0), dict(played, outcome='timeout'),
                        dict(played, outcome='rejected', state='failed', players=1, error='decoder')]:
            write(invalid)
            with self.assertRaises(ValueError):
                runner.records(path, ['a'])
        write(played, dict(recovery, frames=1))
        with self.assertRaises(ValueError):
            runner.records(path, ['a'])
        write(played, complete=False)
        with self.assertRaises(ValueError):
            runner.records(path, ['a'])


if __name__ == '__main__':
    unittest.main()
