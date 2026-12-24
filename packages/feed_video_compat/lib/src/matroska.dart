import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'ac3.dart';

part 'movie_header.dart';

void _require(bool condition) {
  if (!condition) throw const FormatException('Not an indexed HEVC movie');
}

/// Read bounded pages, skipping packet bodies during indexing. Never map a
/// user file into memory: truncation during playback must be recoverable.
class _Input {
  _Input(this.file) : length = file.lengthSync();
  final RandomAccessFile file;
  final int length;
  final _page = Uint8List(512 * 1024);
  int _start = -1, _end = -1;
  int pos = 0;
  int byte() {
    if (pos < _start || pos >= _end) {
      _start = pos;
      file.setPositionSync(pos);
      _end = pos + file.readIntoSync(_page);
      _require(_end > pos);
    }
    return _page[pos++ - _start];
  }

  int number(int size) {
    _require(size > 0 && size <= 8);
    var value = 0;
    for (var i = 0; i < size; i++) {
      value = value << 8 | byte();
    }
    return value;
  }

  int vint({bool id = false}) {
    final first = byte();
    final extra = 8 - first.bitLength;
    _require(extra < (id ? 4 : 8));
    var value = id ? first : first ^ (128 >> extra);
    for (var i = 0; i < extra; i++) {
      value = value << 8 | byte();
    }
    return value;
  }

  Uint8List bytes(int at, int size) {
    _require(size >= 0 && at >= 0 && at + size <= length);
    if (at >= _start && at + size <= _end) {
      return Uint8List.sublistView(_page, at - _start, at + size - _start);
    }
    // During playback neighbouring audio packets and pictures usually
    // share a page. Avoid one platform file seek per packet.
    file.setPositionSync(at);
    if (size > _page.length) {
      final bytes = file.readSync(size);
      _require(bytes.length == size);
      return bytes;
    }
    _start = at;
    _end = at + file.readIntoSync(_page, 0, max(size, 128 * 1024));
    _require(at + size <= _end);
    return Uint8List.sublistView(_page, 0, size);
  }

  int elements = 0;
  void children(int end, void Function(int id, int stop) visit) {
    while (pos < end) {
      final id = vint(id: true);
      final size = vint();
      final next = pos + size;
      _require(next <= end && ++elements <= 300000);
      visit(id, next);
      _require(pos <= next);
      pos = next;
    }
  }
}

class _Chunk {
  _Chunk(
    this.offset,
    this.at,
    this.size, {
    this.frames = 0,
    this.packetSize = 0,
  });
  final int offset, at, size, frames, packetSize;
}

typedef _Cue = ({int start, int end, Uint8List text});

class _Text {
  _Text(this.language);
  final String language;
  final cues = <_Cue>[];
}

/// A narrow, validated fast path. Keep the general FFmpegKit recovery path
/// for other time bases, lacing, track layouts and codec configurations.
class MatroskaMovie {
  MatroskaMovie._(this._input);
  final _Input _input;
  final _video = <_Chunk>[];
  final _audio = <_Chunk>[];
  final _chunks = <_Chunk>[];
  final _pts = <int>[];
  final _sync = <int>[];
  final _text = <int, _Text>{};
  int _mediaSize = 0,
      _packets = 0,
      _width = 0,
      _height = 0,
      _fps = 0,
      _lead = 0;
  int _videoId = 0, _audioId = 0, _textSize = 0;
  String _audioLanguage = 'eng';
  late Uint8List _configuration;
  late Uint8List _header;
  int get length => _header.length + _mediaSize;
  int get pictures => _video.length;
  int get subtitles => _text.length;
  int decodedPackets = 0;
  Ac3Decoder? _decoder;

  static Future<MatroskaMovie> open(
    File file, {
    required int maxPixels,
    required int maxSeconds,
    required bool Function() cancelled,
  }) async {
    final handle = file.openSync();
    try {
      final movie = MatroskaMovie._(_Input(handle));
      await movie._scan(maxPixels, maxSeconds, cancelled);
      movie._header = movie._buildHeader();
      return movie;
    } catch (_) {
      handle.closeSync();
      rethrow;
    }
  }

  Future<void> _scan(
    int maxPixels,
    int maxSeconds,
    bool Function() cancelled,
  ) async {
    final b = _input;
    _require(b.length <= 512 * 1024 * 1024 && b.vint(id: true) == 0x1a45dfa3);
    final ebml = b.vint();
    b.pos += ebml;
    _require(b.vint(id: true) == 0x18538067);
    final size = b.vint();
    _require(b.pos + size == b.length);
    var tracks = false;
    var checkpoint = 0;
    while (b.pos < b.length) {
      if (b.pos - checkpoint >= 8 * 1024 * 1024) {
        checkpoint = b.pos;
        await Future<void>.delayed(Duration.zero);
        _require(!cancelled());
      }
      final id = b.vint(id: true);
      final size = b.vint();
      final end = b.pos + size;
      _require(end <= b.length && ++b.elements <= 300000);
      if (id == 0x1549a966) {
        b.children(end, (tag, stop) {
          if (tag == 0x2ad7b1) _require(b.number(stop - b.pos) == 1000000);
        });
      } else if (id == 0x1654ae6b) {
        _require(!tracks && end - b.pos < 1024 * 1024);
        b.children(end, (tag, stop) {
          if (tag == 0xae) _track(stop);
        });
        _require(
          _videoId > 0 &&
              _audioId > 0 &&
              _width > 0 &&
              _height > 0 &&
              _width <= 1920 &&
              _height <= 1080 &&
              _width * _height <= maxPixels &&
              _fps > 0 &&
              _fps <= 30,
        );
        tracks = true;
      } else if (id == 0x1f43b675) {
        _require(tracks);
        var time = -1;
        b.children(end, (tag, stop) {
          if (tag == 0xe7) {
            time = b.number(stop - b.pos);
            _require(time >= 0 && time <= maxSeconds * 1000);
          } else if (tag == 0xa3) {
            _block(stop, time, 0);
          } else if (tag == 0xa0) {
            var start = -1, limit = -1, duration = 0;
            b.children(stop, (key, next) {
              if (key == 0xa1) {
                start = b.pos;
                limit = next;
              }
              if (key == 0x9b) duration = b.number(next - b.pos);
            });
            _require(start >= 0);
            b.pos = start;
            _block(limit, time, duration);
          }
        });
      }
      _require(b.pos <= end);
      b.pos = end;
    }
    _require(
      _video.isNotEmpty &&
          _sync.isNotEmpty &&
          _sync.first == 1 &&
          _video.length <= maxSeconds * _fps &&
          _lead <= 16 &&
          _audio.isNotEmpty &&
          (_packets * 32 - _video.length * 1000 / _fps).abs() < 250,
    );
    final seen = Uint8List(_video.length);
    for (final p in _pts) {
      _require(p >= 0 && p < seen.length && seen[p] == 0);
      seen[p] = 1;
    }
  }

  void _track(int end) {
    final b = _input;
    var track = 0, ns = 0;
    String codec = '', language = 'eng';
    Uint8List? config;
    b.children(end, (id, stop) {
      final n = stop - b.pos;
      switch (id) {
        case 0xd7:
          track = b.number(n);
        case 0x86:
          codec = ascii.decode(b.bytes(b.pos, n));
        case 0x22b59c:
          language = ascii.decode(b.bytes(b.pos, n));
        case 0x23e383:
          ns = b.number(n);
        case 0x63a2:
          _require(n <= 65536);
          config = Uint8List.fromList(b.bytes(b.pos, n));
        case 0xe0:
          b.children(stop, (key, next) {
            if (key == 0xb0) _width = b.number(next - b.pos);
            if (key == 0xba) _height = b.number(next - b.pos);
            if (key == 0x54b0) _require(b.number(next - b.pos) == _width);
            if (key == 0x54ba) _require(b.number(next - b.pos) == _height);
            _require(
              !const {
                0x55b0,
                0x7670,
                0x54aa,
                0x54bb,
                0x54cc,
                0x54dd,
              }.contains(key),
            );
          });
        case 0x6d80 || 0x23314f || 0x56aa:
          _require(false);
      }
    });
    _require(
      track > 0 &&
          track < 127 &&
          track != _videoId &&
          track != _audioId &&
          !_text.containsKey(track),
    );
    switch (codec) {
      case 'V_MPEGH/ISO/HEVC':
        _require(_videoId == 0 && ns > 0 && config != null);
        _fps = (1e9 / ns).round();
        _require((1e9 - _fps * ns).abs() < 1000);
        _videoId = track;
        _configuration = _repair(config!);
      case 'A_AC3':
        _require(_audioId == 0);
        _audioId = track;
        _audioLanguage = language;
      case 'S_TEXT/UTF8':
        _require(_text.length < 32);
        _text[track] = _Text(language);
      default:
        _require(false);
    }
  }

  void _block(int end, int time, int duration) {
    final b = _input;
    _require(time >= 0 && b.pos + 4 <= end);
    final track = b.vint();
    final stamp = time + b.number(2).toSigned(16);
    final flags = b.byte();
    final lace = flags & 6;
    _require(stamp >= 0 && flags & 8 == 0 && b.pos <= end);
    if (track == _videoId) {
      _require(
        lace == 0 &&
            duration == 0 &&
            _video.length < 60000 &&
            end - b.pos <= 8 * 1024 * 1024,
      );
      final index = (stamp * _fps + 500) ~/ 1000;
      _require((stamp * _fps - index * 1000).abs() <= _fps);
      _lead = max(_lead, _video.length - index);
      _pts.add(index);
      if (flags & 128 != 0) _sync.add(_video.length + 1);
      // hvc1 carries parameter sets out of band. Skip duplicate legacy
      // parameter sets on the initial access unit only.
      while (true) {
        final start = b.pos;
        final n = b.number(4);
        _require(n >= 2 && b.pos + n <= end);
        final type = (b.byte() >> 1) & 63;
        if (type < 32 || type > 34) {
          b.pos = start;
          break;
        }
        _require(_video.isEmpty);
        b.pos = start + 4 + n;
      }
      final chunk = _Chunk(_mediaSize, b.pos, end - b.pos);
      _video.add(chunk);
      _chunks.add(chunk);
      _mediaSize += chunk.size;
    } else if (track == _audioId) {
      _require(
        (lace == 0 || lace == 4) &&
            stamp == _packets * 32 &&
            _audio.length < 80000,
      );
      final count = lace == 0 ? 1 : b.byte() + 1;
      final packet = (end - b.pos) ~/ count;
      _require(
        count <= 32 &&
            packet >= 128 &&
            packet <= 3840 &&
            packet * count == end - b.pos,
      );
      if (_audio.isEmpty) {
        final head = b.bytes(b.pos, 7);
        _require(
          head[0] == 11 &&
              head[1] == 119 &&
              head[4] >> 6 == 0 &&
              head[5] >> 3 <= 8 &&
              head[6] >> 5 == 7 &&
              head[6] & 1 == 1,
        );
      }
      final chunk = _Chunk(
        _mediaSize,
        b.pos,
        count * Ac3Decoder.bytes,
        frames: count,
        packetSize: packet,
      );
      _packets += count;
      _audio.add(chunk);
      _chunks.add(chunk);
      _mediaSize += chunk.size;
    } else {
      final text = _text[track];
      final n = end - b.pos;
      _textSize += n;
      _require(
        text != null &&
            lace == 0 &&
            duration > 0 &&
            duration < 86400000 &&
            n <= 65535 &&
            _textSize < 1024 * 1024 &&
            text.cues.length < 4096,
      );
      text!.cues.add((
        start: stamp,
        end: stamp + duration,
        text: Uint8List.fromList(b.bytes(b.pos, n)),
      ));
    }
  }

  final _pages = <int, Uint8List>{};
  int _next = -1;
  Uint8List _pcm(int i) {
    final item = _audio[i];
    final found = _pages[item.offset];
    if (found != null) return found;
    // A fixed restart boundary makes the same virtual byte range identical
    // after any sequence of seeks, even when the decoder carries noise or
    // compression state. Four laces normally cover about one second.
    final anchor = i - i % 4;
    if (_next != i || anchor == i) {
      _decoder?.close();
      _decoder = null;
      final decoder = _decoder = Ac3Decoder();
      // Prime the overlap-add tail and run to the requested lace.
      for (var n = max(0, anchor - 1); n < i; n++) {
        final prev = _audio[n];
        for (var k = n < anchor ? prev.frames - 1 : 0; k < prev.frames; k++) {
          decoder.decode(
            _input.bytes(prev.at + k * prev.packetSize, prev.packetSize),
            null,
            0,
          );
          decodedPackets++;
        }
      }
    }
    final audio = _decoder!;
    final out = Uint8List(item.size);
    for (var j = 0; j < item.frames; j++) {
      audio.decode(
        _input.bytes(item.at + j * item.packetSize, item.packetSize),
        out,
        j * Ac3Decoder.bytes,
      );
      decodedPackets++;
    }
    _next = i + 1;
    if (_pages.length >= 32) _pages.remove(_pages.keys.first);
    return _pages[item.offset] = out;
  }

  int _find(List<_Chunk> chunks, int offset) {
    var low = 0, high = chunks.length;
    while (low + 1 < high) {
      final middle = (low + high) ~/ 2;
      if (chunks[middle].offset <= offset) {
        low = middle;
      } else {
        high = middle;
      }
    }
    return low;
  }

  Uint8List read(int offset, int count) {
    _require(
      !_closed &&
          offset >= 0 &&
          count > 0 &&
          count <= 262144 &&
          offset + count <= length,
    );
    final out = Uint8List(count);
    var used = 0;
    if (offset < _header.length) {
      used = min(count, _header.length - offset);
      out.setRange(0, used, _header, offset);
    }
    var start = offset + used - _header.length;
    var i = _find(_chunks, start);
    while (used < count) {
      final item = _chunks[i++];
      final skip = start - item.offset;
      final n = min(item.size - skip, count - used);
      if (item.frames > 0) {
        out.setRange(used, used + n, _pcm(_find(_audio, start)), skip);
      } else {
        out.setRange(used, used + n, _input.bytes(item.at + skip, n));
      }
      start += n;
      used += n;
    }
    return out;
  }

  bool _closed = false;
  void close() {
    if (_closed) return;
    _closed = true;
    _decoder?.close();
    _decoder = null;
    _input.file.closeSync();
  }
}
