import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_native_video_player/flutter_native_video_player.dart';

/// One remote progressive movie. Only Dart sees the origin URL. FFmpeg reads
/// short, seekable ranges from a private loopback endpoint owned by this job.
/// Reopening the demuxer for a seek reuses cached header and media pages.
final class MovieRanges {
  MovieRanges._(this._source, this._maxBytes)
    : _client = HttpClient()
        ..autoUncompress = false
        ..maxConnectionsPerHost = 2
        ..connectionTimeout = const Duration(seconds: 4);

  static const _page = 512 * 1024;
  static const _request = 128 * 1024;
  // Short forward seeks during MP4 startup can consume the first 10 MiB
  // again. Retain that span plus the index and room for in-flight requests.
  static const _capacity = 28;
  static const memory = (_capacity + 4) * _page;
  static final _content = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static final _local = RegExp(r'^bytes=(\d+)-(\d+)$');

  static Set<String> origins(Set<Uri> uris) {
    for (final uri in uris) {
      if (uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          !(uri.isScheme('https') ||
              uri.isScheme('http') && uri.host == '127.0.0.1') ||
          !const {'', '/'}.contains(uri.path) ||
          uri.hasQuery ||
          uri.hasFragment) {
        throw ArgumentError(
          'Expected HTTPS origins or the IPv4 loopback origin',
        );
      }
    }
    return Set.unmodifiable(uris.map((uri) => uri.origin));
  }

  static bool allowed(Uri source, Set<String> origins) =>
      (source.isScheme('https') || source.isScheme('http')) &&
      source.host.isNotEmpty &&
      source.userInfo.isEmpty &&
      !source.hasFragment &&
      origins.contains(source.origin) &&
      !RegExp(r'\.(m3u8|mpd)$', caseSensitive: false).hasMatch(source.path);

  static Future<MovieRanges> open(
    Uri source,
    Set<String> approved,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    if (!allowed(source, approved)) {
      throw const FeedPreparationException(FeedFailure.unsupported);
    }
    final input = MovieRanges._(source, maxBytes);
    unawaited(cancelled.then((_) => input.close()));
    try {
      final first = await input._get(0);
      // Never let a manifest, HTML error or arbitrary demuxer follow a URL.
      if (first.length < 16 || String.fromCharCodes(first, 4, 8) != 'ftyp') {
        throw const FeedPreparationException(FeedFailure.unsupported);
      }
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (input._closed) {
        await server.close(force: true);
        throw const FeedPreparationException(FeedFailure.network);
      }
      input._server = server;
      final random = Random.secure();
      final key = base64Url.encode(
        List.generate(24, (_) => random.nextInt(256)),
      );
      input.endpoint = Uri.http('127.0.0.1:${server.port}', '/$key.mp4');
      server.idleTimeout = const Duration(seconds: 5);
      server.listen(input._serve, onError: (Object _) => input.close());
      return input;
    } catch (_) {
      input.close();
      rethrow;
    }
  }

  final Uri _source;
  final int _maxBytes;
  final HttpClient _client;
  final _pages = <int, Uint8List>{};
  final _pending = <int, Future<Uint8List>>{};
  HttpServer? _server;
  late final Uri endpoint;
  String? _validator;
  int _length = 0;
  int get length => _length;
  int received = 0;
  bool _closed = false;
  bool get closed => _closed;
  FeedFailure? failure;
  int _budget = 0;
  int _ahead = 0;
  int _latest = -1;
  int _remainingPages = 1;

  /// A demuxer cannot scan an entire large input before the first picture.
  /// Reopening a window replenishes only that window's read allowance.
  List<String> arguments({int threads = 1, bool probe = false}) {
    _budget = (probe ? 4 : 16) * 1024 * 1024;
    _latest = -1;
    _ahead = probe
        ? 0
        : _ahead == 0
        ? 1
        : 4;
    // Include cache misses from scattered small reads in the transfer cap.
    _remainingPages = _budget ~/ _page + _ahead;
    return [
      '-protocol_whitelist',
      'http,tcp',
      '-f',
      'mov',
      '-enable_drefs',
      '0',
      '-use_absolute_path',
      '0',
      '-http_proxy',
      '',
      '-rw_timeout',
      '4000000',
      '-seekable',
      '1',
      '-request_size',
      '$_request',
      '-short_seek_size',
      '$_request',
      '-multiple_requests',
      '1',
      '-probesize',
      '524288',
      '-analyzeduration',
      '300000',
      '-threads',
      '$threads',
      '-i',
      endpoint.toString(),
    ];
  }

  Future<Uint8List> _fetch(int index) async {
    final start = index * _page;
    final limit = start + _page - 1;
    final request = await _client.getUrl(_source);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$limit');
    if (_validator != null) {
      request.headers.set(HttpHeaders.ifRangeHeader, _validator!);
    }
    final response = await request.close();
    if (response.statusCode == 401 ||
        response.statusCode == 403 ||
        response.statusCode == 410) {
      throw const FeedPreparationException(FeedFailure.expired);
    }
    final headers = response.headers;
    final match = _content.firstMatch(
      headers.value(HttpHeaders.contentRangeHeader) ?? '',
    );
    final encoding = headers.value(HttpHeaders.contentEncodingHeader);
    if (response.statusCode != HttpStatus.partialContent ||
        match == null ||
        (encoding != null && encoding.toLowerCase() != 'identity') ||
        (headers[HttpHeaders.cacheControlHeader]
                ?.join(',')
                .toLowerCase()
                .contains('no-store') ??
            false)) {
      // In particular, never consume a 200 response to a range request.
      throw const FeedPreparationException(FeedFailure.network);
    }
    final total = int.parse(match[3]!);
    final end = min(limit, total - 1);
    final size = end - start + 1;
    if (total > _maxBytes) {
      throw const FeedPreparationException(FeedFailure.unsupported);
    }
    if (size <= 0 ||
        int.parse(match[1]!) != start ||
        int.parse(match[2]!) != end ||
        (response.contentLength >= 0 && response.contentLength != size)) {
      throw const FeedPreparationException(FeedFailure.network);
    }
    final tag = headers.value(HttpHeaders.etagHeader);
    final validator = tag != null && tag.startsWith('"')
        ? tag
        : headers.value(HttpHeaders.lastModifiedHeader);
    if (_length == 0) {
      _length = total;
      _validator = validator;
    } else if (_length != total || _validator != validator) {
      throw const FeedPreparationException(FeedFailure.network);
    }
    final data = Uint8List(size);
    var pos = 0;
    await for (final chunk in response) {
      if (_closed || chunk.length > size - pos) {
        throw const HttpException('Invalid range');
      }
      data.setRange(pos, pos + chunk.length, chunk);
      pos += chunk.length;
      received += chunk.length;
    }
    if (pos != size || _closed) throw const HttpException('Incomplete range');
    return data;
  }

  Future<Uint8List> _get(int index) {
    if (_closed) return Future.error(const HttpException('Closed'));
    final cached = _pages.remove(index);
    if (cached != null) return Future.value(_pages[index] = cached);
    return _pending.putIfAbsent(index, () async {
      try {
        if (_remainingPages-- <= 0) {
          throw const FeedPreparationException(FeedFailure.unsupported);
        }
        final bytes = await _fetch(index).timeout(const Duration(seconds: 5));
        if (_closed) throw const HttpException('Closed');
        if (_pages.length >= _capacity) {
          // Repeated seeks need both the identifying box at zero and the
          // index, which is commonly at the very end of a phone recording.
          final last = (_length - 1) ~/ _page;
          _pages.remove(_pages.keys.firstWhere((i) => i != 0 && i != last));
        }
        return _pages[index] = bytes;
      } catch (e) {
        failure ??= e is FeedPreparationException
            ? e.reason
            : FeedFailure.network;
        close();
        throw FeedPreparationException(failure!);
      } finally {
        _pending.remove(index);
      }
    });
  }

  // At startup fetch only one extra page. Later overlap up to 2 MiB with
  // conversion, one request at a time. A seek changes the target and a
  // paused reader cannot initiate another chain of speculative requests.
  Future<void> _readAhead(int index) async {
    for (var next = index + 1; next <= index + _ahead; next++) {
      if (_closed ||
          _latest != index ||
          _pending.isNotEmpty ||
          _remainingPages <= 0 ||
          next * _page >= _length) {
        return;
      }
      if (!_pages.containsKey(next)) await _get(next);
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    try {
      final fields = request.headers[HttpHeaders.rangeHeader];
      final match = fields?.length == 1
          ? _local.firstMatch(fields!.single)
          : null;
      if (_closed ||
          request.method != 'GET' ||
          request.uri.toString() != endpoint.path ||
          request.headers.host != '127.0.0.1' ||
          request.headers.port != endpoint.port ||
          match == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final start = int.tryParse(match[1]!) ?? -1;
      final end = min(int.tryParse(match[2]!) ?? -1, _length - 1);
      final count = end - start + 1;
      if (start < 0 ||
          count < 1 ||
          count > _request ||
          count > _budget ||
          _pending.length >= 4) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return;
      }
      _budget -= count;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$_length',
      );
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.contentType = ContentType('video', 'mp4');
      response.contentLength = count;
      var pos = start;
      while (pos <= end) {
        final index = pos ~/ _page;
        final data = await _get(index);
        if (_closed) return;
        if (_ahead > 0 && index > 0) {
          _latest = index;
          _readAhead(index).ignore();
        }
        final offset = pos % _page;
        final n = min(data.length - offset, end - pos + 1);
        response.add(Uint8List.sublistView(data, offset, offset + n));
        pos += n;
      }
    } on Exception {
      // A seek can close the local connection as a page arrives.
    } finally {
      try {
        await response.close();
      } on Exception {
        // Already closed by the reader or cancellation.
      }
    }
  }

  void trim() {
    _ahead = 0;
    _pages.clear();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
    unawaited(_server?.close(force: true));
    _pages.clear();
  }
}
