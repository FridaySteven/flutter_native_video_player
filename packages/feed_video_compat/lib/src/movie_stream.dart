part of '../feed_video_compat.dart';

// The worker owns the open descriptor, audio decoder and index. There is
// no socket, persistent output, FFmpeg session history or app-global cache.
void _serveMovie((SendPort, String, int, int, int, DateTime) args) async {
  final (reply, path, maxPixels, maxSeconds, size, modified) = args;
  final requests = ReceivePort();
  MatroskaMovie? movie;
  var cancelled = false;
  final reads = StreamController<dynamic>();
  requests.listen((message) {
    if (message == null) {
      cancelled = true;
      unawaited(reads.close());
    } else if (!cancelled) {
      reads.add(message);
    }
  });
  try {
    // Give cancellation a route back to this isolate before inspecting.
    reply.send(requests.sendPort);
    final file = File(path);
    movie = await MatroskaMovie.open(
      file,
      maxPixels: maxPixels,
      maxSeconds: maxSeconds,
      cancelled: () => cancelled,
    );
    if (_signature(file.statSync()) != (size, modified)) return;
    reply.send((
      movie.length,
      movie.decodedPackets,
      movie.soundBytes,
      movie.indexedBytes,
    ));
    await for (final event in reads.stream) {
      if (cancelled) return;
      final (id, offset, count) = event as (int, int, int);
      if (_signature(file.statSync()) != (size, modified)) return;
      final bytes = movie.read(offset, count);
      reply.send((
        id,
        TransferableTypedData.fromList([bytes]),
        movie.decodedPackets,
      ));
    }
  } finally {
    requests.close();
    movie?.close();
  }
}

/// Live counters refer to the selected movie only. The worker's packet
/// count excludes audio produced by separate FFmpeg windows.
class LocalMovieStream implements FeedMovieStream {
  LocalMovieStream._();
  late final _replies = ReceivePort();
  final _ready = Completer<bool>();
  final _pending = <int, Completer<Uint8List?>>{};
  SendPort? _requests;
  bool _closed = false;
  int _serial = 0;
  int _length = 0;
  int _soundBytes = 0;
  int _indexedBytes = 0;
  FeedMovieStream? _sound;
  int _decoded = 0;
  int _served = 0;
  @override
  int get length => _length;
  int get decodedAudioPackets => _decoded;
  int get bytesServed => _served;
  int get indexedBytes => _indexedBytes;
  bool get closed => _closed;

  Future<bool> _open(File file, FileStat stat, int pixels, int seconds) async {
    _replies.listen((message) {
      if (message is SendPort) {
        _requests = message;
        if (_closed) message.send(null);
      } else if (message is (int, int, int, int)) {
        if (_closed) return;
        _length = message.$1;
        _decoded = message.$2;
        _soundBytes = message.$3;
        _indexedBytes = message.$4;
        _ready.complete(true);
      } else if (message is (int, TransferableTypedData, int)) {
        final (id, payload, packets) = message;
        final request = _pending.remove(id);
        if (request != null) {
          _decoded = packets;
          final bytes = payload.materialize().asUint8List();
          _served += bytes.length;
          request.complete(bytes);
        }
      } else {
        // Exit or an uncaught worker failure. No reply may outlive its owner.
        close();
        _replies.close();
      }
    });
    final port = _replies.sendPort;
    try {
      await Isolate.spawn(
        _serveMovie,
        (port, file.path, pixels, seconds, stat.size, stat.modified),
        onExit: port,
        onError: port,
        debugName: 'Local movie',
      );
      return await _ready.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      );
    } catch (_) {
      _replies.close();
      return false;
    }
  }

  @override
  Future<Uint8List?> read(int offset, int count) {
    if (_closed ||
        _requests == null ||
        count <= 0 ||
        count > 262144 ||
        offset < 0 ||
        offset > length - count ||
        _pending.length >= 12) {
      return Future.value();
    }
    final start = length - _soundBytes;
    if (offset + count > start) return _readSound(offset, count, start);
    return _readIndex(offset, count);
  }

  Future<Uint8List?> _readSound(int offset, int count, int start) async {
    final wav = _sound;
    if (wav == null) return null;
    final result = Uint8List(count);
    final head = offset < start ? start - offset : 0;
    if (head > 0) {
      final bytes = await _readIndex(offset, head);
      if (bytes == null || _closed) return null;
      result.setRange(0, head, bytes);
    }
    final position = 44 + offset + head - start;
    // Audio and video may have slightly different end times. Zero-fill
    // only the pre-validated short gap at the end of the soundtrack.
    final n = (wav.length - position).clamp(0, count - head);
    if (n > 0) {
      final pcm = await wav.read(position, n);
      if (_closed || pcm == null || pcm.length != n) return null;
      result.setRange(head, head + n, pcm);
    }
    _served += count - head;
    return result;
  }

  Future<Uint8List?> _readIndex(int offset, int count) {
    final id = ++_serial;
    final result = _pending[id] = Completer<Uint8List?>();
    _requests!.send((id, offset, count));
    return result.future;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _sound?.close();
    _requests?.send(null);
    if (!_ready.isCompleted) _ready.complete(false);
    for (final read in _pending.values) {
      read.complete(null);
    }
    _pending.clear();
    // Keep listening until exit: cancellation can precede the handshake.
  }
}
