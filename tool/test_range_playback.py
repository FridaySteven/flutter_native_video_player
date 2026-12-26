"""Exercise one unsupported progressive clip over HTTP, then as a local file."""
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import secrets
import subprocess
import threading
import time
from urllib.parse import urlsplit

from fixture_identity import fingerprint
from test_local_movies import stage
from test_playback import EXAMPLE, capture, crash_signals, target_profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=['android', 'ios'])
    parser.add_argument('device')
    parser.add_argument('file', type=Path)
    parser.add_argument('--exercise', choices=['all', 'network', 'seek', 'local', 'guards'], default='all')
    parser.add_argument('--mib-per-second', type=float, default=6)
    parser.add_argument('--trace', action='store_true')
    args = parser.parse_args()
    if args.exercise == 'guards' and args.platform != 'android':
        parser.error('The cancellation and ignored-range cases require Android native rejection')
    path = args.file
    if (not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]+\.(mp4|mov|m4v)', path.name, re.I)
            or path.is_symlink() or not path.is_file() or not 0 < args.mib_per_second <= 100):
        parser.error('Supply a progressive movie with a simple filename and a positive rate')
    size = path.stat().st_size
    original = fingerprint(path)
    key = '/' + secrets.token_hex(16) + '/clip.mp4'
    print('FEED_TARGET', json.dumps(target_profile(args.platform, args.device)), flush=True)
    print('FEED_SOURCE', original, size, flush=True)
    android = args.platform == 'android'
    before = crash_signals(args.device) if android else set()
    counts = dict.fromkeys(['network', 'seek', 'ignore', 'cancel'], 0)
    requests = dict.fromkeys(counts, 0)
    delayed = threading.Event()
    lock = threading.Lock()

    class Origin(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        disable_nagle_algorithm = True

        def log_message(self, *_):
            pass

        def handle(self):
            try:
                super().handle()
            except (BrokenPipeError, ConnectionResetError):
                # AVPlayer can abandon a keep-alive connection between requests.
                self.close_connection = True

        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            url = urlsplit(self.path)
            if url.path != key:
                self.send_error(404)
                return
            name = {'seek=1': 'seek', 'cancel': 'cancel', 'ignore': 'ignore'}.get(url.query, 'network')
            raw = self.headers.get('Range')
            match = re.fullmatch(r'bytes=(\d+)-(\d*)', raw or '')
            if name == 'cancel' and raw == 'bytes=0-524287':
                delayed.set()
                time.sleep(3)
                self.close_connection = True
                return
            if name == 'ignore':
                match = raw = None
            start, end = 0, size - 1
            if match:
                start = int(match[1])
                end = min(int(match[2] or end), end)
            if start > end or (raw and not match):
                self.send_error(416)
                return
            self.send_response(206 if match else 200)
            self.send_header('Content-Type', 'video/mp4')
            if name != 'ignore':
                self.send_header('Accept-Ranges', 'bytes')
            self.send_header('ETag', f'"{original}"')
            if match:
                self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
            self.send_header('Content-Length', str(end - start + 1))
            self.end_headers()
            if self.command == 'HEAD':
                return
            with lock:
                requests[name] += 1
            try:
                with path.open('rb') as src:
                    src.seek(start)
                    since = time.monotonic()
                    sent = 0
                    while sent < end - start + 1:
                        block = src.read(min(65536, end - start + 1 - sent))
                        if not block:
                            break
                        self.wfile.write(block)
                        sent += len(block)
                        with lock:
                            counts[name] += len(block)
                        elapsed = time.monotonic() - since
                        wait = sent / (args.mib_per_second * 1024 * 1024) - elapsed
                        if wait > 0:
                            time.sleep(wait)
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
            finally:
                if args.trace:
                    print('FEED_HTTP', name, raw, sent, round(time.monotonic(), 3), flush=True)

    adb = ['adb', '-s', args.device, 'reverse']
    with ThreadingHTTPServer(('127.0.0.1', 0), Origin) as server:
        port = server.server_port
        if android:
            port = int(capture(*adb, 'tcp:0', f'tcp:{port}'))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            command = ['fvm', 'flutter', 'test', '--no-pub', '-d', args.device,
                       'integration_test/range_playback_test.dart', '--reporter', 'expanded',
                       f'--dart-define=RANGE_TEST=http://127.0.0.1:{port}{key}',
                       f'--dart-define=MOVIE={path.name}', f'--dart-define=EXERCISE={args.exercise}']
            first = {}
            complete = set()
            with subprocess.Popen(command, cwd=EXAMPLE, text=True, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT) as run:
                for line in run.stdout:
                    print(line.rstrip(), flush=True)
                    if line.startswith('FEED_STAGE '):
                        try:
                            stage(args.platform, args.device, json.loads(line.split(' ', 1)[1])['name'], [path])
                        except Exception:
                            run.terminate()
                            raise
                    if line.startswith(('FEED_RANGE_FIRST ', 'FEED_RANGE_RELEASE ')):
                        row = json.loads(line.split(' ', 1)[1])
                        name = row['id']
                        if line.startswith('FEED_RANGE_RELEASE '):
                            complete.add(name)
                        elif name in counts:
                            with lock:
                                first[name] = counts[name]
                            print('FEED_HTTP_FIRST', name, first[name], 'of', size, flush=True)
        finally:
            server.shutdown()
            if android:
                subprocess.run([*adb, '--remove', f'tcp:{port}'], check=True, timeout=15)
    # A stopped app or codec service can end the Flutter process before the
    # last result. Collect the integrity and crash evidence even on failure.
    if fingerprint(path) != original:
        raise RuntimeError('Source changed during playback')
    if android:
        signals = crash_signals(args.device) - before
        print('FEED_CRASH_CHECK', json.dumps({'newSignals': len(signals)}))
        if signals:
            raise RuntimeError('New Android crash signal')
    if run.returncode:
        raise SystemExit(run.returncode)
    expected = {'network', 'seek', 'local'} if args.exercise == 'all' else {args.exercise} - {'guards'}
    if complete != expected or any(not 0 < first.get(k, 0) < size for k in expected - {'local'}):
        raise RuntimeError('Incomplete test or the full input was transferred before startup')
    if android and args.exercise in ('all', 'guards'):
        if not delayed.is_set() or not 0 < counts['ignore'] < size:
            raise RuntimeError('Cancellation or refusal of an ignored range was not verified')
    print('FEED_HTTP_TOTAL', json.dumps({'bytes': counts, 'requests': requests}))


if __name__ == '__main__':
    main()
