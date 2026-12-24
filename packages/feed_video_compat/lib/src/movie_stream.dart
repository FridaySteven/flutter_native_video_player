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
    reply.send((movie.length, movie.decodedPackets));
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

/// Live counters refer to the selected movie only. PCM is delivered as
/// native stereo at 48 kHz, in units of 32 ms per decoded AC-3 packet.
class LocalMovieStream implements FeedMovieStream {
  LocalMovieStream._();
  late final _replies = ReceivePort();
  final _ready = Completer<bool>();
  final _pending = <int, Completer<Uint8List?>>{};
  SendPort? _requests;
  bool _closed = false;
  int _serial = 0;
  int _length = 0;
  int _decoded = 0;
  int _served = 0;
  @override
  int get length => _length;
  int get decodedAudioPackets => _decoded;
  int get bytesServed => _served;
  bool get closed => _closed;

  Future<bool> _open(File file, FileStat stat, int pixels, int seconds) async {
    _replies.listen((message) {
      if (message is SendPort) {
        _requests = message;
        if (_closed) message.send(null);
      } else if (message is (int, int)) {
        if (_closed) return;
        _length = message.$1;
        _decoded = message.$2;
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
        offset + count > length ||
        _pending.length >= 12) {
      return Future.value();
    }
    final id = ++_serial;
    final result = _pending[id] = Completer<Uint8List?>();
    _requests!.send((id, offset, count));
    return result.future;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _requests?.send(null);
    if (!_ready.isCompleted) _ready.complete(false);
    for (final read in _pending.values) {
      read.complete(null);
    }
    _pending.clear();
    // Keep listening until exit: cancellation can precede the handshake.
  }
}
