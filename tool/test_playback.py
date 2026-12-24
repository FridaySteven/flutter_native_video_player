"""Run the feed on an explicitly selected virtual target. Never auto-select a phone."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from fixture_identity import fingerprint

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build'
EXAMPLE = ROOT / 'example'
FIXTURES = BUILD / 'fixtures'
MIXED = ['bench-' + name for name in (
    'avc-360.mp4', 'avc-portrait.mp4', 'avc-2160.mp4', 'hevc-1080.mp4',
    'vp9-720.webm', 'rotated.mp4', '10bit-av1.mp4', 'avc-vertical-2160.mp4', 'square-1080.mp4')]


def read_events(path, label):
    prefix = 'FEED_' + label + ' '
    lines = path.read_text().splitlines()
    if (not any('All tests passed!' in line for line in lines) or
            any(line.startswith('FEED_RUN_FAILED ') for line in lines)):
        raise ValueError(f'No successful test completion in {path.name}')
    targets = [json.loads(line.split(' ', 1)[1]) for line in lines if line.startswith('FEED_TARGET ')]
    if targets and targets[0]['kind'] == 'Android emulator':
        checks = [json.loads(line.split(' ', 1)[1]) for line in lines if line.startswith('FEED_CRASH_CHECK ')]
        if checks != [{'newSignals': 0}]:
            raise ValueError(f'Missing or failed Android crash check in {path.name}')
    return [json.loads(line[len(prefix):]) for line in lines if line.startswith(prefix)]


def manifest():
    path = FIXTURES / 'bench-matrix.json'
    if not path.is_file():
        raise FileNotFoundError('Generate the fixtures first with tool/generate_fixtures.py --matrix')
    cases = json.loads(path.read_text())
    for case in cases:
        name = case['file']
        source = FIXTURES / name
        if (not name.startswith('bench-') or Path(name).name != name or source.is_symlink() or
                not source.is_file() or 'transfer' not in case or case.get('sha256') != fingerprint(source)):
            raise ValueError(f'Stale or invalid matrix input {name}. '
                             'Regenerate and verify the fixtures with tool/generate_fixtures.py --matrix.')
    return cases


@contextmanager
def stage(names):
    """Only link generated fixtures for the lifetime of this matrix invocation."""
    created = []
    try:
        for name in (['bench-matrix.json', *names] if names else []):
            if not name.startswith('bench-') or Path(name).name != name:
                raise ValueError(f'Invalid fixture name {name}')
            source = FIXTURES / name
            target = EXAMPLE / 'assets' / name
            if source.is_symlink() or not source.is_file():
                raise ValueError(f'Invalid generated input {name}')
            # link() fails on an existing name. It never overwrites a host file.
            os.link(source, target)
            created.append((source, target))
        yield
    finally:
        for source, target in created:
            if target.is_file() and not target.is_symlink() and source.samefile(target):
                target.unlink()


def records(path, expected):
    rows = read_events(path, 'MATRIX')
    if not rows or len(set(expected)) != len(expected) or [r['id'] for r in rows] != expected:
        raise ValueError(f'Incomplete or out-of-order matrix in {path.name}')
    recovery = read_events(path, 'RECOVERY')
    if (len(recovery) != 1 or recovery[0]['id'] != 'recovery' or
            recovery[0]['state'] != 'playing' or recovery[0]['frames'] < 3 or
            (recovery[0]['width'], recovery[0]['height']) != (270, 480)):
        raise ValueError(f'Missing known-good recovery in {path.name}')
    for row in rows:
        if row['outcome'] not in ('smooth', 'degraded', 'rejected'):
            raise ValueError(f'Unresolved playback for {row["id"]}')
        if row['outcome'] == 'rejected':
            if not row['error'] or row['state'] != 'failed' or row['players'] != 0:
                raise ValueError(f'Incomplete failure handling for {row["id"]}')
        elif row['state'] != 'ended' or row['frames'] < 3 or row['firstMs'] is None:
            raise ValueError(f'No playback evidence for {row["id"]}')
    return {r['id']: r for r in rows}


def plan(cases, native):
    copies = []
    prepared = []
    for case in cases:
        name = case['file']
        result = native[name]
        if result['outcome'] == 'smooth':
            continue
        if result['outcome'] == 'rejected' and case['width'] * case['height'] <= 4096 * 2304:
            copies.append(name)
        else:
            prepared.append(name)
    return copies, prepared


def capture(*args):
    return subprocess.check_output(args, text=True, timeout=25).strip()


def verify_virtual(target, identifier):
    if target == 'android':
        if not re.fullmatch(r'emulator-\d+', identifier):
            raise ValueError('Use an explicit Android emulator serial')
        name = capture('adb', '-s', identifier, 'emu', 'avd', 'name')
        if not name.endswith('OK'):
            raise ValueError('The selected target is not an Android emulator')
        print('Android emulator', name.splitlines()[0], flush=True)
        return {'kind': 'Android emulator'}
    sims = json.loads(capture('xcrun', 'simctl', 'list', 'devices', 'booted', '-j'))
    for runtime, devices in sims['devices'].items():
        for device in devices:
            if 'iOS-' in runtime and device['udid'] == identifier and device['state'] == 'Booted':
                print('iOS simulator', device['name'], runtime, flush=True)
                return {'kind': 'iOS simulator', 'model': device['name'],
                        'runtime': runtime.split('iOS-', 1)[1].replace('-', '.')}
    raise ValueError('Use the UUID of an already booted iOS simulator')


def media3_pin():
    gradle = (ROOT / 'android' / 'build.gradle.kts').read_text()
    match = re.search(r'^\s*val media3 = "([^"]+)"', gradle, re.MULTILINE)
    if not match:
        raise ValueError('Cannot identify the Media3 version for the Android test')
    return match[1]


def target_profile(target, identifier):
    info = verify_virtual(target, identifier)
    if target == 'android':
        data = capture('adb', '-s', identifier, 'shell',
                       'getprop ro.build.version.sdk; getprop ro.product.cpu.abi; nproc; '
                       'getconf PAGE_SIZE; grep ^MemTotal /proc/meminfo').splitlines()
        info.update(api=int(data[0]), abi=data[1], cores=int(data[2]), pageBytes=int(data[3]),
                    memoryKiB=int(data[4].split()[1]), media3Pin=media3_pin())
    return info


def crash_signals(serial):
    log = capture('adb', '-s', serial, 'logcat', '-b', 'crash', '-d')
    signals = {line for line in log.splitlines()
               if re.search(r'Fatal signal|FATAL EXCEPTION|signal \d+ \(', line)}
    # A blocked codec service can die when the client exits. The emulator's
    # init process can report this even when tombstoned wrote no crash entry.
    init = capture('adb', '-s', serial, 'logcat', '-b', 'all', '-d', '-s', 'init:I')
    signals.update(line for line in init.splitlines()
                   if re.search(r"Service '[^']*(?:media[.-](?:c2|swcodec|codec|omx)|codec2)[^']*'"
                                r" \(pid \d+\) received signal \d+", line, re.IGNORECASE))
    return signals


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=['android', 'ios'])
    parser.add_argument('identifier', help='emulator-NNNN or booted iOS simulator UUID')
    parser.add_argument('--suite', default='all', choices=[
        'all', 'feed', 'recovery', 'endurance', 'preloaded', 'warm', 'mixed', 'originals',
        'copies', 'prepared', 'large', 'lifecycle', 'latency', 'pixels', 'budgets', 'adapter', 'adaptive',
        'output', 'large-prepared', 'preload-race', 'controls', 'system-controls'])
    parser.add_argument('--require-standby', action='store_true',
                        help='Fail the warm test if hardware admission stays single')
    parser.add_argument('--clip-filter', help='Focus a matrix or texture test on matching fixture names')
    parser.add_argument('--label', default='', help='Record a separate set of logs for a test configuration')
    parser.add_argument('--audio-track', action='store_true', help='Exercise unmuted audio selection during swipe benchmarks')
    parser.add_argument('--mixed-waves', type=int, default=12,
                        help='Number of forward and reverse mixed-format bursts (1 to 240)')
    parser.add_argument('--allow-8k', action='store_true', help='Raise only the lab preparation budget')
    args = parser.parse_args()
    if not 1 <= args.mixed_waves <= 240:
        parser.error('--mixed-waves must be between 1 and 240')
    if args.suite in ('large', 'large-prepared', 'adaptive', 'output') and not args.allow_8k:
        parser.error('Testing automatic recovery for oversized inputs requires --allow-8k')
    if args.clip_filter and args.suite not in ('originals', 'copies', 'prepared', 'output'):
        parser.error('--clip-filter requires an individual format matrix suite')
    if args.label and not re.fullmatch(r'[a-z][a-z0-9-]*', args.label):
        parser.error('Use a lowercase label without spaces')
    prefix = args.target + ('-' + args.label if args.label else '')
    profile = target_profile(args.target, args.identifier)
    BUILD.mkdir(exist_ok=True)
    before = crash_signals(args.identifier) if args.target == 'android' else set()

    def run(test, suffix='', *flags, media=None):
        path = BUILD / f'{prefix}-{test}{suffix}.log'
        command = ['fvm', 'flutter', 'test', '--no-pub', '-d', args.identifier,
                   f'integration_test/{test}_test.dart', '--reporter', 'expanded', *flags]
        print('Running', path.stem, flush=True)
        with stage(media), path.open('w') as log:
            print('FEED_TARGET', json.dumps(profile), file=log, flush=True)
            proc = subprocess.Popen(command, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, cwd=EXAMPLE, text=True)
            for line in proc.stdout:
                log.write(line)
                log.flush()
                if line.startswith('FEED_MATRIX '):
                    row = json.loads(line.split(' ', 1)[1])
                    print(row['id'], row['outcome'], flush=True)
                elif line.startswith('FEED_') or 'All tests passed!' in line:
                    print(line.rstrip(), flush=True)
            code = proc.wait()
        with path.open('a') as log:
            if code:
                print('FEED_RUN_FAILED', json.dumps({'code': code}), file=log)
            if args.target == 'android':
                new_signals = crash_signals(args.identifier) - before
                print('FEED_CRASH_CHECK', json.dumps({'newSignals': len(new_signals)}), file=log)
                if new_signals:
                    raise RuntimeError('New Android emulator crash entry during ' + path.stem)
        if code:
            print('\n'.join(path.read_text().splitlines()[-24:]), file=sys.stderr)
            raise RuntimeError(f'{path.name} failed with code {code}')
        return path

    def enabled(suite):
        return args.suite in ('all', suite)

    if args.suite == 'system-controls':
        print('Send this virtual app home and reopen it at FEED_HOME_READY.', flush=True)
        run('system_controls', '', '--dart-define=OS_CYCLE=true')
        return
    if args.suite == 'lifecycle':
        print('Send this virtual app home and reopen it at each FEED_HOME_READY signal.', flush=True)
        run('lifecycle', '', '--dart-define=OS_CYCLE=true')
        return
    if args.suite == 'budgets':
        run('compatibility', '-budgets', '--plain-name', 'budgets and cancellation')
        return
    if args.suite == 'adapter':
        run('compatibility')
        return
    if enabled('feed'):
        run('feed_suite')
    if enabled('controls'):
        run('controls')
    if enabled('recovery'):
        run('recovery')
    if enabled('latency'):
        run('latency')
    if enabled('pixels'):
        run('pixels')
    audio = '--dart-define=AUDIO_TRACK=' + str(args.audio_track).lower()
    if args.suite == 'preload-race':
        # Commit as soon as the requested neighbor is available. This can
        # invalidate other items while their preparation callbacks are queued.
        run('endurance', '-race', '--dart-define=WAIT_PRELOAD=true', '--dart-define=COUNT=1000', audio)
        return
    if enabled('endurance'):
        run('endurance', '', audio)
    if enabled('preloaded'):
        run('endurance', '-preloaded', '--dart-define=WAIT_PRELOAD=true', '--dart-define=COUNT=100', audio)
    if enabled('warm'):
        run('warm_pool', '-dual' if args.require_standby else '',
            '--dart-define=REQUIRE_STANDBY=' + str(args.require_standby).lower())
    if enabled('mixed'):
        run('mixed', '', '--dart-define=MIXED_CLIPS=' + ','.join(MIXED),
            f'--dart-define=MIXED_WAVES={args.mixed_waves}', media=MIXED)
    if args.suite in ('feed', 'controls', 'recovery', 'endurance', 'preloaded', 'warm', 'mixed', 'latency', 'pixels'):
        return
    cases = manifest()
    if args.suite == 'output':
        ids = [c['file'] for c in cases if not args.clip_filter or re.search(args.clip_filter, c['file'])]
        if not ids:
            raise ValueError('No matching media')
        path = run('output', '-focused' if args.clip_filter else '',
                   '--dart-define=OUTPUT_CLIPS=' + ','.join(ids), media=ids)
        if [item['id'] for item in read_events(path, 'OUTPUT')] != ids:
            raise ValueError('Missing Flutter texture samples')
        return
    if args.suite == 'adaptive':
        # No results from a prior run influence playback in this feed.
        ids = [c['file'] for c in cases]
        records(run('format_matrix', '-adaptive', '--dart-define=COMPAT=true',
                    '--dart-define=ADAPTIVE_FEED=true', '--dart-define=LARGE_BUDGET=true',
                    media=ids), ids)
        return
    if args.suite in ('large', 'large-prepared'):
        ids = [c['file'] for c in cases if c['width'] * c['height'] > 4096 * 2304]
        exact = '|'.join(re.escape(name) for name in ids)
        mode = 'true' if args.suite == 'large-prepared' else 'false'
        records(run('format_matrix', '-' + args.suite, '--dart-define=COMPAT=true',
                    '--dart-define=PREPARE=' + mode,
                    '--dart-define=LARGE_BUDGET=true', '--dart-define=CLIP_FILTER=^(?:' + exact + ')$',
                    media=ids), ids)
        return
    if args.clip_filter and args.suite == 'originals':
        selected = [c['file'] for c in cases if re.search(args.clip_filter, c['file'])]
        if not selected:
            raise ValueError('No matching media')
        exact = '|'.join(re.escape(name) for name in selected)
        records(run('format_matrix', '-focused', '--dart-define=CLIP_FILTER=^(?:' + exact + ')$',
                    media=selected), selected)
        return
    if enabled('originals'):
        run('format_matrix', media=[c['file'] for c in cases])
    native = records(BUILD / f'{prefix}-format_matrix.log', [c['file'] for c in cases])
    copies, prepared = plan(cases, native)
    for suite, ids, suffix in [('copies', copies, '-compat'), ('prepared', prepared, '-prepared')]:
        if not enabled(suite):
            continue
        if not ids:
            if args.clip_filter:
                raise ValueError('No matching media for this route')
            print('No fixtures need', suite, flush=True)
            continue
        if args.clip_filter:
            ids = [name for name in ids if re.search(args.clip_filter, name)]
            if not ids:
                raise ValueError('No matching media for this route')
            suffix += '-focused'
        flags = ['--dart-define=COMPAT=true']
        if suite == 'prepared':
            if not args.allow_8k and any(c['file'] in ids and c['width'] * c['height'] > 4096 * 2304
                                         for c in cases):
                raise ValueError('Preparing 8K in this lab requires --allow-8k')
            flags.append('--dart-define=PREPARE=true')
        exact = '|'.join(re.escape(name) for name in ids)
        flags.append('--dart-define=CLIP_FILTER=^(?:' + exact + ')$')
        records(run('format_matrix', suffix, *flags, media=ids), ids)


if __name__ == '__main__':
    main()
