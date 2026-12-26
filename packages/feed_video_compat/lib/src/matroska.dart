import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'ac3.dart';

part 'movie_header.dart';

void _require(bool condition) {
  if (!condition) throw const FormatException('Unsupported Matroska layout');
}

/// Read bounded pages, skipping packet bodies during indexing. Never map a
/// user file into memory: truncation during playback must be recoverable.
class _Input {
  _Input(this.file) : length = file.lengthSync();
  final RandomAccessFile file;
  final int length;
  final _page = Uint8List(512 * 1024);
  static const _scanLimit = 512 * 1024 * 1024;
  int indexedBytes = 0;
  bool indexing = true;
  int _start = -1, _end = -1;
  int pos = 0;

  void _fill(int at, int needed, int preferred) {
    // High bitrate UHD packets are much larger than the EBML headers.
    // Only fetch their first page while indexing. Once playback starts,
    // restore the larger contiguous reads used by the native player.
    final sparse = indexing && length > _scanLimit;
    final size = min(length - at, max(needed, sparse ? 4096 : preferred));
    _require(size >= needed && size <= _page.length);
    if (indexing) {
      _require(indexedBytes + size <= _scanLimit);
      indexedBytes += size;
    }
    file.setPositionSync(at);
    _start = at;
    _end = at + file.readIntoSync(_page, 0, size);
    _require(_end >= at + needed);
  }

  int byte() {
    if (pos < _start || pos >= _end) {
      _fill(pos, 1, _page.length);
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
    _require(size >= 0 && at >= 0 && at <= length - size);
    if (at >= _start && at + size <= _end) {
      return Uint8List.sublistView(_page, at - _start, at + size - _start);
    }
    // During playback neighbouring audio packets and pictures usually
    // share a page. Avoid one platform file seek per packet.
    if (size > _page.length) {
      _require(!indexing);
      file.setPositionSync(at);
      final bytes = file.readSync(size);
      _require(bytes.length == size);
      return bytes;
    }
    _fill(at, size, 128 * 1024);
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
  _Text(this.language, this.compressed);
  final String language;
  final bool compressed;
  final cues = <_Cue>[];
}

class _CaptionBytes implements Sink<List<int>> {
  final data = BytesBuilder();
  @override
  void add(List<int> bytes) {
    _require(data.length + bytes.length <= 65535);
    data.add(bytes);
  }

  @override
  void close() {}
}

/// A seekable MP4 view over the original compressed pictures.
class MatroskaMovie {
  MatroskaMovie._(this._input);
  // Both the MP4 chunk table and the media box use 32-bit offsets.
  // The final virtual size is checked again after sound and text expansion.
  static const maxSourceBytes = 0xffffffff;
  final _Input _input;
  int get indexedBytes => _input.indexedBytes;
  final _video = <_Chunk>[];
  final _audio = <_Chunk>[];
  final _chunks = <_Chunk>[];
  final _pts = <int>[];
  final _decodeTimes = <int>[];
  final _sync = <int>[];
  final _text = <int, _Text>{};
  final _bitmap = <int>{};
  int _mediaSize = 0,
      _packets = 0,
      _width = 0,
      _height = 0,
      _fps = 0,
      _tick = 1000,
      _lead = 0;
  int _videoId = 0, _audioId = 0, _textSize = 0;
  String _audioLanguage = 'eng';
  bool _avc = false;
  bool _enhanced = false;
  bool _restoreSync = false;
  bool _legacy = false;
  bool _windowedAudio = false;
  Uint8List? _aac;
  int _rate = 48000, _channels = 0;
  int _audioDelayNs = 0;
  int _videoStartMs = 0;
  int get _samples => _windowedAudio
      ? 1
      : _aac == null
      ? Ac3Decoder.samples
      : 1024;
  int get _scale => _fps == 0 ? 1000 : _fps * 1000;
  int _decodeTime(int i) => _fps == 0 ? _decodeTimes[i] : i * _tick;
  int get _duration =>
      _videoStartMs + (_decodeTime(_video.length) * 1000 / _scale).round();
  late Uint8List _configuration;
  late Uint8List _header;
  int get length => _header.length + _mediaSize;
  // The adapter supplies this final range from its on-demand PCM source.
  // Indexing, including speculative indexing, never starts a conversion.
  int get soundBytes => _windowedAudio ? _duration * 192 : 0;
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
      movie._input.indexing = false;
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
    _require(b.length <= maxSourceBytes && b.vint(id: true) == 0x1a45dfa3);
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
              _width > 0 &&
              _height > 0 &&
              max(_width, _height) <= 4096 &&
              min(_width, _height) <= 2160 &&
              _width * _height <= maxPixels &&
              _fps <= 60,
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
    _require(_video.isNotEmpty && _sync.isNotEmpty && _sync.first == 1);
    // MP4 exports often contain AAC priming or audio before the first
    // picture. Keep that part of the movie timeline as an empty video edit.
    _videoStartMs = _pts.first;
    _require(_videoStartMs <= 500);
    if (_videoStartMs > 0) {
      for (var i = 0; i < _pts.length; i++) {
        _pts[i] -= _videoStartMs;
        _require(_pts[i] >= 0);
      }
    }
    final intervalMs = _fps == 0 ? null : (_tick / _fps).round();
    if (_fps != 0) {
      final seen = Uint8List(_pts.length);
      for (final stamp in _pts) {
        final p = (stamp * _fps + _tick ~/ 2) ~/ _tick;
        if (p < 0 ||
            p >= seen.length ||
            seen[p] != 0 ||
            (stamp * _fps - p * _tick).abs() > _fps) {
          _require(!_legacy);
          _fps = 0;
          break;
        }
        seen[p] = 1;
      }
    }
    if (_fps == 0) {
      // DefaultDuration is nominal. A variable-rate camera or two joined
      // recordings can have real gaps. Use sorted times as the decode clock
      // and composition offsets to restore the original B-frame order.
      _decodeTimes.addAll(_pts);
      _decodeTimes.sort();
      _require(_decodeTimes.length > 1 && _decodeTimes.first == 0);
      var interval = 0;
      for (var i = 1; i < _decodeTimes.length; i++) {
        interval = _decodeTimes[i] - _decodeTimes[i - 1];
        _require(interval >= 16 && interval <= 1000);
      }
      _decodeTimes.add(_decodeTimes.last + (intervalMs ?? interval));
      _require(
        _video.length * 1000 <= (_duration - _videoStartMs) * 60.1 + 1000,
      );
    } else {
      for (var i = 0; i < _pts.length; i++) {
        _pts[i] = (_pts[i] * _fps + _tick ~/ 2) ~/ _tick * _tick;
      }
    }
    if (_windowedAudio) _reserveSound();
    _require(
      _decodeTime(_video.length) * 1000 <=
              (maxSeconds * 1000 - _videoStartMs) * _scale &&
          (_audioId == 0 ||
              _audio.isNotEmpty &&
                  (_packets * _samples * 1000 / _rate - _duration).abs() < 500),
    );
    for (final (i, time) in _pts.indexed) {
      _require(time >= _decodeTime(max(0, i - 16)));
      _lead = max(_lead, _decodeTime(i) - time);
    }
  }

  void _reserveSound() {
    // Discontinuous AC-3 may have already contributed chunks. Drop those
    // entries before appending the replacement so no old audio is requested.
    if (_audio.isNotEmpty) {
      _chunks.clear();
      _mediaSize = 0;
      for (var i = 0; i < _video.length; i++) {
        final source = _video[i];
        _chunks.add(_video[i] = _Chunk(_mediaSize, source.at, source.size));
        _mediaSize += source.size;
      }
      _audio.clear();
    }
    _rate = 48000;
    _aac = null;
    _audioDelayNs = 0;
    _packets = soundBytes ~/ 4;
    _require(_packets > 0 && _mediaSize + soundBytes <= 0xffffffff);
    for (var start = 0; start < _packets; start += _rate) {
      final n = min(_rate, _packets - start);
      _audio.add(_Chunk(_mediaSize, 0, n * 4, frames: n));
      _mediaSize += n * 4;
    }
  }

  void _track(int end) {
    final b = _input;
    var track = 0, ns = 0, delay = 0;
    var compression = -1;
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
            if (key == 0x55b0) {
              // Chroma siting and limited range are also in the bitstream.
              // Never silently discard colour primaries or HDR metadata.
              b.children(next, (tag, limit) {
                _require(
                  tag == 0x55b7 ||
                      tag == 0x55b8 ||
                      tag == 0x55b9 && b.number(limit - b.pos) == 1,
                );
              });
            }
            _require(
              !const {0x7670, 0x54aa, 0x54bb, 0x54cc, 0x54dd}.contains(key),
            );
          });
        case 0x56aa:
          delay = b.number(n);
          _require(delay >= 0 && delay <= 100000000);
        case 0x6d80:
          _require(compression == -1);
          compression = _compression(stop);
        case 0x23314f:
          _require(false);
      }
    });
    _require(
      track > 0 &&
          track < 127 &&
          track != _videoId &&
          track != _audioId &&
          !_bitmap.contains(track) &&
          (compression == -1 ||
              compression == 0 &&
                  (codec == 'S_TEXT/UTF8' || codec == 'S_VOBSUB') ||
              compression == 3 && codec == 'A_AC3') &&
          (delay == 0 || codec.startsWith('A_')) &&
          !_text.containsKey(track),
    );
    switch (codec) {
      case 'V_MPEGH/ISO/HEVC' || 'V_MPEG4/ISO/AVC':
        _avc = codec == 'V_MPEG4/ISO/AVC';
        _require(
          _videoId == 0 &&
              (_avc && ns == 0 || ns >= 16000000 && ns <= 1000000000) &&
              config != null,
        );
        _fps = ns == 0 ? 0 : (1e9 / ns).round();
        if (_fps != 0 && (1e9 - _fps * ns).abs() >= 1000) {
          _require(
            const {24, 30, 60}.contains(_fps) &&
                (1001000000 - _fps * ns).abs() <= 2000,
          );
          _tick = 1001;
        }
        _videoId = track;
        final record = config!;
        if (_avc) {
          _require(
            record.length >= 7 &&
                record[0] == 1 &&
                const {66, 77, 88, 100}.contains(record[1]) &&
                record[4] & 3 == 3,
          );
        } else {
          _require(record.length >= 23 && record[21] & 3 == 3);
          _legacy = record[12] == 0;
          _require(_legacy || record[0] == 1);
        }
        final large = _width * _height > 1920 * 1088;
        final level = large ? (_fps > 30 ? 153 : 150) : (_fps > 30 ? 123 : 120);
        _configuration = _legacy ? _repair(record, level) : record;
      case 'A_AC3' || 'A_EAC3' || 'A_AAC':
        _require(_audioId == 0);
        _audioId = track;
        _audioDelayNs = delay;
        _audioLanguage = language;
        _enhanced = codec == 'A_EAC3';
        _restoreSync = compression == 3;
        if (codec == 'A_AAC') {
          final asc = config;
          _require(asc != null && asc.length >= 2 && asc.length <= 32);
          final value = (asc![0] << 8) | asc[1];
          final frequency = value >> 7 & 15;
          _channels = value >> 3 & 15;
          _require(
            value >> 11 == 2 &&
                (frequency == 3 || frequency == 4) &&
                _channels >= 1 &&
                _channels <= 6 &&
                value & 7 == 0,
          );
          _rate = frequency == 3 ? 48000 : 44100;
          _aac = asc;
        }
      case 'A_OPUS' ||
          'A_DTS' ||
          'A_FLAC' ||
          'A_VORBIS' ||
          'A_MPEG/L2' ||
          'A_MPEG/L3' ||
          'A_TRUEHD':
        _require(_audioId == 0);
        _audioId = track;
        _audioLanguage = language;
        _windowedAudio = true;
      case 'S_TEXT/UTF8':
        _require(_text.length < 32);
        _text[track] = _Text(language, compression == 0);
      case 'S_VOBSUB':
        // Bitmap captions are outside the plain-text track API.
        _require(_bitmap.length < 32);
        _bitmap.add(track);
      default:
        _require(false);
    }
  }

  // Matroska ContentEncoding. Accept one zlib text encoding or the exact
  // AC-3 sync word removed by header stripping. Never accept encryption.
  int _compression(int end) {
    final b = _input;
    var method = -1, scope = 1, prefix = false;
    b.children(end, (id, stop) {
      _require(id == 0x6240 && method == -1);
      b.children(stop, (key, next) {
        switch (key) {
          case 0x5031 || 0x5033:
            _require(b.number(next - b.pos) == 0);
          case 0x5032:
            scope = b.number(next - b.pos);
          case 0x5034:
            _require(method == -1);
            method = 0;
            b.children(next, (tag, limit) {
              if (tag == 0x4254) {
                method = b.number(limit - b.pos);
              } else {
                _require(
                  tag == 0x4255 && limit - b.pos == 2 && b.number(2) == 0x0b77,
                );
                prefix = true;
              }
            });
          default:
            _require(false);
        }
      });
    });
    _require(
      method == 0 && !prefix && (scope == 1 || scope == 3) ||
          method == 3 && prefix && scope == 1,
    );
    return method;
  }

  Uint8List _packet(int at, int size) {
    final raw = _input.bytes(at, size);
    if (!_restoreSync) return raw;
    return Uint8List(size + 2)
      ..[0] = 11
      ..[1] = 119
      ..setAll(2, raw);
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
            (duration == 0 || (duration * _fps - _tick).abs() <= _fps) &&
            _video.length < 60000 &&
            end - b.pos <= 8 * 1024 * 1024,
      );
      _pts.add(stamp);
      if (flags & 128 != 0) _sync.add(_video.length + 1);
      // hvc1 carries parameter sets out of band. Skip duplicate legacy
      // parameter sets on the initial access unit only.
      _require(end - b.pos > 4);
      while (_legacy) {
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
      _require(_audioId > 0 && _audio.length < 80000 && end - b.pos >= 1);
      if (_windowedAudio) return;
      if (!_audioOnTime(stamp)) {
        // A missing packet or a gap in joined recordings needs the
        // demuxer's timestamps and the replacement audio clock.
        _windowedAudio = true;
        return;
      }
      if (_aac != null) {
        _aacBlock(end, lace);
        return;
      }
      _require(lace == 0 || lace == 4);
      final count = lace == 0 ? 1 : b.byte() + 1;
      final packet = (end - b.pos) ~/ count;
      _require(
        count <= 32 &&
            packet >= (_restoreSync ? 126 : 128) &&
            packet <= (_restoreSync ? 3838 : 3840) &&
            packet * count == end - b.pos,
      );
      if (_audio.isEmpty) {
        final layout = ac3Layout(_packet(b.pos, 7), enhanced: _enhanced);
        _rate = layout.rate;
        _channels = layout.channels;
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
    } else if (!_bitmap.contains(track)) {
      final text = _text[track];
      final n = end - b.pos;
      _require(
        text != null &&
            lace == 0 &&
            duration > 0 &&
            duration < 86400000 &&
            n <= 65535 &&
            text.cues.length < 4096,
      );
      final bytes = b.bytes(b.pos, n);
      final Uint8List caption;
      if (text!.compressed) {
        final sink = _CaptionBytes();
        ZLibDecoder().startChunkedConversion(sink)
          ..add(bytes)
          ..close();
        caption = sink.data.takeBytes();
      } else {
        caption = Uint8List.fromList(bytes);
      }
      _textSize += caption.length;
      _require(_textSize < 1024 * 1024);
      text.cues.add((start: stamp, end: stamp + duration, text: caption));
    }
  }

  bool _audioOnTime(int stamp) =>
      (stamp * _rate - _packets * _samples * 1000).abs() <= _rate;

  // RFC 9559 section 10.3. Each laced AAC access unit needs its own MP4
  // sample size. Decode only the size table, leaving payloads in the file.
  void _aacBlock(int end, int lace) {
    final b = _input;
    final count = lace == 0 ? 1 : b.byte() + 1;
    _require(
      count <= 32 && _audio.length + count <= 80000 && (lace == 0 || count > 1),
    );
    final sizes = <int>[];
    var total = 0;
    for (var i = 1; i < count; i++) {
      int size;
      if (lace == 6) {
        final start = b.pos;
        size = b.vint();
        final bits = (b.pos - start) * 7;
        if (i > 1) size += sizes.last - ((1 << (bits - 1)) - 1);
      } else if (lace == 2) {
        size = 0;
        int part;
        do {
          _require(b.pos < end && size < 65536);
          part = b.byte();
          size += part;
        } while (part == 255);
      } else {
        _require((end - b.pos) % count == 0);
        size = (end - b.pos) ~/ count;
      }
      _require(size > 0 && size <= 65535 && b.pos + total + size < end);
      total += size;
      sizes.add(size);
    }
    sizes.add(end - b.pos - total);
    for (final size in sizes) {
      _require(size > 0 && size <= 65535);
      final item = _Chunk(_mediaSize, b.pos, size);
      _audio.add(item);
      _chunks.add(item);
      b.pos += size;
      _mediaSize += size;
      _packets++;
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
      final decoder = _decoder = Ac3Decoder(
        rate: _rate,
        channels: _channels,
        enhanced: _enhanced,
      );
      // Prime the overlap-add tail and run to the requested lace.
      for (var n = max(0, anchor - 1); n < i; n++) {
        final prev = _audio[n];
        for (var k = n < anchor ? prev.frames - 1 : 0; k < prev.frames; k++) {
          decoder.decode(
            _packet(prev.at + k * prev.packetSize, prev.packetSize),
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
        _packet(item.at + j * item.packetSize, item.packetSize),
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
          offset <= length - soundBytes - count,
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
