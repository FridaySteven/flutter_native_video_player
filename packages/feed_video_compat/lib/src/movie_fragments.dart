import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_native_video_player/flutter_native_video_player.dart';

part 'movie_labels.dart';

/// Keep the compressed bytes once. The large, repetitive MP4 padding is
/// shared across frames, and only the requested range is copied to Flutter.
class MovieWindow {
  MovieWindow._(this.length);
  final int length;
  final _parts = <({int at, Uint8List bytes})>[];

  void _add(int at, Uint8List source, int from, int n) {
    _require(
      at >= 0 &&
          n >= 0 &&
          at + n <= length &&
          from >= 0 &&
          from + n <= source.length,
    );
    _parts.add((at: at, bytes: Uint8List.sublistView(source, from, from + n)));
  }

  void _copy(int skip, Uint8List out, int at, int count) {
    for (final part in _parts) {
      final from = max(skip, part.at);
      final end = min(skip + count, part.at + part.bytes.length);
      if (end > from) {
        out.setRange(
          at + from - skip,
          at + end - skip,
          part.bytes,
          from - part.at,
        );
      }
    }
  }
}

abstract class MovieLayout {
  static const limit = 1536 * 1024;
  late final Uint8List header;
  int get length;
  int get _stride;
  int get stepMs;
  int duration(int index);
  MovieWindow fragment(int index, Uint8List input);

  Future<Uint8List> read(
    int offset,
    int size,
    Future<MovieWindow> Function(int index) fetch,
  ) async {
    _require(
      offset >= 0 && size > 0 && size <= 262144 && offset <= length - size,
    );
    final result = Uint8List(size);
    var used = 0;
    while (used < size) {
      final start = offset + used;
      if (start < header.length) {
        final n = min(size - used, header.length - start);
        result.setRange(used, used + n, header, start);
        used += n;
      } else {
        final pos = start - header.length;
        final slot = await fetch(pos ~/ _stride);
        final skip = pos % _stride;
        final n = min(size - used, slot.length - skip);
        _require(n > 0);
        slot._copy(skip, result, used, n);
        used += n;
      }
    }
    return result;
  }
}

/// A PCM WAV with an exact byte-to-time mapping. No video samples enter the
/// audio repair job, even if the source has an attached picture.
class MovieSound extends MovieLayout {
  MovieSound(this.durationMs) {
    _require(durationMs > 0 && length <= 0xffffffff);
    final b = ByteData(44);
    b.setUint32(0, 0x52494646); // RIFF
    b.setUint32(4, length - 8, Endian.little);
    b.setUint32(8, 0x57415645); // WAVE
    b.setUint32(12, 0x666d7420); // fmt
    b.setUint32(16, 16, Endian.little);
    b.setUint16(20, 1, Endian.little); // PCM
    b.setUint16(22, 2, Endian.little);
    b.setUint32(24, 48000, Endian.little);
    b.setUint32(28, 192000, Endian.little);
    b.setUint16(32, 4, Endian.little);
    b.setUint16(34, 16, Endian.little);
    b.setUint32(36, 0x64617461); // data
    b.setUint32(40, length - 44, Endian.little);
    header = b.buffer.asUint8List();
  }
  final int durationMs;
  @override
  int get length => 44 + durationMs * 192;
  @override
  int get stepMs => 3000;
  @override
  int get _stride => stepMs * 192;
  @override
  int duration(int index) => min(stepMs, durationMs - index * stepMs);
  @override
  MovieWindow fragment(int index, Uint8List input) {
    _require(input.length == duration(index) * 192);
    return MovieWindow._(input.length).._add(0, input, 0, input.length);
  }
}

/// A static sample index lets AVPlayer and Media3 seek without first
/// requesting every movie fragment. Interleave picture and sound so an
/// audio read cannot evict several seconds of outstanding video reads.
class MovieFragments extends MovieLayout {
  MovieFragments(int durationMs, {required this.fps, required this.audio})
    : frames = (durationMs * fps / 1000).round(),
      // Most clips can supply two seconds of playback from one open.
      // Leave at least a quarter second for a separate trailing window.
      step = (durationMs < 2250 ? 1 : 2) * fps {
    _require(
      durationMs >= 1500 && durationMs <= 43200000 && fps >= 1 && fps <= 30,
    );
  }

  final int fps, frames, step;
  final bool audio;
  static const _packet = 65536;
  // MPEG-4 Visual user_data_start_code and non-start-code fill. The indexed
  // sample size is constant without altering the compressed picture.
  static final _padding = Uint8List(_packet)
    ..setAll(0, const [0, 0, 1, 0xb2])
    ..fillRange(4, _packet, 0xff);
  static const _rate = 48000;
  bool _indexed = false;
  // Prefer 200–250 ms chunks with integral PCM and video sample counts.
  late final int _group =
      fps ~/ const [5, 4, 3, 2, 1].firstWhere((n) => fps % n == 0);
  int get _groups => (frames + _group - 1) ~/ _group;
  int get _pcmPerGroup => audio ? _group * _rate ~/ fps * 4 : 0;
  int get _groupBytes => _group * _packet + _pcmPerGroup;
  int get durationMs => (frames * 1000 / fps).round();
  @override
  int get stepMs => step * 1000 ~/ fps;
  int get count => (frames + step - 1) ~/ step;
  @override
  int get _stride => step * _packet + (audio ? step * _rate ~/ fps * 4 : 0);
  int get _pcmSamples => (frames * _rate / fps).round();
  int get _mediaBytes => frames * _packet + (audio ? _pcmSamples * 4 : 0);
  @override
  int get length => header.length + _mediaBytes;
  int _pictures(int index) => min(step, frames - index * step);
  @override
  int duration(int index) =>
      index == count - 1 ? durationMs - index * stepMs : stepMs;

  // Only parse our own FFmpeg output with empty_moov, default_base_moof
  // and one fragment. Never search arbitrary packet data for box names.
  @override
  MovieWindow fragment(int index, Uint8List input) {
    _require(index >= 0 && index < count && input.length <= MovieLayout.limit);
    final data = ByteData.sublistView(input);
    final top = _boxes(data, 0, input.length).toList();
    _require(
      top.length == 4 &&
          top[0].type == 'ftyp' &&
          top[1].type == 'moov' &&
          top[2].type == 'moof' &&
          top[3].type == 'mdat',
    );
    final moof = top[2];
    final trafs = moof.children('traf');
    _require(trafs.length == (audio ? 2 : 1));
    final video = trafs.first;
    final run = video.child('trun');
    final flags = run.word(8);
    final n = _pictures(index);
    _require(run.word(12) == n && flags & 1 != 0 && flags & ~0xf05 == 0);
    final defaults = video.child('tfhd');
    _require(defaults.word(8) & 0x20000 != 0 && defaults.word(12) == 1);
    final output = MovieWindow._(min(_stride, _mediaBytes - index * _stride));
    var cursor = flags & 4 != 0 ? 24 : 20;
    var pos = moof.start + run.word(16);
    _require(pos == top[3].start + 8);
    for (var i = 0; i < n; i++) {
      if (flags & 256 != 0) cursor += 4;
      final int size;
      if (flags & 512 != 0) {
        size = run.word(cursor);
        cursor += 4;
      } else {
        _require(defaults.word(8) & 0x18 == 0x18);
        size = defaults.word(20);
      }
      if (flags & 1024 != 0) cursor += 4;
      if (flags & 2048 != 0) cursor += 4;
      _require(size > 0 && size <= _packet - 4 && pos + size <= input.length);
      final start = i * _packet + (i ~/ _group) * _pcmPerGroup;
      output._add(start, input, pos, size);
      output._add(start + size, _padding, 0, _packet - size);
      pos += size;
    }
    _require(cursor == run.size);
    if (audio) {
      final sound = trafs.last;
      _require(
        sound.child('tfhd').word(12) == 2 &&
            moof.start + sound.child('trun').word(16) == pos,
      );
      final pcm = output.length - n * _packet;
      // The last window is rounded to milliseconds. Allow half a ms.
      _require((input.length - pos - pcm).abs() <= 24 * 4);
      for (var i = 0; i < n; i += _group) {
        final start =
            (i ~/ _group) * _groupBytes + min(n - i, _group) * _packet;
        final amount = min(
          _pcmPerGroup,
          min(output.length - start, input.length - pos),
        );
        output._add(start, input, pos, amount);
        pos += amount;
      }
    } else {
      _require(pos == input.length);
    }
    // A backwards seek can regenerate window zero after cache eviction.
    if (!_indexed) {
      _require(index == 0);
      header = _header(top[1]);
      _indexed = true;
    }
    return output;
  }

  Uint8List _header(_Box movie) {
    final tracks = movie.children('trak');
    _require(tracks.length == (audio ? 2 : 1) && movie.size <= 64000);
    final b = _Writer(65536 + _groups * 16 + count * 4);
    b.box(
      'ftyp',
      () => b.words([0x69736f6d, 512, 0x69736f6d, 0x69736f32, 0x6d703431]),
    );
    final offsets = <int>[];
    b.box('moov', () {
      final mvhd = movie.child('mvhd');
      _require(mvhd.word(8) == 0 && mvhd.word(20) == 1000);
      mvhd.put(24, durationMs);
      b.copy(mvhd);
      for (final (i, track) in tracks.indexed) {
        final video = i == 0;
        final units = video ? frames : _pcmSamples;
        final normal = video ? _group : _pcmPerGroup ~/ 4;
        final last = units - normal * (_groups - 1);
        final tkhd = track.child('tkhd');
        final media = track.child('mdia');
        final mdhd = media.child('mdhd');
        final info = media.child('minf');
        final stsd = info.child('stbl').child('stsd');
        _require(
          tkhd.word(8) >> 24 == 0 &&
              mdhd.word(8) == 0 &&
              stsd.word(12) == 1 &&
              stsd.word(20) == (video ? 0x6d703476 : 0x736f7774),
        ); // mp4v, sowt
        tkhd.put(28, durationMs);
        mdhd.put(20, video ? fps : _rate);
        mdhd.put(24, units);
        b.box('trak', () {
          b.copy(tkhd);
          b.box('mdia', () {
            b.copy(mdhd);
            b.copy(media.child('hdlr'));
            b.box('minf', () {
              for (final box in info.all) {
                if (box.type != 'stbl') b.copy(box);
              }
              b.box('stbl', () {
                b.copy(stsd);
                b.box('stts', () => b.words([0, 1, units, 1]));
                b.box('stsc', () {
                  if (_groups == 1 || last == normal) {
                    b.words([0, 1, 1, last, 1]);
                  } else {
                    b.words([0, 2, 1, normal, 1, _groups, last, 1]);
                  }
                });
                b.box('stsz', () => b.words([0, video ? _packet : 4, units]));
                if (video) {
                  b.box('stss', () {
                    b.words([0, count]);
                    for (var k = 0; k < count; k++) {
                      b.u32(1 + k * step);
                    }
                  });
                }
                b.box('co64', () {
                  b.words([0, _groups]);
                  offsets.add(b.pos);
                  b.pos += _groups * 8;
                });
              });
            });
          });
        });
      }
    });
    b.u32(1);
    b.u32(0x6d646174); // mdat, extended size
    b.data.setUint64(b.pos, _mediaBytes + 16);
    b.pos += 8;
    for (final (track, start) in offsets.indexed) {
      for (var k = 0; k < _groups; k++) {
        final pictures = min(_group, frames - k * _group);
        b.data.setUint64(
          start + 8 * k,
          b.pos + k * _groupBytes + (track == 0 ? 0 : pictures * _packet),
        );
      }
    }
    return Uint8List.fromList(Uint8List.sublistView(b.data, 0, b.pos));
  }
}

class _Writer {
  _Writer(int size) : data = ByteData(size);
  final ByteData data;
  int pos = 0;
  void u32(int n) {
    data.setUint32(pos, n);
    pos += 4;
  }

  void words(List<int> list) => list.forEach(u32);
  void box(String name, void Function() body) {
    final start = pos;
    u32(0);
    Uint8List.sublistView(data, pos, pos + 4).setAll(0, name.codeUnits);
    pos += 4;
    body();
    data.setUint32(start, pos - start);
  }

  void copy(_Box box) {
    Uint8List.sublistView(data, pos, pos + box.size).setAll(
      0,
      Uint8List.sublistView(box.data, box.start, box.start + box.size),
    );
    pos += box.size;
  }
}

void _require(bool ok) {
  if (!ok) throw const FormatException('Invalid movie fragment');
}

Iterable<_Box> _boxes(ByteData data, int at, int end) sync* {
  var visited = 0;
  while (at < end) {
    _require(at + 8 <= end && ++visited <= 64);
    final size = data.getUint32(at);
    _require(size >= 8 && at + size <= end);
    final type = String.fromCharCodes(
      Uint8List.sublistView(data, at + 4, at + 8),
    );
    yield _Box(data, at, size, type);
    at += size;
  }
}

class _Box {
  _Box(this.data, this.start, this.size, this.type);
  final ByteData data;
  final int start, size;
  final String type;
  Iterable<_Box> get all => _boxes(data, start + 8, start + size);
  List<_Box> children(String name) =>
      all.where((box) => box.type == name).toList();
  _Box child(String name) {
    final matches = children(name);
    _require(matches.length == 1);
    return matches.single;
  }

  int word(int offset) {
    _require(offset + 4 <= size);
    return data.getUint32(start + offset);
  }

  void put(int offset, int value) {
    _require(offset + 4 <= size && value >= 0 && value <= 0xffffffff);
    data.setUint32(start + offset, value);
  }
}
