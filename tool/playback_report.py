"""Build an auditable per-clip report from completed virtual playback runs."""
import argparse
from collections import Counter
import csv
import json
from math import ceil
import re
from statistics import median
from test_playback import BUILD, ROOT, MIXED, manifest, media3_pin, plan, read_events, records

DOCS = ROOT / 'docs'
TARGETS = ['android', 'ios']
ADDITIONAL = ['android-high', 'android-next', 'ios-next']
FIELDS = ['id', 'codec', 'width', 'height', 'fps', 'seconds', 'pixel', 'audio', 'transfer', 'sha256']
METRICS = ['outcome', 'error', 'width', 'height', 'frames', 'drops', 'stalls', 'firstMs',
           'preparationMs', 'durationMs', 'elapsedMs', 'attempts', 'peak', 'decoder', 'aspectOk',
           'audioSelected', 'audioOk', 'remuxed']


def single(path, key):
    (item,) = read_events(path, key)
    return item


def target_row(label, profile):
    if profile['kind'] == 'iOS simulator':
        return [label, profile['model'] + ' simulator', 'iOS ' + profile['runtime'], '—', '—', '—']
    return [label, profile['abi'] + ' emulator', 'API ' + str(profile['api']),
            profile['cores'], round(profile['memoryKiB'] / 1024**2, 2),
            profile['pageBytes'] // 1024]


def memory_row(label, samples):
    if ([sample['step'] for sample in samples] != list(range(50, 1001, 50)) or
            any(sample['rssBytes'] <= 0 for sample in samples)):
        raise ValueError(f'Incomplete memory observations on {label}')
    sizes = [sample['rssBytes'] / 1024**2 for sample in samples]
    return [label, *[round(item, 1) for item in
                     [median(sizes[:5]), median(sizes[-5:]), max(sizes), sizes[-1]]]]


def preload_trials(profiles, labels):
    rows = []
    for platform, profile in profiles.items():
        path = BUILD / f'{platform}-endurance-race.log'
        if not path.exists():
            continue
        if single(path, 'TARGET') != profile:
            raise ValueError(f'Different player or guest in {path.name}')
        item = single(path, 'PRELOAD_SUMMARY')
        samples = read_events(path, 'ENDURANCE')
        memory_row(labels[platform], samples)
        if (item['commits'] != 1000 or item['preloaded'] != 1000 or item['retries'] or
                item['peak'] not in (1, 2) or not 0 <= item['warm'] <= item['commits'] or
                any(s['retries'] or not 1 <= s['peak'] <= item['peak'] for s in samples)):
            raise ValueError(f'Incomplete preload handoffs in {path.name}')
        rows.append([labels[platform], item['preloaded'], item['warm'], item['p50'],
                     item['p95'], item['max'], item['peak'], item['retries']])
    if not rows:
        return []
    return ['### Repeated preload cancellation', '',
            'This extra run commits each selection as soon as the destination preload finishes. '
            'Other callbacks can still be pending when the player changes the preload window. '
            'It reverses direction every 30 selections. Warm counts decoded frames reused. '
            'Times are milliseconds from selection to first frame and exclude the preload wait.', '',
            *table(['Platform', 'Preloaded', 'Warm', 'Median', 'P95', 'Max', 'Peak players',
                    'Retries'], rows), '']


def audio_trials(platform, label, profile):
    """Keep muted and audio-enabled trials on the same virtual configuration."""
    high = platform == 'android-high'
    extra = platform + ('-muted' if high else '-audio')
    paths = [BUILD / f'{extra}-endurance{suffix}.log' for suffix in ['', '-preloaded']]
    if not any(path.exists() for path in paths):
        return []
    rows = []
    for test, suffix, event, commits in [('Continuous', '', 'ENDURANCE_SUMMARY', 1000),
                                         ('Preloaded', '-preloaded', 'PRELOAD_SUMMARY', 100)]:
        for enabled in [False, True]:
            prefix = platform if enabled == high else extra
            path = BUILD / f'{prefix}-endurance{suffix}.log'
            if single(path, 'TARGET') != profile:
                raise ValueError(f'Different hardware in {path.name}')
            item = single(path, event)
            if (item['commits'] != commits or item['retries'] or
                    enabled and item['audioSelections'] == 0 or
                    not enabled and platform.startswith('android') and item['audioSelections']):
                raise ValueError(f'Incomplete {test} comparison on {label}')
            rows.append([label, test, 'On' if enabled else 'Muted', item['warm'],
                         item['audioSelections'], item['p50'], item['p95'], item['p99'],
                         item['max'], item['peak']])
    return rows


def verify_smooth(case, item):
    """Check the measurements against the manifest independently of the app label."""
    if case.get('sha256') != item.get('sha256'):
        raise ValueError(f"Stale playback measurement for {case['file']}")
    if item['outcome'] != 'smooth':
        return
    encoded = item['converted'] and not item.get('remuxed', False)
    fps = 30 if encoded else min(case['fps'], 60)
    aspect = case['width'] / case['height']
    # A constant-rate conversion can fill the last partial interval. For
    # example, the AVI muxer extends the 2.4 s fixture to 2.433 s.
    max_frames = ceil((30 if encoded else case['fps']) * case['seconds']) + int(encoded)
    if (item['frames'] < .9 * fps * case['seconds'] or item['stalls'] != 0 or
            item['frames'] > max_frames or item['firstMs'] < 0 or
            abs(item['durationMs'] - 1000 * case['seconds']) > 150 * case['seconds'] + 120 or
            item['height'] <= 0 or abs(item['width'] / item['height'] / aspect - 1) >= .02 or
            item['audioSelected'] != (case['audio'] is not None) or
            not item['converted'] and item['attempts'] != 1 or
            not encoded and (item['width'], item['height']) != (case['width'], case['height']) or
            encoded and max(item['width'], item['height']) > 854):
        raise ValueError(f"Playability label disagrees with measurements for {case['file']}")


def results(target, cases):
    native_path = BUILD / f'{target}-format_matrix.log'
    profile = single(native_path, 'TARGET')
    native = records(native_path, [case['file'] for case in cases])
    for suite in ['feed_suite', 'recovery', 'mixed', 'endurance', 'endurance-preloaded', 'warm_pool',
                  'latency', 'pixels']:
        if single(BUILD / f'{target}-{suite}.log', 'TARGET') != profile:
            raise ValueError(f'Target changed before {target}-{suite}. Rerun the complete suite.')
    copies, prepared = plan(cases, native)
    alternatives = {}
    for group, suffix in [(copies, 'compat'), (prepared, 'prepared')]:
        if group:
            path = BUILD / f'{target}-format_matrix-{suffix}.log'
            if single(path, 'TARGET') != profile:
                raise ValueError(f'Target changed before {path.name}')
            alternatives.update(records(path, group))
    for case in cases:
        name = case['file']
        original = native[name]
        if original['converted']:
            raise ValueError(f'Unexpected copy in original test for {name}')
        if original['outcome'] != 'smooth':
            route = alternatives[name]
            if not route['converted'] or route['outcome'] != 'smooth':
                raise ValueError(f'No verified smooth playback route for {target} {name}')
        for item in [original, alternatives.get(name)]:
            if item:
                verify_smooth(case, item)
            if item and (item['peak'] > 1 or (item['outcome'] == 'smooth' and
                                              not (item['aspectOk'] and item['audioOk']))):
                raise ValueError(f'Slot, geometry or audio failure for {target} {name}')
    feed = BUILD / f'{target}-feed_suite.log'
    if single(feed, 'BUDGET_RECOVERY') != {'rejected': 12, 'encoded': True}:
        raise ValueError(f'Missing budget rejection recovery for {target}')
    remux = single(feed, 'REMUX')
    encoded = single(feed, 'REMUX_REPLACED')
    if (remux['frames'] < 108 or remux['state'] != 'ended' or
            encoded['state'] != 'playing' or encoded['attempts'] != 1):
        raise ValueError(f'Incomplete stream copy and replacement for {target}')
    interactions = {k: single(feed, k) for k in [
        'INITIAL', 'FORWARD', 'BACK', 'REVERSE_HOLD', 'FLING', 'AUDIO_ONLY', 'BAD',
        'SLOW_SKIP', 'RETRY', 'HTTP', 'HLS', 'CMAF', 'REFRESH', 'COPY', 'COPY_REUSE',
        'REMUX_REUSE', 'UNMUTED']}
    for key in ['COPY_REUSE', 'REMUX_REUSE']:
        again = interactions[key]
        if (not again['cache'] or again['attempts'] != 1 or again['state'] != 'playing' or
                again['frames'] < 3 or again['firstMs'] is None):
            raise ValueError(f'Failed preload of a prepared copy on {target}: {key}')
    interactions['PRELOADED'] = single(BUILD / f'{target}-endurance-preloaded.log', 'PRELOAD_SUMMARY')
    interactions['ENDURANCE'] = single(BUILD / f'{target}-endurance.log', 'ENDURANCE_SUMMARY')
    if interactions['PRELOADED']['preloaded'] != 100 or interactions['ENDURANCE']['commits'] != 1000:
        raise ValueError('Run the full endurance and preload tests first')
    return native, alternatives, interactions


def clip_cell(row):
    if not row:
        return '—'
    if row['outcome'] == 'rejected':
        return f"Rejected ({row['error']})"
    label = row['outcome'].capitalize()
    if row['converted']:
        label = 'Prepared' if row['preparationMs'] else 'Remuxed' if row['remuxed'] else 'Encoded'
        return f"{label} {row['width']}×{row['height']} · {row['preparationMs'] + row['firstMs']} ms"
    return f"{label} · {row['frames']} frames"


def table(headers, rows):
    return ['| ' + ' | '.join(headers) + ' |', '|' + '---|' * len(headers)] + [
        '| ' + ' | '.join(map(str, row)) + ' |' for row in rows]


def original_coverage(cases, runs, labels):
    """Count individual files. Codec, container and frame rate can differ at the same size."""
    sizes = {}
    for case in cases:
        sizes.setdefault((case['width'], case['height']), set()).add(case['file'])
    players = sorted(runs, key=lambda k: k.split('-')[0])
    supported = [{name for name, item in runs[key][0].items() if item['outcome'] == 'smooth'}
                 for key in players]
    everywhere = set.intersection(*supported)
    somewhere = set.union(*supported)
    nowhere = {case['file'] for case in cases} - somewhere
    rows = []
    for width, height in sorted(sizes, key=lambda size: (size[0] * size[1], size)):
        group = sizes[width, height]
        rows.append([f'{width}×{height}', len(group), *[len(group & ok) for ok in supported]])
    differences = []
    for family in ('android', 'ios'):
        family_sets = [ok for key, ok in zip(players, supported) if key.startswith(family)]
        if len(family_sets) > 1:
            differences.extend(sorted(set.union(*family_sets) - set.intersection(*family_sets)))
    return ['### Original playback by display size', '',
            f'**{len(everywhere)}** files met the original playback target on every guest. '
            f'**{len(somewhere - everywhere)}** did so on some guests. '
            f'**{len(nowhere)}** needed a different playback route on all guests.', '',
            *(['Files needing a fallback everywhere include ' +
               ', '.join(f"`{name.removeprefix('bench-')}`" for name in sorted(nowhere)) + '.', '']
              if nowhere else []),
            *(['Original playback differed between configurations of the same operating system for ' +
               ', '.join(f"`{name.removeprefix('bench-')}`" for name in sorted(set(differences))) + '.', '']
              if differences else []),
            'Each platform column counts smooth originals out of the files at that display size. '
            'A size can include several codecs, frame rates and containers. '
            'Portrait and landscape sizes are separate. The [fixture tables](#every-fixture) '
            'show the outcome and copy size for each input.', '',
            *table(['Display', 'Files', *[labels[k] for k in players]], rows), '']


def repeatability(cases, runs, profiles, labels):
    ids = [c['file'] for c in cases
           if re.fullmatch(r'bench-(avc|hevc)-(2160(-60)?|4320)\.mp4', c['file'])]
    rows = []
    for target, profile in profiles.items():
        label = labels[target]
        paths = [BUILD / f'{target}-repeat{n}-format_matrix-focused.log' for n in (1, 2)]
        if not any(path.exists() for path in paths):
            continue
        if any(single(path, 'TARGET') != profile for path in paths):
            raise ValueError(f'Unexpected repeatability profile for {target}')
        attempts = [runs[target][0]] + [records(path, ids) for path in paths]
        for name in ids:
            samples = [run[name] for run in attempts]
            case = next(c for c in cases if c['file'] == name)
            for sample in samples:
                verify_smooth(case, sample)
            totals = Counter(r['outcome'] for r in samples)
            rows.append([label, name.removeprefix('bench-'), totals['smooth'],
                         totals['degraded'], totals['rejected'],
                         ' / '.join(str(r['frames']) for r in samples),
                         ' / '.join(str(r['firstMs'] or '—') for r in samples),
                         ' / '.join(str(r['durationMs'] or '—') for r in samples)])
    if not rows:
        return []
    return ['### Repeated 4K and 8K playback', '',
            'The original run and two extra passes used the same six files. Each file received '
            'three native attempts in separate test runs. Frame counts, first-frame times and '
            'time from first picture to end follow run order. A rejected clip has no first frame. '
            'These 2.4-second clips have a playback limit of 2,880 ms after the first frame.', '',
            *table(['Platform', 'Source', 'Smooth', 'Degraded', 'Rejected', 'Frames', 'First ms',
                    'Playback ms'], rows), '']


def cold_starts(profile):
    """Use measured outcomes, even though an originals-only test can complete with drops."""
    name = 'bench-avc-4320.mp4'
    rows = []
    for title, label, count in [('Preroll only', 'prime', 3), ('220 ms cap', 'cold', 5),
                                ('300 ms cap', 'primed', 5), ('30 Hz video callbacks', 'cadence', 5),
                                ('Buffered at 30 Hz', 'launch', 5),
                                ('Display refresh', 'nativecadence', 5)]:
        paths = [BUILD / f'ios-{label}{n}-format_matrix-focused.log' for n in range(1, count + 1)]
        if not any(path.exists() for path in paths):
            continue
        if any(single(path, 'TARGET') != profile for path in paths):
            raise ValueError('Inconsistent iOS cold launch profiles')
        items = [records(path, [name])[name] for path in paths]
        if any(item['converted'] or item['frames'] > 72 for item in items):
            raise ValueError('Unexpected conversion or repeated frame in iOS cold launch')
        rows.append([title, sum(item['outcome'] == 'smooth' for item in items), count,
                     *[' / '.join(str(item[k]) for item in items)
                       for k in ['frames', 'firstMs', 'durationMs']]])
    if not rows:
        return []
    return ['### 8K H.264 as the first clip on iOS', '',
            'Each attempt starts a separate simulator test process with the 8K original first. '
            'The OS may keep file data between launches. All rows include their slow attempts. '
            'Preroll prepares the decoder before the playback clock starts. The player counts a '
            'repeated opening timestamp once. Times are in launch order.', '',
            *table(['Player', 'Smooth', 'Launches', 'Frames of 72', 'First ms',
                    'Playback ms'], rows), '']


def cold_failures(labels):
    """Display earlier misses alongside the explicit retests, outside timing summaries."""
    rows = []
    trials = [
        ('ios', 'Fixed 150 ms start', 'ios-scheduled/ios-format_matrix-large'),
        ('ios', 'Memory check', 'before-picture-guard/ios-first-host-budget'),
        ('ios', 'Before preload change', 'ios-scheduled/ios-large-before-shedding'),
        ('ios', 'After readbacks', 'ios-scheduled/ios-after-output-large'),
        ('ios-next', 'After readbacks', 'ios-scheduled/ios-next-after-output-large'),
        ('ios-next', 'After conversions', 'ios-scheduled/ios-next-after-prepared-large'),
        ('ios-next', 'Extra wait after readbacks', 'ios-scheduled/ios-next-held-after-output-large'),
    ]
    for target, title, filename in trials:
        path = BUILD / 'baselines' / (filename + '.log')
        if not path.exists() or target not in labels:
            continue
        for line in path.read_text().splitlines():
            if not line.startswith('FEED_MATRIX '):
                continue
            item = json.loads(line.split(' ', 1)[1])
            if item['id'] == 'bench-avc-4320.mp4' and item['outcome'] == 'degraded':
                rows.append([labels[target], title, item['frames'], item['firstMs'],
                             item['durationMs'], item['stalls']])
    if not rows:
        return []
    return ['### Earlier 8K H.264 failures', '',
            'These additional development runs missed the smoothness target. They are separate '
            'from the repeated launches below. A successful retest does not guarantee that a '
            'cold 8K original will play smoothly when the system is busy. The extra wait on a '
            'new player increased startup time and was removed after another stall.', '',
            *table(['Platform', 'Trial', 'Frames of 72', 'First ms', 'Playback ms', 'Stalls'], rows), '']


def cold_pairs(profile, extra_os=False):
    """Keep experimental failures visible without mixing them into the validated runs."""
    rows = []
    trials = [('Initial pair', 'pair', 3), ('Delayed preload', 'steady', 5),
              ('Late frame recovery', 'recover', 4),
              ('Buffered start', 'buffered', 4), ('Buffered at 30 Hz', 'qualified', 5),
              ('Display refresh', 'display', 5), ('Variable clock lead', 'lead', 5)]
    if extra_os:
        trials = [('Variable clock lead', 'nextbase', 5), ('New player wait', 'nexthold', 5),
                  ('Matched rates', 'matched', 5)]
    for title, label, count in trials:
        paths = [BUILD / f'ios-{label}{n}-format_matrix-large.log' for n in range(1, count + 1)]
        if not any(path.exists() for path in paths):
            continue
        first, second = [], []
        passed = 0
        for path in paths:
            lines = path.read_text().splitlines()

            def diagnostic(key):
                return [json.loads(line.split(' ', 1)[1]) for line in lines
                        if line.startswith('FEED_' + key + ' ')]

            if diagnostic('TARGET') != [profile]:
                raise ValueError(f'Invalid diagnostic profile in {path.name}')
            avc, hevc = diagnostic('MATRIX')
            if ([avc['id'], hevc['id']] != ['bench-avc-4320.mp4', 'bench-hevc-4320.mp4'] or
                    avc['converted'] or hevc['converted']):
                raise ValueError(f'Unexpected 8K handoff in {path.name}')
            success = any('All tests passed!' in line for line in lines)
            if success == bool(diagnostic('RUN_FAILED')):
                raise ValueError(f'Invalid diagnostic completion in {path.name}')
            passed += int(success)
            first.append(avc)
            second.append(hevc)
        rows.append([title, f'{passed}/{count}',
                     *[' / '.join(str(item[key]) for item in first)
                       for key in ['frames', 'firstMs', 'durationMs', 'stalls']],
                     ' / '.join(str(item['frames']) for item in second)])
    if not rows:
        return []
    return [f"### Cold 8K handoff diagnostics on iOS {profile['runtime']}", '',
            'Each launch played H.264 first, HEVC second, then a small recovery clip. '
            'Values are in launch order. Both 8K originals contain 72 frames. These separate '
            'experiments include failed suites and do not contribute to any benchmark distribution. '
            'A recovered stall remains a failure. The retained player uses variable clock lead '
            'and primes at 1.25×. Matched rates primed at 1×. Conditions on the shared host '
            'varied across these small samples.', '',
            *table(['Build', 'Pairs passed', 'AVC frames', 'AVC first ms', 'AVC playback ms',
                    'AVC stalls', 'HEVC frames'], rows), '']


def large_budget(cases, profiles, labels):
    names = [c['file'] for c in cases if c['width'] * c['height'] > 4096 * 2304]
    rows = []
    copies = []
    for target, profile in profiles.items():
        path = BUILD / f'{target}-format_matrix-large.log'
        if not path.exists():
            continue
        label = labels[target]
        if single(path, 'TARGET') != profile:
            raise ValueError(f'Unexpected 8K profile for {target}')
        for name, item in records(path, names).items():
            verify_smooth(next(case for case in cases if case['file'] == name), item)
            if item['outcome'] != 'smooth' or item['preparationMs'] or not item['audioOk']:
                raise ValueError(f'Incomplete high-budget run for {target} {name}')
            rows.append([label, name.removeprefix('bench-'),
                         'Local copy' if item['converted'] else 'Original',
                         f"{item['width']}×{item['height']}", item['firstMs'], item['frames'], item['drops']])
        prepared = BUILD / f'{target}-format_matrix-large-prepared.log'
        if not prepared.exists():
            continue
        if single(prepared, 'TARGET') != profile:
            raise ValueError(f'Unexpected 8K conversion profile on {target}')
        for name, item in records(prepared, names).items():
            verify_smooth(next(c for c in cases if c['file'] == name), item)
            if (item['outcome'] != 'smooth' or not item['converted'] or item['remuxed'] or
                    item['preparationMs'] <= 0 or item['attempts'] != 1 or item['peak'] != 1):
                raise ValueError(f'Incomplete pre-encoded fallback on {target} {name}')
            copies.append([label, name.removeprefix('bench-'), f"{item['width']}×{item['height']}",
                           item['preparationMs'], item['firstMs'], item['frames'], item['stalls']])
    if not rows:
        return []
    return ['### Optional 8K input budget', '',
            'A separate run raised the local converter limit and selected the original first with '
            'an empty copy cache. First-frame time includes any rejection and conversion. '
            'This configuration can have a high peak memory cost. The default 4K input limit applies '
            'to the converter only. It does not restrict native playback.', '',
            *(['A separate test prepared both short 8K clips locally before selection, including '
               'on simulators capable of decoding the originals. Those times show the cost of '
               'a lower-resolution fallback. These preparations do not count toward original '
               'playback or the continuous feed.', '',
               *table(['Platform', 'Source', 'Copy size', 'Prepare ms', 'Open ms', 'Frames',
                       'Stalls'], copies), '', 'The original-first run follows.', ''] if copies else []),
            *table(['Platform', 'Source', 'Route', 'Output', 'First ms', 'Frames', 'Drops'], rows), '']


def adaptive_feed(cases, profiles, labels):
    """A full sequential feed never looks up the result of the isolated run."""
    metrics = ['outcome', 'decoder', 'width', 'height', 'firstMs', 'durationMs', 'elapsedMs',
               'frames', 'drops', 'stalls', 'attempts', 'peak', 'cache', 'warm', 'audioSelected',
               'aspectOk', 'audioOk', 'rssBytes']
    header = ['platform', 'file', 'video', 'audio', 'sourceWidth', 'sourceHeight', 'sourceFps',
              'seconds', 'pixel', 'transfer', 'sha256', 'route', *metrics]
    details = [header]
    summary = []
    startup = []
    delivery = []
    for platform, profile in profiles.items():
        path = BUILD / f'{platform}-format_matrix-adaptive.log'
        if not path.exists():
            continue
        if single(path, 'TARGET') != profile:
            raise ValueError(f'Unexpected adaptive feed profile in {path.name}')
        items = records(path, [c['file'] for c in cases])
        times = {'original': [], 'remuxed': [], 'encoded': []}
        frame_ratios = {}
        high_rates = []
        lower_rates = []
        for case in cases:
            item = items[case['file']]
            verify_smooth(case, item)
            route = 'original'
            if item['converted']:
                route = 'remuxed' if item['remuxed'] else 'encoded'
            fps = 30 if route == 'encoded' else min(case['fps'], 60)
            frame_ratios[case['file']] = item['frames'] / (case['seconds'] * fps)
            if case['fps'] > 60:
                high_rates.append(f"{case['codec']} {item['frames']}")
            else:
                lower_rates.append(item['drops'])
            times[route].append(item['firstMs'])
            if (item['outcome'] != 'smooth' or item['preparationMs'] or
                    not 1 <= item['peak'] <= 2 or item['stalls'] or
                    not item['audioOk'] or not item['aspectOk'] or
                    item['converted'] and item['attempts'] < 2 or
                    route == 'original' and item['attempts'] != 1 or
                    route == 'remuxed' and (case['width'], case['height']) !=
                    (item['width'], item['height'])):
                raise ValueError(f"Adaptive feed missed target for {platform} {case['file']}")
            details.append([labels[platform], case['file'], case['codec'], case['audio'],
                            case['width'], case['height'], case['fps'], case['seconds'], case['pixel'],
                            case.get('transfer'), case.get('sha256'), route, *[item[k] for k in metrics]])
        played = list(items.values())
        slowest = max(played, key=lambda v: v['firstMs'])
        fewest = min(frame_ratios, key=frame_ratios.get)
        delivery.append([labels[platform], sum(i['stalls'] for i in played),
                         f"{sum(d > 0 for d in lower_rates)} of {len(lower_rates)}",
                         f"{100 * frame_ratios[fewest]:.1f}%",
                         fewest.removeprefix('bench-') if frame_ratios[fewest] < 1 else '—',
                         ', '.join(high_rates) or '—'])
        row = [labels[platform]]
        for route, samples in times.items():
            if samples:
                row.append(median(samples))
                if route != 'remuxed':
                    row.append(sorted(samples)[ceil(.95 * len(samples)) - 1])
            else:
                row.extend(['—'] * (1 if route == 'remuxed' else 2))
        startup.append([*row, slowest['id'].removeprefix('bench-')])
        summary.append([labels[platform], len(played), *map(len, times.values()),
                        sum(v['warm'] for v in played),
                        max(v['peak'] for v in played), max(v['firstMs'] for v in played),
                        round(max(v['rssBytes'] for v in played) / 1024**2, 1)])
    if not summary:
        return [], []
    return [
        '## Continuous adaptive feed', '',
        'A separate [per-clip run](adaptive-playback.csv) selected all files in order in a single '
        'controller with audio and adaptive pooling. Each source started in its original form. '
        'No file was manually prepared and no results from the isolated tests influenced routing. '
        'The optional adapter was enabled with its **8K lab input limit**. This permits expensive '
        'conversions that the default input budget would decline.', '',
        'Every listed selection completed within the playback thresholds below. Warm counts '
        'prepared frames reused on selection. Worst startup includes any time spent creating a '
        'copy. Max MiB is the highest app resident memory sample at a clip end. Temporary peaks '
        'between these samples may be higher.', '',
        'First-frame times in milliseconds run from the committed selection to the first '
        'available picture. These samples mix local files at different resolutions. '
        'A dash indicates a playback route that was never needed.', '',
        *table(['Platform', 'Original median', 'Original P95', 'Remux median', 'Encode median',
                'Encode P95', 'Slowest input'], startup), '',
        'A pass can include frame drops. The minimum percentage compares the frame count of '
        'each clip to its target over the full duration. The target is the source rate up to '
        '60 fps, or 30 fps for re-encodes. The last column lists frame counts for higher-rate '
        'inputs separately. A 2.4-second 120 fps source has 288 frames and a target of 144. '
        'These are native output counts. The display can present fewer frames.', '',
        *table(['Platform', 'Stalls', 'Clips with drops at ≤60 fps', 'Lowest % of target',
                'Lowest input below 100%', 'Frames for sources >60 fps'], delivery), '',
        *table(['Platform', 'Clips', 'Original', 'Remuxed', 'Encoded', 'Warm',
                'Peak players', 'Worst startup ms', 'Max MiB'], summary), ''], details


def texture_output(cases, profiles, labels, *, include_route=False):
    columns = ['id', 'alternative', 'fromMs', 'toMs', 'before', 'after', 'changed', 'pixels', 'rotation']
    if include_route:
        columns += ['route', 'width', 'height']
    details = [['platform', *columns, 'sha256']]
    summary = []
    controls = []
    for platform, profile in profiles.items():
        path = BUILD / f'{platform}-output.log'
        if not path.exists():
            continue
        rows = read_events(path, 'OUTPUT')
        recovery = single(path, 'RECOVERY')
        if (single(path, 'TARGET') != profile or
                [r['id'] for r in rows] != [c['file'] for c in cases] or
                recovery['id'] != 'recovery' or recovery['state'] != 'playing' or
                recovery['frames'] < 3):
            raise ValueError(f'Incomplete texture evidence on {platform}')
        for case, row in zip(cases, rows):
            if case.get('sha256') != row.get('sha256'):
                raise ValueError(f"Stale texture measurement for {row['id']}")
            if include_route and (row.get('route') not in ('original', 'remuxed', 'encoded') or
                                  not row.get('width') or not row.get('height')):
                raise ValueError(f"Rerun the texture test to capture the route and size for {row['id']}")
            if (row['fromMs'] < 400 or row['toMs'] - row['fromMs'] < 600 or
                    not 16 <= row['changed'] <= row['pixels'] or
                    not all(36 <= row[k] <= 54 for k in ('before', 'after'))):
                raise ValueError(f"Missing picture, motion or orientation on {platform} {row['id']}")
            details.append([labels[platform], *[row[k] for k in columns], row.get('sha256')])
        large = 'bench-avc-4320.mp4' if platform.startswith('ios') else 'bench-avc-2160.mp4'
        if any(c['file'] == large for c in cases):
            interrupted = '—'
            if platform.startswith('ios'):
                pending = single(path, 'CANCEL_START')
                rgb = pending['rgb']
                if (pending['id'] != large or pending['replacementMs'] >= 100 or
                        rgb[2] <= 180 or max(rgb[0], rgb[1]) >= 65):
                    raise ValueError(f'Late preroll after replacing {large} on {platform}')
                interrupted = 'Yes' if pending['pending'] else 'Already visible'
            result = single(path, 'LARGE_CONTROLS')
            rgb = result['rgb']
            if (result['id'] != large or result['replacementMs'] >= 100 or
                    rgb[2] <= 180 or max(rgb[0], rgb[1]) >= 65):
                raise ValueError(f'Late playback after replacing {large} on {platform}')
            controls.append([labels[platform], large.removeprefix('bench-'), interrupted, result['pausedAt'],
                             result['replacementMs'], ', '.join(map(str, rgb))])
        summary.append([labels[platform], len(rows), 2 * len(rows),
                        min(min(r['before'], r['after']) for r in rows),
                        min(r['changed'] for r in rows)])
    if not summary:
        return [], []
    return [
        'In a [separate readback test](rendered-output.csv), every selected fixture had to '
        'paint its six synthetic colour bands in the expected order, including the rotated '
        'video. Two Flutter images taken at least 600 ms apart each had to match at least '
        '36 of 54 sampled locations. At least 16 pixels inside the video had to change by '
        'more than 32 on one or more RGB channels. These checks detect blank, frozen and '
        'incorrectly oriented patterns. They do not measure full-resolution fidelity.', '',
        *table(['Platform', 'Clips', 'Readbacks', 'Fewest matches of 54',
                'Fewest changed pixels'], summary), '',
        *(['A separate test paused a high-resolution original at its first picture, sought to '
           'one second and resumed it. The next attempt was interrupted by a paused blue clip. '
           'After 600 ms the replacement had to stay paused near zero and look blue. '
           'An additional iOS check switched during startup and verified a paused replacement '
           'after 1.1 seconds. Pending records whether the first image was still outstanding.', '',
           *table(['Platform', 'Original', 'Pending', 'First pause ms', 'Replacement ms', 'RGB'],
                  controls), ''] if controls else [])], details


def overview(feed_csv, screen_csv):
    if not feed_csv:
        return []
    header, *values = feed_csv
    selected = [dict(zip(header, row)) for row in values]
    routes = Counter(s['route'] for s in selected)
    worst = max(s['firstMs'] for s in selected)
    return [
        f"**{len(selected)} continuous-feed selections passed** on "
        f"{len({s['platform'] for s in selected})} virtual configurations. "
        f"{routes['original']} played the original, {routes['remuxed']} kept the video stream "
        f"and changed its container, and {routes['encoded']} used a smaller local copy. "
        f"The slowest first frame took {worst:,} ms including conversion.", '',
        'Those runs enabled the optional local adapter and raised its input limit for 8K. '
        'The pass threshold allows some dropped frames and caps the required cadence at 60 fps. '
        'Separate cold starts of 8K H.264 on iOS were less reliable. '
        'These results describe the tested virtual devices and files only.', '',
        '[Resolution comparison](#original-playback-by-display-size) · '
        '[Continuous feed](#continuous-adaptive-feed) · [Swipes](#feed-interaction) · '
        + (f'[{2 * (len(screen_csv) - 1)} picture checks](#visible-texture-output) · '
           if screen_csv else '') +
        '[Measurement limits](#measurement-limits) · [Individual files](#every-fixture)', '',
    ]


def controller_rows(cases, label):
    """Join original-only, adaptive and texture measurements for both guests."""
    if not re.fullmatch(r'[a-z][a-z0-9-]*', label):
        raise ValueError('Use the same lowercase label as the playback test')
    profiles = {}
    labels = {}
    for target in TARGETS:
        key = f'{target}-{label}'
        profile = single(BUILD / f'{key}-format_matrix-adaptive.log', 'TARGET')
        profiles[key] = profile
        if target == 'android':
            if profile['kind'] != 'Android emulator' or profile.get('media3Pin') != media3_pin():
                raise ValueError('Rerun the Android emulator with the pinned Media3 build')
            labels[key] = f"Android API {profile['api']} ({profile['pageBytes'] // 1024} KiB)"
        else:
            if profile['kind'] != 'iOS simulator':
                raise ValueError('Expected iOS simulator measurements')
            labels[key] = f"{profile['model']} simulator (iOS {profile['runtime']})"
    _, matrix = adaptive_feed(cases, profiles, labels)
    _, pictures = texture_output(cases, profiles, labels, include_route=True)
    if len(matrix) != len(cases) * len(profiles) + 1 or len(pictures) != len(matrix):
        raise ValueError('Missing playback or texture run for the controller report')
    originals = {}
    for key, profile in profiles.items():
        path = BUILD / f'{key}-format_matrix.log'
        if single(path, 'TARGET') != profile:
            raise ValueError(f'Different original-only guest in {path.name}')
        rows = records(path, [c['file'] for c in cases])
        for case in cases:
            raw = rows[case['file']]
            verify_smooth(case, raw)
            if raw['converted'] or raw['remuxed'] or raw['preparationMs'] or raw['peak'] > 1:
                raise ValueError(f"Unexpected preparation or second player for {key} {case['file']}")
            originals[(labels[key], case['file'])] = raw
    fields = ['outcome', 'error', 'decoder', 'width', 'height', 'audioSelected', 'firstMs',
              'durationMs', 'frames', 'drops', 'stalls', 'attempts']
    result = [matrix[0] + ['readbackAlternative', 'readbackFromMs', 'readbackToMs',
                           'bandsBeforeOf54', 'bandsAfterOf54', 'changedPixels', 'samplePixels', 'rotation',
                           'readbackRoute', 'readbackWidth', 'readbackHeight'] +
              ['originalOnly' + field[0].upper() + field[1:] for field in fields]]
    match = [(matrix[0].index(k), pictures[0].index(k)) for k in ('sha256', 'route', 'width', 'height')]
    for timing, picture in zip(matrix[1:], pictures[1:]):
        if (timing[:2] != picture[:2] or any(timing[t] != picture[p] for t, p in match) or
                (timing[matrix[0].index('route')] != 'original') != picture[2]):
            raise ValueError(f'Different source or playback path for {timing[:2]}')
        original = originals[tuple(timing[:2])]
        result.append(timing + picture[2:-1] + [original[k] for k in fields])
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--controller-label',
                        help='Build controller-results.csv from labeled originals, adaptive and output runs')
    args = parser.parse_args()
    cases = manifest()
    if args.controller_label is not None:
        rows = controller_rows(cases, args.controller_label)
        DOCS.mkdir(exist_ok=True)
        with (DOCS / 'controller-results.csv').open('w', newline='') as output:
            csv.writer(output, lineterminator='\n').writerows(rows)
        print(f'Validated {2 * (len(rows) - 1)} playback results and {2 * (len(rows) - 1)} pictures')
        return
    video_codecs = sorted({c['codec'] for c in cases})
    audio_codecs = sorted({c['audio'] for c in cases if c['audio']})
    dimensions = {(c['width'], c['height']) for c in cases}
    extensions = sorted({c['file'].rsplit('.', 1)[-1] for c in cases})
    transfer = Counter(c['transfer'] for c in cases)
    runs = {target: results(target, cases) for target in TARGETS}
    for target in ADDITIONAL:
        if (BUILD / f'{target}-format_matrix.log').exists():
            runs[target] = results(target, cases)
    profiles = {key: single(BUILD / f'{key}-format_matrix.log', 'TARGET') for key in runs}
    if any(p.get('media3Pin') != media3_pin() for k, p in profiles.items() if k.startswith('android')):
        raise ValueError('Rerun Android playback after changing the Media3 dependency')
    labels = {
        k: f"iOS {p['runtime']}" if k.startswith('ios') else
        f"Android API {p['api']} ({p['pageBytes'] // 1024} KiB)"
        for k, p in profiles.items()
    }
    if len(set(labels.values())) != len(profiles):
        raise ValueError('Use distinct virtual OS and page-size configurations')
    adaptive, feed_csv = adaptive_feed(cases, profiles, labels)
    visible, screen_csv = texture_output(cases, profiles, labels)
    busy = BUILD / 'baselines/android-format_matrix-busy.log'
    prior = records(busy, [c['file'] for c in cases]) if busy.exists() else {}
    # These development logs predate verification of HDR transfer metadata.
    for case in cases:
        if case.get('transfer'):
            prior.pop(case['file'], None)
    summaries = []
    startup = []
    preserved = []
    prior_remux = BUILD / 'baselines/ios-before-remux/ios-format_matrix-compat.log'
    previous_encodes = ({item['id']: item for item in read_events(prior_remux, 'MATRIX')}
                        if prior_remux.exists() else {})
    delays = []
    gestures = []
    recovery = []
    resumed = []
    memory = []
    mixed = []
    interrupts = []
    web = []
    lifecycle = []
    pixels = []
    admissions = []
    for platform, (originals, alternatives, interactions) in runs.items():
        label = labels[platform]
        counts = Counter(r['outcome'] for r in originals.values())
        manual = sum(r['preparationMs'] > 0 for r in alternatives.values())
        remuxes = [r for r in alternatives.values() if r['remuxed']]
        for item in remuxes:
            previous = previous_encodes.get(item['id']) if platform == 'ios' else None
            source = next(c for c in cases if c['file'] == item['id'])
            if ((source['width'], source['height']) != (item['width'], item['height']) or
                    item['preparationMs'] or item['attempts'] < 2):
                raise ValueError(f"Unexpected repackaging evidence for {item['id']}")
            preserved.append([label, item['id'].removeprefix('bench-'),
                              f"{item['width']}×{item['height']}", item['decoder'],
                              item['frames'], item['firstMs'],
                              f"{previous['width']}×{previous['height']}" if previous else '—',
                              previous['firstMs'] if previous else '—'])
        summaries.append([label, counts['smooth'], counts['degraded'], counts['rejected'],
                          len(remuxes), len(alternatives) - manual - len(remuxes), manual])
        for name, source in [
                ('Original', (r for r in originals.values() if r['outcome'] == 'smooth')),
                ('MP4 repackaging', remuxes),
                ('Automatic re-encode', (r for r in alternatives.values()
                                         if not r['preparationMs'] and not r['remuxed'])),
                ('Explicit preparation', (r for r in alternatives.values() if r['preparationMs']))]:
            timings = sorted(r['preparationMs'] + r['firstMs'] for r in source)
            if timings:
                startup.append([label, name, len(timings), round(median(timings), 1),
                                timings[ceil(len(timings) * .95) - 1], timings[-1]])
        for name, event in [('Preloaded', 'PRELOADED'), ('Continuous', 'ENDURANCE'),
                            ('Rapid requests', 'FLING')]:
            data = interactions[event]
            delays.append([label, name, data['commits'], data['p50'], data['p95'], data.get('p99', '—'),
                           data['max'], data['peak'], data.get('retries', '—')])
        gestures.append([label, *[interactions[key]['firstMs'] for key in [
            'INITIAL', 'FORWARD', 'BACK', 'REVERSE_HOLD', 'SLOW_SKIP', 'RETRY', 'COPY', 'COPY_REUSE',
            'REMUX_REUSE']]])
        faults = BUILD / f'{platform}-recovery.log'
        recovered = single(faults, 'TIMEOUT_RECOVERED')
        partial = single(faults, 'MIDSTREAM_RECOVERED')
        if (partial['state'] != 'ended' or partial['attempts'] != 2 or
                abs(partial['savedMs'] - partial['resumedMs']) > 350):
            raise ValueError(f'Interrupted playback failed on {label}')
        resumed.append([label, partial['requests'], partial['retriedMs'], partial['savedMs'],
                        partial['resumedMs'], partial['position']])
        memory.append(memory_row(label, read_events(BUILD / f'{platform}-endurance.log', 'ENDURANCE')))
        admission = single(BUILD / f'{platform}-warm_pool.log', 'ADMISSION')
        admissions.append([label, admission['players'], len(admission['nearby']),
                           'Yes' if admission['spare'] else 'No', admission['decoder'] or '—'])
        stopped = single(faults, 'STOPPED_LIMIT')
        after = single(faults, 'AFTER_STOPPED')
        recovery.append([label, recovered['retryAfterMs'], recovered['firstMs'],
                         stopped['attempts'], stopped['error'], after['firstMs']])
        pager = BUILD / f'{platform}-mixed.log'
        swipes = single(pager, 'MIXED')
        steps = read_events(pager, 'MIXED_STEP')
        replaced = single(pager, 'SUPERSEDED')
        if (len(steps) != swipes['drags'] or swipes['drags'] != 2 * len(MIXED) or
                swipes['failedAsExpected'] != 2 or
                swipes['copies'] + swipes['originals'] != swipes['drags'] - 2 or
                replaced['starts'] != (len(MIXED) - 1) * 12 or replaced['wrong'] != 0):
            raise ValueError(f'Incomplete mixed-format paging run on {label}')
        mixed.append([label, swipes['drags'], swipes['originals'], swipes['copies'],
                      swipes['failedAsExpected'], swipes['originalP95'], swipes.get('copyMax', '—'),
                      swipes['peak'], sum(s['drops'] > 0 for s in steps),
                      max(s['drops'] for s in steps)])
        interrupts.append([label, replaced['starts'], replaced['landings'], replaced['wrong'],
                           replaced['p95'], replaced['peak'], swipes['flutterFrames'],
                           round(swipes.get('buildP95us', 0) / 1000, 2) or '—',
                           round(swipes.get('rasterP95us', 0) / 1000, 2) or '—'])
        samples = single(BUILD / f'{platform}-latency.log', 'LATENCY')
        if samples['delayMs'] != 300 or samples['pairs'] != 20 or samples['peak'] != 1:
            raise ValueError(f'Incomplete HTTP benchmark for {label}')
        web.append([label, samples['preparationP50'], samples['preparationP95'],
                    samples['readyP50'], samples['readyP95'], samples['coldP50'],
                    samples['coldP95'], samples['requestsAfterReady'], samples['coldRequests']])
        proof = single(BUILD / f'{platform}-pixels.log', 'PIXELS')
        pixels.append([label, proof['reversals'], *[', '.join(map(str, proof['samples'][name]))
                       for name in ('red', 'blue', 'black')], proof['blackMs'], proof['blackFrames']])
        external = BUILD / f'{platform}-lifecycle.log'
        if external.exists():
            visits = read_events(external, 'FOREGROUND')
            if (len(visits) != 2 or not all(r['released'] and 'paused' in r['events'] for r in visits) or
                    [r['state'] for r in visits] != ['playing', 'paused'] or
                    visits[1]['restoredPixel'][2] <= 180 or visits[1]['restoredPixel'][0] >= 65 or
                    single(external, 'TARGET') != profiles[platform]):
                raise ValueError(f'Incomplete OS transitions on {label}')
            after = single(external, 'AFTER_FOREGROUND')
            lifecycle.append([label, visits[0]['firstMs'], visits[0]['drops'], visits[1]['firstMs'],
                              visits[1]['position'], ', '.join(map(str, visits[1]['restoredPixel'])),
                              after['firstMs']])
    pressure_tests = ['### Adaptive player pool', '',
        'Each run first played the portrait clip and allowed up to 3.5 seconds for a spare '
        'frame after the next compressed clip became ready. Timing, memory and hardware '
        'availability can change the result. A spare frame requires a second player.', '',
        *table(['Platform', 'Players', 'Preloaded neighbors', 'Spare frame', 'Active decoder'],
               admissions), '',
        'The separate [iOS native tests](../example/ios/RunnerTests/RunnerTests.swift) can '
        'simulate sufficient hardware and memory availability to exercise two AVPlayers and '
        'verify standby removal when available memory falls.', '']
    for target in TARGETS:
        label = 'Android' if target == 'android' else 'iOS'
        dual = BUILD / f'{target}-warm_pool-dual.log'
        if dual.exists():
            dual_profile = single(dual, 'TARGET')
            if dual_profile['kind'] == 'Android emulator':
                if dual_profile.get('media3Pin') != media3_pin():
                    raise ValueError('Rerun the standby test after changing Media3')
                label += (f" with {dual_profile['cores']} CPUs, "
                          f"{dual_profile['memoryKiB'] / 1024**2:.2f} GiB usable RAM and "
                          f"{dual_profile['pageBytes'] // 1024} KiB pages")
            pool = single(dual, 'POOL')
            forward = single(dual, 'READY_FORWARD')
            drag = single(dual, 'DRAG_PIXELS')
            if (drag['players'] != 2 or drag['red'][0] <= 180 or drag['blue'][2] <= 180 or
                    max(drag['red'][1:] + drag['blue'][:2]) >= 65):
                raise ValueError('Missing outgoing or prepared frame during the drag')
            if pool['textures'] != 2 or pool['peak'] != 2 or pool['commits'] != 100:
                raise ValueError('Incomplete two-player run')
            if forward['textures'] != 2 or forward['commits'] != 30:
                raise ValueError('Incomplete forward-preparation run')
            pressure_tests += [
                f"### Prepared frames on {label}", '',
                f"{pool['commits']} immediate reversals between two already "
                f"decoded frames used {pool['textures']} textures and {pool['peak']} players. "
                f"Median {pool['p50']} ms, P95 {pool['p95']} ms, max {pool['max']} ms. "
                'Memory pressure then removed the standby.', '',
                f"During a separate drag the two visible textures measured RGB {drag['red']} on "
                f"the outgoing page and {drag['blue']} on the destination page. The destination "
                'texture was promoted on the same player when the drag settled.', '',
                f"A separate run with audio enabled waited for the next decoded frame before each "
                f"of {forward['commits']} forward handoffs. Preparation took {forward['readyMedian']} ms "
                f"at the median and {forward['readyP95']} ms at P95, measured from the previous selection. "
                f"Once ready, promotion took {forward['p50']} ms at the median, {forward['p95']} ms "
                f"at P95 and {forward['max']} ms at most. Swiping faster can outrun this preparation.", '']
    pressure_tests += preload_trials(profiles, labels)
    audio = [row for key in runs for row in audio_trials(key, labels[key], profiles[key])]
    if audio:
        pressure_tests += ['### Swipe latency with and without audio', '',
            'Each pair uses the same guest. Continuous covers 1,000 commits and Preloaded covers '
            '100. One run per pair also appears in the main table above. Each run had zero retries. '
            'Audio On uses a volume of 0.001. The landscape clip has no audio. Warm counts reused '
            'frames and Tracks counts audio selections at first-frame time. Android disables the '
            'audio track when muted. AVPlayer can keep a track selected while silencing output. '
            'A compressed preload can finish before a frame is decoded.', '',
            *table(['Platform', 'Test', 'Audio', 'Warm', 'Tracks', 'Median ms', 'P95 ms', 'P99 ms',
                    'Max ms', 'Peak players'], audio), '']
        prior_audio = BUILD / 'baselines/android-before-audio'
        prior_logs = [prior_audio / f'android-high-endurance{tail}.log' for tail in ['', '-preloaded']]
        if all(path.exists() for path in prior_logs):
            continuous = single(prior_logs[0], 'ENDURANCE_SUMMARY')
            preloaded = single(prior_logs[1], 'PRELOAD_SUMMARY')
            pressure_tests += [
                'An earlier 6 GiB Android emulator run with 4 KiB pages and audio enabled recorded '
                f"{continuous['p95']} ms P95 for continuous selections and "
                f"{preloaded['p95']} ms P95 after compressed preload. The configurations differ, "
                'so the measurements do not isolate the effect of page size.', '']
    if recovery:
        pressure_tests += ['### Failure injection', '',
            'The server withheld response headers until the controller retried. A separate file '
            'carried one second of video and eighteen seconds of audio. The player had to stop '
            'retrying the frozen picture and let a new clip start.', '',
            *table(['Platform', 'HTTP retry at ms', 'Recovered frame ms', 'Frozen attempts',
                    'Terminal reason', 'Next clip ms'], recovery), '',
            'A separate MP4 stream stopped delivering bytes at the halfway point. All range '
            'requests were subject to the same cutoff until the fresh attempt began. '
            'Playback had to resume within 350 ms of the last reported picture position and '
            'play through the end with audio selected.', '',
            *table(['Platform', 'Requests', 'Retry at ms', 'Saved ms', 'Resumed ms', 'End ms'],
                   resumed), '']
        previous_stall = BUILD / 'baselines/ios-before-stall-retry.log'
        if previous_stall.exists():
            prior_retry = single(previous_stall, 'MIDSTREAM_RECOVERED')
            pressure_tests += [
                'Before the early rebuffer check, the same iOS transfer reached the retry at '
                f"{prior_retry['retriedMs']} ms from selection. The revised player checks for "
                'four seconds of simultaneous buffer, position and frame inactivity after playback '
                'begins. Initial loading and the recovery attempt retain a longer timeout.', '']
    if lifecycle:
        pressure_tests += ['### Real home-screen transitions', '',
            'Each virtual OS backgrounded the test app twice. It had to clear both surfaces, restore '
            'moving playback on the first return, stay paused near 1,300 ms on the second, and play '
            'the next selection. The paused video starts red and turns blue after one second. '
            'The first restored picture must be blue. Return timings start at the Flutter resume event.', '',
            *table(['Platform', 'Resumed frame ms', 'Resumed drops', 'Paused frame ms',
                    'Paused position ms', 'Paused RGB', 'Next clip ms'], lifecycle), '']
    lines = [
        '# Playback results on virtual devices', '',
        *overview(feed_csv, screen_csv),
        f'{len(cases)} generated sources per platform. The [measurement file](playback-results.csv) '
        'includes original and fallback timings, geometry, frame counts, stalls, errors, decoder '
        'labels and source checksums. The playback and picture results use the same generated inputs.', '',
        f"The sample covers {len(dimensions)} display sizes, {len(video_codecs)} video codecs, "
        f"{len(audio_codecs)} audio codecs and {len(extensions)} file extensions. It includes "
        '144p through 8K, portrait, landscape, square, rotation, non-square pixels, variable '
        'frame rate, 15–120 fps, silent clips and 10-bit sources. Coverage is limited to the specific '
        'combinations listed below.', '',
        f"- Video codecs include {', '.join(video_codecs)}.",
        f"- Audio codecs include {', '.join(audio_codecs)}.",
        f"- File extensions include {', '.join(extensions)}.",
        f"- FFmpeg checked the first decoded picture of {transfer['smpte2084']} PQ and "
        f"{transfer['arib-std-b67']} HLG test patterns for 10-bit pixels, BT.2020 primaries "
        'and the declared transfer. They support playback checks only. HDR accuracy remains unverified.', '',
        *table(['Label', 'Virtual device', 'OS', 'CPUs', 'Guest RAM GiB', 'Page KiB'],
               [target_row(labels[t], p) for t, p in profiles.items()]), '',
        f"The Android runs use Media3 {media3_pin()}. Guest RAM comes from Android MemTotal "
        'after system reservations. The iOS simulator shares host resources.', '',
        *(['The API 37 emulator ran with its virtual ultra-wideband radio disabled for this launch. '
           'At first boot the radio service crashed every five seconds even before the app launched. '
           'The [test setup](../example/README.md#compare-other-os-versions) explains the workaround. '
           'The same crash checks apply to all three Android configurations.', '']
          if profiles.get('android-next', {}).get('api') == 37 and
          (BUILD / 'baselines/api37-first/system.log').exists() else []),
        *([f"The higher-memory {labels['android-high']} run enabled audio for its continuous and "
           'preloaded handoffs. The other configurations muted those two tests.', '']
          if 'android-high' in runs else []),
        '## Original playback and recovery', '',
        *table(['Platform', 'Smooth originals', 'Degraded originals', 'Rejected originals',
                'Smooth after remux', 'Smooth after automatic re-encode',
                'Smooth after explicit preparation'], summaries), '',
        'The three original columns total the fixture count. The last three columns retest clips that '
        'missed the target. The optional adapter can copy a supported video stream into MP4. '
        'If a re-encode is needed, the temporary MPEG-4/AAC file is limited to 854 pixels on '
        'the long edge at 30 fps. Re-encoding can change detail, cadence, color and audio. '
        'The 8K preparation tests explicitly raised the normal 4K input budget.', '',
        *original_coverage(cases, runs, labels),
        '### Startup cost for the smooth route', '',
        'First frame in milliseconds, including conversion where needed. The automatic path includes '
        'the original failure. Explicit preparation adds the separate conversion time to the time '
        'needed to open the copy. These clips vary in resolution, codec and preload availability.', '',
        *table(['Platform', 'Route', 'Clips', 'Median', 'P95', 'Max'], startup), '',
        *(['### Preserving the compressed video', '',
           'These inputs failed in their original containers. The adapter copied their video into '
           'MP4 and retained the original dimensions. AAC was copied and Opus was converted to AAC. '
           'Where available, the last columns show the earlier approach that re-encoded the video.', '',
           *table(['Platform', 'Source', 'Output', 'Decoder', 'Frames', 'First ms',
                   'Earlier output', 'Earlier first ms'], preserved), ''] if preserved else []),
        *adaptive,
        '## Feed interaction', '',
        'Times are milliseconds from committing a selection to the first matching native frame event. '
        'They exclude finger movement, page settling and physical display latency.', '',
        *table(['Platform', 'Test', 'Commits', 'Median', 'P95', 'P99', 'Max', 'Peak players', 'Retries'], delays), '',
        'Preloaded waits for the native neighbor-ready signal before each handoff. Continuous alternates '
        'forward and reverse through 31 feed IDs without waiting for preload. Both use three repeating '
        'landscape, portrait and square assets. Rapid requests groups 1,000 index changes into 20 '
        'committed targets. Each commit checks the expected picture dimensions.', '',
        'The continuous tests sampled app process resident memory every 50 selections. '
        'Early and late medians use the first and last five readings. The maximum is the '
        'highest of 20 samples. These debug builds include Flutter and the test host. Separate '
        'decoder services and some graphics allocations are outside the process.', '',
        *table(['Platform', 'Early MiB', 'Late MiB', 'Max MiB', 'Final MiB'], memory), '',
        *table(['Platform', 'Cold', 'Forward', 'Back', 'Reversed drag', 'Skip hanging request',
                'Recover 503', 'First encode', 'Reuse encode', 'Reuse remux'], gestures), '',
        'The last two columns measure swipe-back after a completed copy entered the native preload '
        'window. Both routes required a cache hit, one playback attempt and a moving picture.', '',
        'The feed suite also exercises paging, pause, seek, lifecycle notifications, memory pressure, '
        'multiple controllers, audio selection, a malformed file, audio-only input, byte ranges, '
        'transport-stream HLS, Android DASH and iOS HLS using the same fMP4 segments, HTTP 403 refresh, '
        'looping and conversion cancellation. A known-good clip must play after each matrix.', '',
        '### Delayed HTTP responses', '',
        'Each platform alternated 20 paired trials with a single player and audio enabled. A local '
        'HTTP server delayed every response header by 300 ms. Each URL was unique and served the same '
        'short MP4. Preparation measures the wait for neighbor readiness before selection. Cold jumps '
        'started without a prior request. Request counts cover selection through initial moving video. '
        'This isolates response latency and does not simulate bandwidth limits or a CDN.', '',
        *table(['Platform', 'Prep median ms', 'Prep P95 ms', 'Ready median ms', 'Ready P95 ms',
                'Cold median ms', 'Cold P95 ms', 'Ready requests', 'Cold requests'], web), '',
        '### Mixed-format scrolling', '',
        'Flutter drags forward and back across nine videos and a broken file with audio enabled. '
        'Cases include portrait and landscape 4K, rotated MP4, HEVC, VP9 WebM and 10-bit AV1. '
        'The broken file must fail cleanly on both passes. Each valid landing checks the display '
        'aspect, moving video and audio track selection when the fixture has audio. The last two '
        'columns count landings that reported dropped frames and the highest drop count observed '
        'on one landing. Fast startup can still be followed by dropped video frames.', '',
        *table(['Platform', 'Drags', 'Originals', 'Copies', 'Broken', 'Original P95 ms',
                'Worst copy ms', 'Peak players', 'With drops', 'Max drops'], mixed), '',
        'A second exercise deliberately commits selections faster than the decoder can settle. '
        'Each wave must land on the intended clip in one attempt. Wrong counts mismatched IDs '
        'or display geometry. Build and raster P95 come from Flutter frame timings during the '
        'drags in debug mode. These timings are separate from the native video frame counts.', '',
        *table(['Platform', 'Starts', 'Landings', 'Wrong', 'Landing P95 ms', 'Peak players',
                'Flutter frames', 'Build P95 ms', 'Raster P95 ms'], interrupts), '',
        '### Visible texture output', '',
        'The pixel test samples the center of the composited Flutter video after every switch '
        'between red and blue clips of identical size. A green placeholder differentiates missing '
        'video from a black frame. The intentional black clip must keep delivering frames for '
        'at least 5.8 seconds without a retry. The production player does no pixel readback.', '',
        *table(['Platform', 'Reversals', 'Red RGB', 'Blue RGB', 'Black RGB', 'Black ms',
                'Black frames'], pixels), '',
        *visible,
        *pressure_tests,
        '## Measurement limits', '',
        '- Flutter debug builds on virtual targets. No physical phone was used. The matrix uses '
        'single-player mode. The adaptive pool is measured separately.',
        '- Smooth requires playback to end with a visible frame, aspect ratio within 2%, audio '
        'track selection matching the fixture, at least '
        '90% of expected frames, zero observed post-start buffering events, and elapsed playback '
        'within ±15% of source duration plus 120 ms of tolerance. Originals must finish on the '
        'first attempt. Originals and remuxes must preserve display dimensions and stay within '
        'the source frame count. The minimum frame budget uses up to 60 fps for originals and '
        'remuxes and 30 fps for re-encodes. Constant-rate conversion can fill one final partial '
        'interval, for example 73 frames for the 2.433-second AVI container.',
        '- The matrix enables audio at a volume of 0.001. Track selection cannot prove audible '
        'output or lip sync. Android counts renderer output and iOS counts pixel buffers handed to the texture. '
        'Neither measures every physical refresh. Android reports renderer drops. iOS estimates '
        'drops from timestamp gaps and nominal frame rate, so variable frame cadence can produce '
        'gaps even when all source frames arrive. The 120 fps cases use the 60 fps budget. '
        'Startup cost is separate from playback. No HDR fidelity, sound quality, network CDN, '
        'battery, physical decoder concurrency or thermal claim follows from these measurements.',
        '', '### Crash regressions', '',
        'During development, the emulator software codec process crashed twice on 10-bit AV1. '
        'The player survived. The Android guard now screens high-bit-depth or unidentified AV1 on '
        'constrained and virtual devices and prevents unsafe software fallback.', '',
        'A separate Android abort in the optional adapter reproduced during metadata inspection '
        'when the FFprobe pixel limit was smaller than the input. It reproduced once in the feed '
        'and once in isolation. The adapter now checks reported dimensions before applying the '
        'pixel limit to conversion. Every feed suite in this report rejected twelve over-budget '
        'clips and then completed a valid conversion in the same app process.', '',
        'On the API 36 emulator with 16 KiB pages, an earlier muted preload test crashed the app '
        'in Media3 1.9.2. The playback thread ran a queued callback after its preload period '
        'was cleared (`PreloadMediaSource.java` line 539). The '
        '[1.11.2 source](https://dl.google.com/dl/android/maven2/androidx/media3/media3-exoplayer/1.11.2/media3-exoplayer-1.11.2-sources.jar) '
        'checks for the cleared period before accessing it. The Android timing tables use new '
        'runs after the upgrade. Earlier comparisons are labeled separately.', '',
        'The runner compares the Android crash buffer before and after each suite. The Android '
        'matrix, fallback and feed runs reported here had zero new crash signals. The earlier '
        'failures are excluded from timing distributions.', '',
    ]
    if prior:
        slow = [name for name, r in prior.items() if r['outcome'] == 'degraded']
        lines += ['### Repeatability', '',
                  'An earlier Android pass during heavy host load recorded ' + str(len(slow)) +
                  ' degraded originals (' + ', '.join(slow) + '). The CSV retains its outcomes, '
                  'including drops and observed stalls, separately from the full rerun below. '
                  'The four later HDR inputs have no comparable data in that earlier pass.', '']
    initial_ios = BUILD / 'baselines/ios-format_matrix.log'
    if initial_ios.exists():
        earlier = [r for r in read_events(initial_ios, 'MATRIX')
                   if r['id'] == 'bench-avc-4320.mp4' and r['outcome'] == 'degraded']
        if earlier:
            lines += [f"An earlier, shorter iOS matrix delivered {earlier[0]['frames']} of 72 "
                      "frames for 8K H.264. The host load and simulator decoder can affect results.", '']
    old = BUILD / 'baselines/ios-before-clock'
    if (old / 'ios-mixed.log').exists():
        early_drops = [v for v in read_events(old / 'ios-mixed.log', 'MIXED_STEP') if v['drops']]
        if early_drops:
            worst = max(early_drops, key=lambda r: r['drops'])
            lines += [f"An earlier iOS pager test reported {worst['drops']} early drops on "
                      f"{worst['id']} despite reaching a first frame in {worst['firstMs']} ms. "
                      'The mixed-format table shows the latest pass.', '']
    before = [old / ('ios-' + tag + '.log') for tag in
              ['format_matrix', 'repeat1-format_matrix-focused', 'repeat2-format_matrix-focused']]
    if all(path.exists() for path in before):
        times = [row['durationMs'] for path in before for row in read_events(path, 'MATRIX')
                 if row['id'] == 'bench-avc-4320.mp4']
        lines += ['Before the scheduled local AVC start, the three iOS 8K H.264 runs took '
                  + ' / '.join(map(str, times)) + ' ms after the first frame.', '']
    lines += cold_failures(labels)
    lines += cold_starts(profiles['ios'])
    lines += cold_pairs(profiles['ios'])
    if 'ios-next' in profiles:
        lines += cold_pairs(profiles['ios-next'], extra_os=True)
    lines += repeatability(cases, runs, profiles, labels)
    lines += large_budget(cases, profiles, labels)
    lines += ['## Every fixture', '',
              'Copy times include preparation plus startup. Remuxed and Encoded start after native rejection. '
              'Prepared means the test explicitly made a copy before selection. A dash means '
              'the original passed and required no copy.', '']
    for family in ('android', 'ios'):
        keys = [key for key in runs if key.startswith(family)]
        headers = ['Source', 'Codec', 'Display', 'fps']
        for key in keys:
            headers.extend([labels[key] + ' original', labels[key] + ' copy'])
        rows = []
        for case in cases:
            name = case['file']
            row = [name.removeprefix('bench-'), case['codec'], f"{case['width']}×{case['height']}", case['fps']]
            for key in keys:
                original, copies, _ = runs[key]
                row.extend([clip_cell(original[name]), clip_cell(copies.get(name))])
            rows.append(row)
        lines += ['### ' + ('Android' if family == 'android' else 'iOS'), '', *table(headers, rows), '']
    DOCS.mkdir(exist_ok=True)
    if feed_csv:
        with (DOCS / 'adaptive-playback.csv').open('w', newline='') as output:
            csv.writer(output).writerows(feed_csv)
    if screen_csv:
        with (DOCS / 'rendered-output.csv').open('w', newline='') as output:
            csv.writer(output).writerows(screen_csv)
    (DOCS / 'playback-results.md').write_text('\n'.join(lines) + '\n')
    groups = [key.replace('-', '_') + suffix for key in runs for suffix in ('_original', '_copy')]
    if prior:
        groups.append('android_busy')
    with (DOCS / 'playback-results.csv').open('w', newline='') as output:
        writer = csv.writer(output)
        writer.writerow(FIELDS + [f'{group}_{key}' for group in groups for key in METRICS])
        for case in cases:
            name = case['file']
            data = [name] + [case[k] for k in FIELDS[1:]]
            for platform, (originals, copies, _) in runs.items():
                for item in [originals[name], copies.get(name, {})]:
                    data.extend(item.get(k) for k in METRICS)
            if prior:
                data.extend(prior.get(name, {}).get(k) for k in METRICS)
            writer.writerow(data)
    print('\n'.join(lines[:9]))


if __name__ == '__main__':
    main()
