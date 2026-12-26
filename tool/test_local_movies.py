"""Exercise local movies without adding inputs to the app bundle or media library."""
import argparse
import base64
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
from tempfile import TemporaryDirectory

from fixture_identity import fingerprint
from test_playback import EXAMPLE, FIXTURES, capture, crash_signals, target_profile


def compare_picture(ffmpeg, path, sample):
    """Allow a short timestamp tolerance for differing player presentation clocks."""
    rgb = base64.b64decode(sample['rgb'], validate=True)
    if len(rgb) != 16 * 12 * 3:
        raise ValueError('Invalid frame sample')
    at = max(sample['at'] / 1000 - .4, 0)
    # Input seeking in MPEG-TS can reset nonzero transport timestamps
    # differently across FFmpeg releases. Use the continuous reference.
    transport = path.suffix.lower() in {'.ts', '.mts', '.m2ts', '.m2t'}
    lead = 0 if transport else max(at - 3, 0)
    data = subprocess.check_output([
        ffmpeg, '-nostdin', '-v', 'error', '-threads', '2', '-protocol_whitelist', 'file',
        *(['-ss', str(lead)] if lead else []), '-i', str(path), '-ss', str(at - lead),
        # Match Flutter's full-frame stretch and average in RGB. Scaling YUV 4:2:0
        # straight to 16x12 leaves only an 8x6 grid of chroma samples.
        '-vf', 'fps=20,scale=320:240:flags=area,format=rgb24,scale=16:12:flags=area,format=rgb24',
        '-frames:v', '17',
        '-an', '-sn', '-f', 'rawvideo', 'pipe:1',
    ], timeout=60)
    if len(data) < len(rgb) or len(data) % len(rgb):
        raise RuntimeError(f'Could not decode reference for {path.name}')
    errors = []
    for start in range(0, len(data), len(rgb)):
        differences = [actual - expected for actual, expected in zip(rgb, data[start:start + len(rgb)])]
        brightness = chroma = 0
        for i in range(0, len(differences), 3):
            r, g, b = differences[i:i + 3]
            brightness += abs(.299 * r + .587 * g + .114 * b)
            chroma += (abs(r - g) + abs(b - g)) / 2
        errors.append((brightness / 192, chroma / 192))
    light, colour = min(errors, key=sum)
    print('FEED_COMPARISON', json.dumps({
        'id': path.name, 'stage': sample['stage'], 'at': sample['at'],
        'luma': round(light, 2), 'chroma': round(colour, 2),
    }), flush=True)
    return light <= 15 and colour <= 12


def edges(folder, ffmpeg):
    # Put visible poison pixels OUTSIDE the SPS display rectangle. Ordinary
    # encoders often extend the last visible pixel into the padding instead.
    for codec, width, height, dx, dy, leading in [
        ('h264', 720, 1104, 2, 4, False),
        ('h264', 720, 1104, 14, 8, False),
        ('hevc', 720, 1104, 10, 4, False),
        ('h264', 3840, 2160, 22, 10, False),
        ('h264', 720, 1104, 10, 4, True),
        ('hevc', 720, 1104, 10, 4, True),
    ]:
        suffix = '-offset' if leading else ''
        target = folder / f'edge-{codec}-{width-dx}x{height-dy}{suffix}.mp4'
        x, y = (0, 0) if leading else (width - dx, height - dy)
        crop = f'crop_left={dx}:crop_top={dy}' if leading else f'crop_right={dx}:crop_bottom={dy}'
        border = 100 if width > 1920 else 24
        # A decoder that cuts off the opposite side can hide the padding
        # while also losing actual content. Mark its last few columns/rows.
        markers = (',drawbox=x=712:y=240:w=8:h=80:c=red:t=fill,'
                   'drawbox=x=150:y=1096:w=72:h=8:c=red:t=fill' if leading else '')
        options = (['-c:v', 'libx264'] if codec == 'h264' else
                   ['-c:v', 'libx265', '-tag:v', 'hvc1', '-x265-params', 'log-level=error:pools=2'])
        subprocess.run([
            ffmpeg, '-nostdin', '-loglevel', 'error', '-f', 'lavfi', '-i',
            f'color=white:s={width}x{height}:d=3:r=24,'
            f'drawbox=x={border}:y={border}:w={width - 2 * border}:h={height - 2 * border}:c=blue:t=fill,'
            f'drawbox=x={x}:y=0:w={dx}:h={height}:c=lime:t=fill,'
            f'drawbox=x=0:y={y}:w={width}:h={dy}:c=black:t=fill{markers}',
            *options, '-threads', '3', '-preset', 'ultrafast', '-g', '12',
            '-bsf:v', f'{codec}_metadata={crop}', str(target)
        ], check=True)
        yield target
        if leading or dx == 14:
            declared = target.with_name(target.stem + '-declared.mp4')
            subprocess.run([
                ffmpeg, '-nostdin', '-loglevel', 'error', '-i', str(target),
                '-map', '0:v:0', '-c', 'copy', '-movflags', '+faststart', str(declared)
            ], check=True)
            yield declared
        if dx == 14:
            original = target.read_bytes()
            entry = original.index(b'avc1', original.index(b'stsd')) - 4
            for axis, offset, visible in [('width', 32, width - dx), ('height', 34, height - dy)]:
                data = bytearray(original)
                struct.pack_into('>H', data, entry + offset, visible)
                partial = target.with_name(f'{target.stem}-{axis}.mp4')
                partial.write_bytes(data)
                yield partial
            # Change the generated track matrix without remuxing the file.
            # Remuxing would replace the intentionally padded dimensions.
            data = bytearray(original)
            tkhd = data.index(b'tkhd') - 4
            if data[tkhd + 8] != 0:
                raise ValueError('Expected a version-zero track')
            struct.pack_into('>9i', data, tkhd + 48, 0, 65536, 0, -65536, 0, 0, height * 65536, 0, 1 << 30)
            rotated = folder / f'edge-{codec}-{height-dy}x{width-dx}-rotated.mp4'
            rotated.write_bytes(data)
            yield rotated


def labels(folder):
    """Alter only the test copies, leaving the real codec configuration boxes intact."""
    original = (EXAMPLE / 'assets' / 'portrait.mp4').read_bytes()
    for name, replacements in [
        ('wrong-audio.mp4', [(b'mp4a', b'badA')]),
        ('wrong-picture.mp4', [(b'avc1', b'mp4v')]),
        ('wrong-both.mp4', [(b'avc1', b'badV'), (b'mp4a', b'badA')]),
        ('wrong-extension.avi', []),
    ]:
        data = bytearray(original)
        for old, new in replacements:
            offset = data.index(old, data.index(b'stsd'))
            data[offset:offset + 4] = new
        target = folder / name
        target.write_bytes(data)
        yield target


def soundtracks(folder, ffmpeg):
    """Preserve the picture from the generated matrix and change only the audio."""
    renamed = folder / 'mkv-wrong-extension.mp4'
    shutil.copyfile(FIXTURES / 'bench-hevc-mkv.mkv', renamed)
    yield renamed
    for name, source, seconds, codec, rate, channels in [
        ('4k60-ac3.mp4', 'avc-2160-60', 12, 'ac3', '448k', 6),
        ('4k-eac3.mkv', 'hevc-2160', 24, 'eac3', '448k', 6),
        ('720-dts.mkv', 'avc-720', 2.4, 'dca', '768k', 2),
        ('720-dts.mp4', 'avc-720', 12, 'dca', '768k', 2),
        ('720-mp3.mp4', 'avc-720', 12, 'libmp3lame', '128k', 2),
    ]:
        target = folder / name
        subprocess.run([
            ffmpeg, '-nostdin', '-v', 'error', '-stream_loop', '10',
            '-i', str(FIXTURES / f'bench-{source}.mp4'), '-t', str(seconds),
            '-map', '0:v:0', '-map', '0:a:0', '-c:v', 'copy', '-c:a', codec,
            '-strict', '-2', '-ar', '48000', '-ac', str(channels), '-b:a', rate, str(target)
        ], check=True)
        yield target


def stage(platform, device, name, files):
    if not re.fullmatch(r'player-lab-[a-zA-Z0-9]+', name):
        raise ValueError('Invalid test directory')
    if platform == 'android':
        command = ['adb', '-s', device, 'shell', '-T', 'run-as',
                   'dev.nativevideo.flutter_native_video_player_example']
        directory = capture(*command, 'find', '.', '-name', name)
        if directory not in {f'./cache/{name}', f'./code_cache/{name}'}:
            raise ValueError('Missing staging directory')
        for path in files:
            dest = directory + '/' + path.name
            with path.open('rb') as source:
                subprocess.run([*command, 'dd', 'of=' + dest, 'bs=65536'], stdin=source,
                               check=True, capture_output=True, timeout=120)
            if capture(*command, 'sha256sum', dest).split()[0] != fingerprint(path):
                raise ValueError('Incomplete transfer')
        subprocess.run([*command, 'touch', f'{directory}/ready'], check=True)
    else:
        root = Path(capture('xcrun', 'simctl', 'get_app_container', device,
                            'dev.nativevideo.flutterNativeVideoPlayerExample', 'data'))
        folder = root / 'tmp' / name
        for path in files:
            with path.open('rb') as source, (folder / path.name).open('xb') as out:
                shutil.copyfileobj(source, out)
        (folder / 'ready').touch(exist_ok=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=['android', 'ios'])
    parser.add_argument('device')
    parser.add_argument('files', nargs='*', type=Path)
    parser.add_argument('--fps', type=int, default=0, help='Check at least 90 percent of this frame rate at natural end')
    parser.add_argument('--seek-ms', type=int, help='Seek to this position instead of 62 percent of the file')
    parser.add_argument('--edges', action='store_true')
    parser.add_argument('--labels', action='store_true')
    parser.add_argument('--soundtracks', action='store_true')
    parser.add_argument('--ffmpeg', default='ffmpeg')
    parser.add_argument('--originals', action='store_true')
    parser.add_argument('--no-copies', action='store_true')
    parser.add_argument('--compare', action='store_true', help='Compare paused pictures with host FFmpeg for valid SDR inputs')
    parser.add_argument('--require-audio', action='store_true')
    parser.add_argument('--play-through', action='store_true', help='Check natural end instead of seeking')
    parser.add_argument('--timeline', action='store_true', help='Include per-second clock and buffer samples')
    parser.add_argument('--no-software', action='store_true', help='Disallow changes to compressed video')
    parser.add_argument('--expect-rejected', action='store_true',
                        help='Require typed failure, no picture or cached copy, then a playable next item')
    parser.add_argument('--allow-8k', action='store_true', help='Raise the pixel budget for a lab run only')
    args = parser.parse_intermixed_args()
    if args.play_through and args.compare:
        parser.error('--compare needs seek mode')
    if args.timeline and not args.play_through:
        parser.error('--timeline requires --play-through')
    if args.seek_ms is not None and (args.seek_ms < 0 or args.play_through or args.expect_rejected):
        parser.error('--seek-ms needs a non-negative time and a playable seek test')
    if args.expect_rejected and (args.play_through or args.compare or args.require_audio
                                 or args.edges or args.labels or args.soundtracks):
        parser.error('--expect-rejected needs separate, explicitly listed negative cases')
    if not 0 <= args.fps <= 240 or (args.fps and not args.play_through):
        parser.error('--fps requires --play-through and a rate of at most 240')
    print('FEED_TARGET', json.dumps(target_profile(args.platform, args.device)), flush=True)
    android = args.platform == 'android'
    before = crash_signals(args.device) if android else set()
    with TemporaryDirectory() as generated:
        files = args.files
        if args.edges:
            files.extend(edges(Path(generated), args.ffmpeg))
        if args.labels:
            files.extend(labels(Path(generated)))
        if args.soundtracks:
            files.extend(soundtracks(Path(generated), args.ffmpeg))
        if not files or len({path.name for path in files}) != len(files):
            parser.error('Provide unique test filenames or generated cases')
        for path in files:
            if (path.name == 'ready' or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]+', path.name)
                    or path.is_symlink() or not path.is_file()):
                parser.error(f'Invalid sample {path}')
            print('FEED_SOURCE', path.name, fingerprint(path), flush=True)
        command = ['fvm', 'flutter', 'test', '--no-pub', '-d', args.device,
                   'integration_test/local_movies_test.dart', '--reporter', 'expanded',
                   f'--dart-define=FPS={args.fps}',
                   '--dart-define=MOVIES=' + ','.join(path.name for path in files)]
        if args.seek_ms is not None:
            command.append(f'--dart-define=SEEK_MS={args.seek_ms}')
        for key in ['originals', 'no_copies', 'require_audio', 'play_through', 'no_software',
                    'compare', 'allow_8k', 'expect_rejected', 'timeline']:
            if getattr(args, key):
                command.append(f'--dart-define={key.upper()}=true')
        pictures = {}
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, cwd=EXAMPLE) as proc:
            for line in proc.stdout:
                if line.startswith('FEED_SAMPLE '):
                    sample = json.loads(line.split(' ', 1)[1])
                    pictures[sample['id'], sample['stage']] = sample
                    continue
                print(line.rstrip(), flush=True)
                if line.startswith('FEED_STAGE '):
                    try:
                        stage(args.platform, args.device, json.loads(line.split(' ', 1)[1])['name'], files)
                    except Exception:
                        proc.terminate()
                        raise
        if android:
            signals = crash_signals(args.device) - before
            print('FEED_CRASH_CHECK', json.dumps({'newSignals': len(signals)}))
            if signals:
                raise RuntimeError('New Android crash signal')
        if args.compare and proc.returncode == 0:
            failed = [(path.name, phase) for path in files for phase in ('start', 'seek')
                      if (path.name, phase) not in pictures or
                      not compare_picture(args.ffmpeg, path, pictures[path.name, phase])]
            if failed:
                raise RuntimeError(f'Picture mismatch: {failed}')
        raise SystemExit(proc.returncode)


if __name__ == '__main__':
    main()
