part of 'movie_fragments.dart';

/// Correct a misleading MP4 sample-entry type only when a specific child
/// configuration identifies the codec. Keep the original picture offsets.
/// Never modify the underlying file, encrypted media or adaptive fragments.
class MovieLabels implements FeedMovieStream {
  MovieLabels._(this._file, this._stat, this._offset, this._header);
  final File _file;
  final FileStat _stat;
  final int _offset;
  final Uint8List _header;
  FeedMovieStream? _sound;
  final _media = ByteData(8)..setUint32(4, 0x6d646174); // mdat
  int _pending = 0;
  bool _closed = false;

  @override
  int get length => _stat.size + (_sound == null ? 0 : _sound!.length - 44 + 8);

  static Future<MovieLabels?> inspect(
    File file,
    int maxBytes, {
    bool missingAudio = false,
    bool preferHvc1 = false,
    Future<FeedMovieStream?> Function()? openSound,
    int? maxSeconds,
    int? maxPixels,
  }) async {
    RandomAccessFile? reader;
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size < 16 ||
          stat.size > maxBytes) {
        return null;
      }
      reader = await file.open();
      var offset = 0;
      for (var i = 0; i < 32 && offset + 8 <= stat.size; i++) {
        await reader.setPosition(offset);
        final header = await reader.read(16);
        if (header.length < 8) return null;
        final bytes = ByteData.sublistView(header);
        final type = String.fromCharCodes(header, 4, 8);
        if (i == 0 && type != 'ftyp') return null;
        var size = bytes.getUint32(0);
        if (size == 1) {
          if (header.length < 16 || type == 'moov') return null;
          size = bytes.getUint64(8);
        }
        if (size < 8 ||
            size > stat.size - offset ||
            type == 'pssh' ||
            type == 'moof') {
          return null;
        }
        if (type == 'moov') {
          if (size > 2 * 1024 * 1024) return null;
          await reader.setPosition(offset);
          final movie = await reader.read(size);
          if (movie.length != size) return null;
          final changed = _fix(
            ByteData.sublistView(movie),
            preferHvc1,
            maxSeconds,
            maxPixels,
          );
          final result = MovieLabels._(file, stat, offset, movie);
          if (missingAudio && !changed.audio) {
            // AVPlayer can omit an MPEG audio or DTS track entirely. Require
            // one known audio configuration before requesting any decoding.
            final audio = changed.omitted;
            if (openSound == null || audio == null) return null;
            // A zero-sized trailing mdat would swallow the appended PCM.
            var next = offset + size;
            while (next < stat.size) {
              if (++i >= 32) return null;
              await reader.setPosition(next);
              final box = await reader.read(8);
              if (box.length != 8) return null;
              final n = ByteData.sublistView(box).getUint32(0);
              final name = String.fromCharCodes(box, 4);
              if (n < 8 ||
                  n > stat.size - next ||
                  !const {'mdat', 'free', 'skip', 'wide'}.contains(name)) {
                return null;
              }
              next += n;
            }
            final sound = await openSound();
            if (sound == null) return null;
            try {
              result._replaceSound(audio, sound);
              return result;
            } catch (_) {
              sound.close();
              rethrow;
            }
          }
          final extension = file.path.split('.').last.toLowerCase();
          if (!changed.video &&
              !changed.audio &&
              const {'mp4', 'm4v', 'mov', '3gp'}.contains(extension)) {
            return null;
          }
          return result;
        }
        offset += size;
      }
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    } finally {
      await reader?.close();
    }
    return null;
  }

  static ({bool video, bool audio, _Box? omitted}) _fix(
    ByteData data,
    bool preferHvc1,
    int? maxSeconds,
    int? maxPixels,
  ) {
    final movie = _Box(data, 0, data.lengthInBytes, 'moov');
    _require(movie.children('mvex').isEmpty && movie.children('pssh').isEmpty);
    if (maxSeconds != null) {
      final clock = movie.child('mvhd');
      final version = clock.word(8) >> 24;
      _require(version == 0 || version == 1 && clock.size >= 40);
      final scale = clock.word(version == 0 ? 20 : 28);
      final duration = version == 0
          ? clock.word(24)
          : data.getUint64(clock.start + 32);
      _require(scale > 0 && duration > 0 && duration <= maxSeconds * scale);
    }
    var video = false, audio = false, picture = false;
    var soundtracks = 0;
    _Box? omitted;
    for (final track in movie.children('trak')) {
      final media = track.child('mdia');
      final type = media.child('hdlr').word(16);
      final isVideo = type == 0x76696465; // vide
      if (!isVideo && type != 0x736f756e) continue; // soun
      if (!isVideo) soundtracks++;
      picture |= isVideo;
      final stsd = media.child('minf').child('stbl').child('stsd');
      _require(stsd.word(12) == 1);
      final entries = _boxes(
        data,
        stsd.start + 16,
        stsd.start + stsd.size,
      ).toList();
      _require(entries.length == 1);
      final entry = entries.single;
      _require(!const {'encv', 'enca', 'drms', 'drmi'}.contains(entry.type));
      final skip = isVideo ? 86 : 36;
      _require(entry.size >= skip);
      if (!isVideo && entry.word(16) >> 16 != 0) continue;
      final children = _boxes(
        data,
        entry.start + skip,
        entry.start + entry.size,
      ).toList();
      _require(!children.any((child) => child.type == 'sinf'));
      if (isVideo) {
        if (maxPixels != null) {
          final dimensions = entry.word(32);
          final area = (dimensions >> 16) * (dimensions & 65535);
          _require(area > 0 && area <= maxPixels);
        }
        final configs = children
            .where((child) => child.type == 'avcC' || child.type == 'hvcC')
            .toList();
        if (configs.length != 1) continue;
        final config = configs.first;
        final avc = config.type == 'avcC';
        if (config.size < (avc ? 15 : 31) || config.word(8) >> 24 != 1) {
          continue;
        }
        if (avc
            ? const {'avc1', 'avc3'}.contains(entry.type)
            : const {'hvc1', 'dvh1', 'dvhe'}.contains(entry.type) ||
                  entry.type == 'hev1' && !preferHvc1) {
          continue;
        }
        if (avc) {
          _completeAvc(config);
        } else {
          _completeHevc(config);
        }
        entry.put(4, avc ? 0x61766331 : 0x68766331); // avc1 / hvc1
        video = true;
      } else {
        final configs = children
            .where(
              (child) => const {
                'esds',
                'dac3',
                'dec3',
                'dOps',
                'ddts',
              }.contains(child.type),
            )
            .toList();
        if (configs.length != 1) continue;
        final config = configs.first;
        final objectType = config.type == 'esds' ? _objectType(config) : null;
        if (const {0x69, 0x6b, 0xa9, 0xaa, 0xab, 0xac}.contains(objectType) ||
            config.type == 'ddts' && config.size >= 28) {
          omitted = track;
        }
        final expected = switch (config.type) {
          'esds' when const {0x40, 0x66, 0x67, 0x68}.contains(objectType) =>
            0x6d703461, // mp4a
          'dac3' when config.size >= 11 => 0x61632d33,
          'dec3' when config.size >= 13 => 0x65632d33,
          'dOps' when config.size >= 19 => 0x4f707573,
          _ => null,
        };
        if (expected == null || expected == entry.word(4)) continue;
        entry.put(4, expected);
        audio = true;
      }
    }
    _require(picture);
    return (
      video: video,
      audio: audio,
      omitted: soundtracks == 1 ? omitted : null,
    );
  }

  // A four-character code alone is not sufficient to expose an avc1 track.
  // Require legal sample lengths and both in-header SPS and PPS records.
  static void _completeAvc(_Box config) {
    final data = config.data;
    final end = config.start + config.size;
    var at = config.start + 12;
    _require(data.getUint8(at++) & 3 != 2);
    for (final type in [7, 8]) {
      _require(at < end);
      final count = data.getUint8(at++) & (type == 7 ? 31 : 255);
      _require(count > 0 && count <= 64);
      for (var i = 0; i < count; i++) {
        _require(at + 2 <= end);
        final n = data.getUint16(at);
        at += 2;
        _require(n >= 2 && at + n <= end && data.getUint8(at) & 0x9f == type);
        at += n;
      }
    }
  }

  // AVPlayer can reject hev1 even when the decoder configuration already
  // contains a full set of VPS, SPS and PPS NAL units. Require all three
  // before exposing an hvc1 view. In-band-only tracks need another route.
  static void _completeHevc(_Box config) {
    final data = config.data;
    final end = config.start + config.size;
    final base = config.start + 8;
    _require(data.getUint8(base + 12) != 0);
    final arrays = data.getUint8(base + 22);
    var at = base + 23;
    final required = {32, 33, 34};
    for (var i = 0; i < arrays; i++) {
      _require(at + 3 <= end);
      final flags = data.getUint8(at);
      final type = flags & 63;
      final count = data.getUint16(at + 1);
      _require(count > 0 && count <= 64);
      if (required.remove(type)) data.setUint8(at, flags | 128);
      at += 3;
      for (var n = 0; n < count; n++) {
        _require(at + 2 <= end);
        final size = data.getUint16(at);
        at += 2;
        _require(
          size >= 2 && at + size <= end && data.getUint8(at) >> 1 & 63 == type,
        );
        at += size;
      }
    }
    _require(at == end && required.isEmpty);
  }

  static int? _objectType(_Box esds) {
    var pos = esds.start + 12;
    var end = esds.start + esds.size;
    int byte() {
      _require(pos < end);
      return esds.data.getUint8(pos++);
    }

    bool descriptor(int tag) {
      if (byte() != tag) return false;
      var size = 0;
      for (var i = 0; i < 4; i++) {
        final part = byte();
        size = (size << 7) | (part & 127);
        if (part < 128) {
          _require(pos + size <= end);
          end = pos + size;
          return true;
        }
      }
      return false;
    }

    if (!descriptor(3)) return null;
    pos += 2; // ES_ID
    return byte() & 0xe0 == 0 && descriptor(4) ? byte() : null;
  }

  // Reuse the existing soundtrack's space. Video, timing, rotation, text
  // tracks and all original offsets stay intact. Only the new sample table
  // points into the extra virtual mdat at the end of the resource.
  void _replaceSound(_Box track, FeedMovieStream wav) {
    const rate = 48000;
    final size = wav.length - 44;
    _require(size > 0 && size % 4 == 0 && size + 8 <= 0xffffffff);
    final samples = size ~/ 4;
    final chunks = (samples + rate - 1) ~/ rate;
    final media = track.child('mdia');
    final table = media.child('minf').child('stbl');
    final mdhd = media.child('mdhd');
    final tkhd = track.child('tkhd');
    final mvhd = _Box(track.data, 0, _header.length, 'moov').child('mvhd');
    _require(
      mdhd.word(8) >> 24 == 0 &&
          tkhd.word(8) >> 24 == 0 &&
          mvhd.word(8) >> 24 == 0 &&
          mvhd.word(20) > 0,
    );
    final duration = (samples * mvhd.word(20) / rate).round();
    _require((duration - mvhd.word(24)).abs() <= mvhd.word(20) ~/ 2);
    final b = _Writer(256 + chunks * 8);
    b.box('stbl', () {
      b.box('stsd', () {
        b.words([0, 1]);
        b.box('sowt', () => b.words([0, 1, 0, 0, 2 << 16 | 16, 0, rate << 16]));
      });
      b.box('stts', () => b.words([0, 1, samples, 1]));
      b.box('stsc', () {
        if (chunks == 1 || samples % rate == 0) {
          b.words([0, 1, 1, min(samples, rate), 1]);
        } else {
          b.words([0, 2, 1, rate, 1, chunks, samples % rate, 1]);
        }
      });
      b.box('stsz', () => b.words([0, 4, samples]));
      b.box('co64', () {
        b.words([0, chunks]);
        for (var i = 0; i < chunks; i++) {
          b.data.setUint64(b.pos, _stat.size + 8 + i * rate * 4);
          b.pos += 8;
        }
      });
    });
    final spare = table.size - b.pos;
    _require(spare == 0 || spare >= 8);
    // FFmpeg already removed the original audio priming and edit list.
    for (final edit in track.children('edts')) {
      edit.put(4, 0x66726565); // free
    }
    tkhd.put(28, duration);
    mdhd.put(20, rate);
    mdhd.put(24, samples);
    _header.setRange(
      table.start,
      table.start + b.pos,
      b.data.buffer.asUint8List(),
    );
    if (spare > 0) {
      table.put(b.pos, spare);
      table.put(b.pos + 4, 0x66726565);
    }
    _media.setUint32(0, size + 8);
    _sound = wav;
  }

  @override
  Future<Uint8List?> read(int offset, int count) async {
    if (_closed ||
        _pending >= 12 ||
        offset < 0 ||
        count < 1 ||
        count > 262144 ||
        offset > length - count) {
      return null;
    }
    _pending++;
    try {
      final stat = await _file.stat();
      if (_closed ||
          stat.size != _stat.size ||
          stat.modified != _stat.modified) {
        return null;
      }
      if (offset >= _offset && offset + count <= _offset + _header.length) {
        return _header.sublist(offset - _offset, offset - _offset + count);
      }
      final bytes = Uint8List(count);
      var used = 0;
      if (offset < _stat.size) {
        final until = min(offset + count, _stat.size);
        await for (final part in _file.openRead(offset, until)) {
          if (_closed) return null;
          bytes.setRange(used, used + part.length, part);
          used += part.length;
        }
        if (offset + used != until) return null;
      }
      if (used < count) {
        final pos = offset + used - _stat.size;
        if (pos < 8) {
          final n = min(count - used, 8 - pos);
          bytes.setRange(used, used + n, _media.buffer.asUint8List(), pos);
          used += n;
        }
        if (used < count) {
          final pcm = await _sound?.read(
            44 + offset + used - _stat.size - 8,
            count - used,
          );
          if (pcm == null || _closed || pcm.length != count - used) return null;
          bytes.setRange(used, count, pcm);
        }
      }
      if (_closed) return null;
      final start = max(offset, _offset),
          end = min(offset + count, _offset + _header.length);
      if (start < end) {
        bytes.setRange(start - offset, end - offset, _header, start - _offset);
      }
      return bytes;
    } on FileSystemException {
      return null;
    } finally {
      _pending--;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _sound?.close();
  }
}
