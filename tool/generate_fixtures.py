"""Create synthetic test media locally. Existing originals are left alone."""
import argparse
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from fixture_identity import fingerprint

assets = Path(__file__).resolve().parent.parent / 'example' / 'assets'
assets.mkdir(parents=True, exist_ok=True)
fixtures = assets.parents[1] / 'build' / 'fixtures'
parser = argparse.ArgumentParser()
parser.add_argument('--matrix', action='store_true')
parser.add_argument('--ffmpeg', default='ffmpeg')
args = parser.parse_args()
matrix = []


def run(out, *cmd):
    tmp = out.with_name('.new-' + out.name)
    subprocess.run([args.ffmpeg, '-nostdin', '-hide_banner', '-loglevel', 'error',
                    '-y', *cmd, str(tmp)], check=True)
    os.replace(tmp, out)


codecs = {
    'h264': ['libx264', '-preset', 'ultrafast', '-crf', '26'],
    'hevc': ['libx265', '-tag:v', 'hvc1', '-preset', 'ultrafast', '-crf', '28',
             '-x265-params', 'pools=3:frame-threads=2:log-level=error'],
    'mpeg4': ['mpeg4', '-q:v', '5'],
    'mpeg2': ['mpeg2video', '-q:v', '5'],
    'vp8': ['libvpx', '-deadline', 'realtime', '-cpu-used', '8', '-b:v', '0', '-crf', '32'],
    'vp9': ['libvpx-vp9', '-deadline', 'realtime', '-cpu-used', '8', '-b:v', '0', '-crf', '32'],
    'av1': ['libaom-av1', '-cpu-used', '8', '-usage', 'realtime', '-crf', '38', '-row-mt', '1'],
    'prores': ['prores_ks', '-profile:v', '0'],
    'h263': ['h263'],
    'theora': ['libtheora', '-q:v', '5'],
    'wmv2': ['wmv2', '-b:v', '1200k'],
    'flv1': ['flv', '-b:v', '1200k'],
    'mjpeg': ['mjpeg', '-q:v', '6'],
    'ffv1': ['ffv1', '-level', '3'],
}


def clip(name, width, height, codec='h264', rate=30, container='mp4', hdr=False,
         seconds=2.4, silent=False, audio='aac', pixel_format='yuv420p', extra=(),
         faststart=True, average=None, display=None):
    out = (fixtures if name.startswith('bench-') else assets) / f'{name}.{container}'
    print(out.name, flush=True)
    if hdr:
        pixel_format = 'yuv420p10le'
        transfer = 'arib-std-b67' if hdr == 'hlg' else 'smpte2084'
    if not out.exists():
        video = f'testsrc2=size={width}x{height}:rate={rate}:duration={seconds}'
        cmd = ['-f', 'lavfi', '-i', video]
        if not silent:
            cmd += ['-f', 'lavfi', '-i', f'sine=frequency=330:duration={seconds}',
                    '-af', 'volume=0.025', '-c:a', audio]
        if hdr:
            # The automatic 8-to-10-bit format filter can clear transfer and
            # primaries. Set both on the converted frames before encoding.
            cmd += ['-vf', f'format={pixel_format},setparams=color_primaries=bt2020:'
                    f'color_trc={transfer}:colorspace=bt2020nc',
                    '-color_primaries', 'bt2020', '-color_trc', transfer, '-colorspace', 'bt2020nc']
        cmd += ['-c:v', *codecs[codec], '-pix_fmt', pixel_format, '-g', str(rate),
                '-threads', '3', *extra]
        if faststart and container in ('mp4', 'mov', '3gp', 'm4v'):
            cmd += ['-movflags', '+faststart']
        run(out, *cmd)
    if hdr:
        decoded = subprocess.run(
            [args.ffmpeg, '-nostdin', '-hide_banner', '-threads', '1', '-i', str(out),
             '-vf', 'showinfo', '-frames:v', '1', '-an', '-f', 'null', '-'],
            check=True, text=True, capture_output=True).stderr
        expected = f'color_space:bt2020nc color_primaries:bt2020 color_trc:{transfer}'
        if expected not in decoded or f'fmt:{pixel_format}' not in decoded:
            raise ValueError(f'Unexpected decoded HDR metadata in {out}. '
                             'Move the stale generated fixture aside and regenerate it.')
    if name.startswith('bench-'):
        width, height = display or (width, height)
        matrix.append(dict(file=out.name, codec=codec, width=width, height=height,
                           fps=average or rate, seconds=seconds, pixel=pixel_format,
                           audio=None if silent else audio, transfer=transfer if hdr else None))


clip('portrait', 270, 480, seconds=4)
clip('landscape', 640, 360, seconds=3, silent=True)
clip('square', 400, 400, seconds=3, extra=('-vf', 'hue=h=90'))
clip('legacy', 640, 360, 'theora', container='ogv', audio='libvorbis')
if not (assets / 'controls.mp4').exists():
    # Two distinct audio languages, overlapping subtitle choices and a
    # frame-accurate colour change at 1 second for stepping/preview checks.
    with TemporaryDirectory() as work:
        captions = []
        for language, word in [('eng', 'First'), ('spa', 'Segundo')]:
            path = Path(work) / f'{language}.srt'
            path.write_text(f'1\n00:00:00,100 --> 00:00:04,000\n{word}\n\n'
                            f'2\n00:00:05,000 --> 00:00:11,000\n{word} 2\n')
            captions += ['-i', str(path)]
        run(assets / 'controls.mp4',
            '-f', 'lavfi', '-i', 'color=c=red:s=320x180:r=10:d=1',
            '-f', 'lavfi', '-i', 'color=c=blue:s=320x180:r=10:d=11',
            '-f', 'lavfi', '-i', 'sine=frequency=330:duration=12',
            '-f', 'lavfi', '-i', 'sine=frequency=550:duration=12',
            *captions, '-filter_complex', '[0:v][1:v]concat=n=2:v=1:a=0[v]',
            '-map', '[v]', '-map', '2:a', '-map', '3:a', '-map', '4:s', '-map', '5:s',
            '-af', 'volume=0.025', '-c:a', 'aac', '-c:s', 'mov_text',
            '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=spa',
            '-metadata:s:s:0', 'language=eng', '-metadata:s:s:1', 'language=spa',
            '-disposition:s:0', '0', '-disposition:s:1', '0',
            '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '10', '-movflags', '+faststart')
if not (assets / 'controls-90.mp4').exists():
    run(assets / 'controls-90.mp4', '-i', str(assets / 'controls.mp4'), '-map', '0',
        '-vf', 'scale=160:90', '-c:v', 'libx264', '-g', '10', '-c:a', 'copy', '-c:s', 'copy',
        '-movflags', '+faststart')
if not (assets / 'controls-low.ts').exists():
    run(assets / 'controls-low.ts', '-i', str(assets / 'portrait.mp4'),
        '-vf', 'scale=144:256', '-c:v', 'libx264', '-g', '30', '-c:a', 'copy')
if not (assets / 'controls-long.mp4').exists():
    # Keep the Home/resume check away from a loop boundary, even when
    # foregrounding the simulator is slow. Reuse the existing quiet audio.
    run(assets / 'controls-long.mp4', '-stream_loop', '4',
        '-i', str(assets / 'controls-90.mp4'), '-map', '0:v:0', '-map', '0:a:0',
        '-c', 'copy', '-movflags', '+faststart')
for color in ['red', 'blue', 'black']:
    output = assets / f'check-{color}.mp4'
    if not output.exists():
        run(output, '-f', 'lavfi', '-i', f'color=c={color}:s=320x320:r=30:d=8',
            '-an', '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p',
            '-threads', '2', '-g', '30', '-movflags', '+faststart')
if not (assets / 'check-seek.mp4').exists():
    # A red opening and blue remainder distinguish the seek result from a
    # stale opening frame even when the player reports the correct time.
    run(assets / 'check-seek.mp4', '-f', 'lavfi', '-i', 'color=c=red:s=400x400:r=30:d=1',
        '-f', 'lavfi', '-i', 'color=c=blue:s=400x400:r=30:d=7',
        '-filter_complex', '[0:v][1:v]concat=n=2:v=1:a=0', '-an', '-c:v', 'libx264',
        '-preset', 'veryfast', '-pix_fmt', 'yuv420p', '-threads', '2', '-g', '30',
        '-movflags', '+faststart')
if not (assets / 'segment.ts').exists():
    run(assets / 'segment.ts', '-i', str(assets / 'portrait.mp4'), '-c', 'copy',
        '-bsf:v', 'h264_mp4toannexb')
if not (assets / 'audio.m4a').exists():
    run(assets / 'audio.m4a', '-i', str(assets / 'portrait.mp4'), '-vn', '-c:a', 'copy')
if not (assets / 'stopped-picture.mp4').exists():
    # Audio keeps advancing for 17 seconds after the last video frame.
    run(assets / 'stopped-picture.mp4',
        '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=30:duration=1',
        '-f', 'lavfi', '-i', 'sine=frequency=240:duration=18', '-af', 'volume=0.025',
        '-c:a', 'aac', '-c:v', *codecs['h264'], '-pix_fmt', 'yuv420p', '-movflags', '+faststart')

# The HLS and DASH manifests address exactly the same video bytes.
cmaf = ['cmaf.mpd', 'cmaf-init.mp4', 'cmaf-1.m4s', 'cmaf-2.m4s', 'cmaf-3.m4s', 'cmaf.m3u8']
if not all((assets / key).exists() for key in cmaf):
    with TemporaryDirectory(dir=assets) as work:
        folder = Path(work)
        subprocess.run([args.ffmpeg, '-nostdin', '-v', 'error', '-i', str(assets / 'landscape.mp4'),
                        '-map', '0:v:0', '-c', 'copy', '-f', 'dash', '-seg_duration', '1',
                        '-use_template', '1', '-use_timeline', '0', '-init_seg_name', 'cmaf-init.mp4',
                        '-media_seg_name', 'cmaf-$Number$.m4s', '-hls_playlist', '1',
                        str(folder / 'cmaf.mpd')], check=True)
        playlist = (folder / 'media_0.m3u8').read_text().splitlines()
        (folder / 'cmaf.m3u8').write_text('\n'.join(
            line for line in playlist if not line.startswith('#EXT-X-PROGRAM-DATE-TIME')) + '\n')
        for name in cmaf:
            os.replace(folder / name, assets / name)
if args.matrix:
    fixtures.mkdir(parents=True, exist_ok=True)
    for h, w in [(144, 256), (240, 426), (360, 640), (480, 854), (540, 960),
                 (720, 1280), (1080, 1920), (1440, 2560), (2160, 3840), (4320, 7680)]:
        clip(f'bench-avc-{h}', w, h)
    for h, w in [(720, 1280), (1080, 1920), (2160, 3840)]:
        clip(f'bench-avc-{h}-60', w, h, rate=60)
    for h, w in [(360, 640), (720, 1280), (1080, 1920), (1440, 2560), (2160, 3840), (4320, 7680)]:
        clip(f'bench-hevc-{h}', w, h, 'hevc')
    clip('bench-hevc-2160-60', 3840, 2160, 'hevc', rate=60)
    clip('bench-main10-pq-1080', 1080, 1920, 'hevc', hdr=True)
    clip('bench-main10-pq-2160', 3840, 2160, 'hevc', hdr=True)
    clip('bench-avc-portrait', 1080, 1920)
    clip('bench-120fps', 1280, 720, rate=120)
    clip('bench-avc-mov', 1280, 720, container='mov')
    clip('bench-avc-mkv', 1280, 720, container='mkv')
    clip('bench-avc-ts', 1280, 720, container='ts')
    clip('bench-h263', 352, 288, 'h263', container='3gp')
    clip('bench-mpeg4', 640, 480, 'mpeg4')
    clip('bench-mpeg4-avi', 640, 480, 'mpeg4', container='avi', audio='libmp3lame')
    clip('bench-mpeg2', 720, 480, 'mpeg2', container='ts')
    clip('bench-prores', 640, 360, 'prores', container='mov', pixel_format='yuv422p10le')
    clip('bench-theora', 640, 360, 'theora', container='ogv', audio='libvorbis')
    for codec in ['vp8', 'vp9', 'av1']:
        for h, w in [(360, 640), (720, 1280), (1080, 1920), (2160, 3840)]:
            clip(f'bench-{codec}-{h}', w, h, codec, container='webm', audio='libopus')
    clip('bench-av1-mp4', 1280, 720, 'av1')
    clip('bench-vp9-mp4', 1280, 720, 'vp9')
    run(fixtures / 'bench-rotated.mp4', '-display_rotation', '90',
        '-i', str(assets / 'landscape.mp4'), '-c', 'copy')
    matrix.append(dict(file='bench-rotated.mp4', codec='h264', width=360, height=640, fps=30,
                       seconds=3, pixel='yuv420p', audio=None))
    # Phone exports, uncommon pixel formats, cadence and legacy containers.
    clip('bench-vertical-720', 720, 1280, rate=60)
    clip('bench-vertical-2160', 2160, 3840, 'hevc', container='mov')
    clip('bench-square-1080', 1080, 1080, rate=25)
    clip('bench-ultrawide', 1920, 816, rate=24, seconds=2.5)
    clip('bench-portrait-odd', 361, 641, pixel_format='yuv444p',
         extra=('-vf', 'scale=361:641,setsar=1'))
    clip('bench-high10', 1280, 720, pixel_format='yuv420p10le')
    clip('bench-high422', 640, 360, pixel_format='yuv422p')
    clip('bench-hevc-hlg', 720, 1280, 'hevc', hdr='hlg', container='mov')
    clip('bench-hevc-1080-60', 1920, 1080, 'hevc', rate=60)
    clip('bench-10bit-vp9', 1280, 720, 'vp9', container='webm', audio='libopus',
         pixel_format='yuv420p10le')
    clip('bench-10bit-av1', 640, 360, 'av1', pixel_format='yuv420p10le')
    clip('bench-tail-index', 640, 360, faststart=False)
    clip('bench-fragmented', 640, 360, faststart=False, extra=('-movflags', '+frag_keyframe+empty_moov'))
    clip('bench-m4v', 640, 360, container='m4v')
    clip('bench-vfr', 640, 360, rate=60, average=45,
         extra=('-vf', "select='if(lt(t,1.2),not(mod(n,2)),1)'", '-fps_mode', 'vfr'))
    clip('bench-15fps', 320, 240, rate=15)
    clip('bench-avc-silent', 720, 1280, silent=True)
    clip('bench-avc-flv', 640, 360, container='flv')
    clip('bench-spark', 320, 240, 'flv1', container='flv', audio='libmp3lame')
    clip('bench-wmv', 640, 360, 'wmv2', container='wmv', audio='wmav2')
    clip('bench-mjpeg', 640, 360, 'mjpeg', container='avi', audio='pcm_s16le',
         pixel_format='yuvj420p')
    clip('bench-ffv1', 320, 240, 'ffv1', container='mkv', audio='flac')
    clip('bench-hevc-mkv', 640, 360, 'hevc', container='mkv', audio='libopus')
    clip('bench-avc-3gp', 640, 360, container='3gp')
    clip('bench-av1-webm-10bit', 640, 360, 'av1', pixel_format='yuv420p10le',
         container='webm', audio='libopus')
    clip('bench-vp9-pq', 640, 360, 'vp9', container='webm', audio='libopus', hdr=True)
    clip('bench-main10-sdr', 1920, 1080, 'hevc', pixel_format='yuv420p10le')
    clip('bench-avc-vertical-2160', 2160, 3840)
    clip('bench-hevc-120fps', 1280, 720, 'hevc', rate=120)
    clip('bench-avc-bframes', 1280, 720, extra=('-bf', '3', '-refs', '3'))
    clip('bench-anamorphic', 720, 480, extra=('-vf', 'setsar=8/9'), display=(640, 480))
    clip('bench-mpeg-ps', 720, 480, 'mpeg2', container='mpg', audio='mp2')
    for case in matrix:
        case.setdefault('transfer', None)
        case['audio'] = {'libopus': 'opus', 'libvorbis': 'vorbis', 'libmp3lame': 'mp3'}.get(
            case['audio'], case['audio'])
        case['sha256'] = fingerprint(fixtures / case['file'])
    (fixtures / 'bench-matrix.json').write_text(json.dumps(matrix, indent=2) + '\n')
    print(f'Generated {len(matrix)} cases')
