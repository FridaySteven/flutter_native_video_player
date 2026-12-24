import 'dart:async';
import 'dart:io';

import 'package:feed_video_compat/feed_video_compat.dart';
import 'package:flutter_test/flutter_test.dart';

// Redirect only the transport in the test zone. The downloader still sees
// and validates the original HTTPS origin. No request leaves loopback.
class _LoopbackClient extends Fake implements HttpClient {
  _LoopbackClient(this.real, this.local);
  final HttpClient real;
  final Uri local;
  bool closed = false;

  @override
  set connectionTimeout(Duration? value) => real.connectionTimeout = value;
  @override
  set autoUncompress(bool value) => real.autoUncompress = value;
  @override
  Future<HttpClientRequest> getUrl(Uri url) =>
      real.getUrl(local.resolve(url.path));
  @override
  void close({bool force = false}) {
    closed = true;
    real.close(force: force);
  }
}

void main() {
  group('bounded HTTPS download', () {
    late HttpServer server;
    late _LoopbackClient client;
    late Directory folder;
    late File output;
    late Completer<void> stop;
    late Completer<void> waiting;
    late Completer<void> release;
    late List<String> hits;
    final source = Uri.parse('https://media.test/');
    final download = httpsClipDownloader(allowedOrigins: {source});
    Future<void> get(String key, {int max = 8}) => HttpOverrides.runZoned(
      () => download(source.resolve(key), output, stop.future, max),
      createHttpClient: (_) => client,
    );

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      client = _LoopbackClient(
        HttpClient(),
        Uri.parse('http://127.0.0.1:${server.port}/'),
      );
      folder = await Directory.systemTemp.createTemp('feed-download-test-');
      output = File('${folder.path}/clip');
      stop = Completer();
      waiting = Completer();
      release = Completer();
      hits = [];
      server.listen((request) async {
        final key = request.uri.path;
        final response = request.response;
        hits.add(key);
        try {
          if (key == '/redirect') {
            response.statusCode = 302;
            response.headers.set(HttpHeaders.locationHeader, '/ok');
          } else if (key == '/pending') {
            waiting.complete();
            await release.future;
          } else {
            if (key == '/no-store') {
              response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
            }
            if (key == '/sized') response.contentLength = 9;
            response.add(key == '/ok' ? [1, 2, 3] : List.filled(9, 1));
          }
          await response.close();
        } on IOException {
          // The client intentionally aborts on size limits and cancellation.
        }
      });
    });
    tearDown(() async {
      if (!release.isCompleted) release.complete();
      client.close(force: true);
      await server.close(force: true);
      await folder.delete(recursive: true);
    });

    test('streams the original bytes to the assigned file', () async {
      await get('ok');
      expect(await output.readAsBytes(), [1, 2, 3]);
      expect(client.closed, isTrue);
    });

    test('rejects invalid sources before contacting the server', () async {
      for (final key in [
        'http://media.test/v',
        'https://other.test/v',
        'https://media.test:8443/v',
        'https://user@media.test/v',
        'playlist.m3u8',
        'stream.mpd',
      ]) {
        await expectLater(get(key), throwsA(isA<ArgumentError>()));
      }
      expect(hits, isEmpty);
      expect(output.existsSync(), isFalse);
    });

    for (final key in ['redirect', 'no-store', 'sized', 'chunked']) {
      test('stops at $key response', () async {
        await expectLater(get(key), throwsA(isA<HttpException>()));
        expect(hits, ['/$key']);
        expect(client.closed, isTrue);
        expect(!await output.exists() || await output.length() <= 8, isTrue);
      });
    }

    test('cancellation aborts the request before headers arrive', () async {
      final work = get('pending');
      await waiting.future;
      final stopped = expectLater(work, throwsA(isA<IOException>()));
      stop.complete();
      await stopped.timeout(const Duration(seconds: 3));
      expect(client.closed, isTrue);
      expect(output.existsSync(), isFalse);
    });
  });
}
