import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feed_video_compat/src/ac3.dart';
import 'package:feed_video_compat/src/movie_fragments.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _word(int value) =>
    (ByteData(4)..setUint32(0, value)).buffer.asUint8List();

List<int> _box(String type, List<int> payload) => [
  ..._word(payload.length + 8),
  ...ascii.encode(type),
  ...payload,
];

class _Wave implements FeedMovieStream {
  _Wave([int ms = 4000]) : length = MovieSound(ms).length;
  @override
  final int length;
  bool closed = false;
  final offsets = <int>[];
  @override
  Future<Uint8List?> read(int offset, int count) async {
    offsets.add(offset);
    if (closed || offset < 44 || offset + count > length) return null;
    return Uint8List(count)..fillRange(0, count, 73);
  }

  @override
  void close() => closed = true;
}

// One independent one-fps picture, without sound. Stub the metadata fields
// used by the index so a device library is not needed for range tests.
Uint8List _fragment(int value) {
  final moov = _box('moov', [
    ..._box('mvhd', [...List.filled(12, 0), ..._word(1000), ..._word(0)]),
    ..._box('trak', [
      ..._box('tkhd', List.filled(24, 0)),
      ..._box('mdia', [
        ..._box('mdhd', List.filled(20, 0)),
        ..._box('hdlr', []),
        ..._box(
          'minf',
          _box(
            'stbl',
            _box('stsd', [..._word(0), ..._word(1), ..._box('mp4v', [])]),
          ),
        ),
      ]),
    ]),
  ]);
  List<int> moof(int offset) => _box(
    'moof',
    _box('traf', [
      ..._box('tfhd', [..._word(0x20000), ..._word(1)]),
      ..._box('trun', [
        ..._word(0x201),
        ..._word(1),
        ..._word(offset),
        ..._word(5),
      ]),
    ]),
  );
  return Uint8List.fromList([
    ..._box('ftyp', []),
    ...moov,
    ...moof(moof(0).length + 8),
    ..._box('mdat', [0, 0, 1, 0xb6, value]),
  ]);
}

void main() {
  test(
    'a regenerated first window keeps the header and seek offsets identical',
    () async {
      final layout = MovieFragments(2000, fps: 1, audio: false);
      layout.fragment(0, _fragment(1));
      final header = layout.header;
      final bytes = ByteData.sublistView(header);
      final offsets = latin1.decode(header).indexOf('co64') + 12;
      final start = bytes.getUint64(offsets);
      final next = bytes.getUint64(offsets + 8);
      expect(start, header.length);
      expect(layout.length, start + 2 * (next - start));
      final calls = <int>[];
      Future<MovieWindow> fetch(int index) async {
        calls.add(index);
        return layout.fragment(index, _fragment(index + 1));
      }

      final picture = [0, 0, 1, 0xb6, 1, 0, 0, 1, 0xb2, 255];
      expect(await layout.read(start, 10, fetch), picture);
      expect(await layout.read(next - 2, 7, fetch), [
        255,
        255,
        0,
        0,
        1,
        0xb6,
        2,
      ]);
      expect(await layout.read(start, 10, fetch), picture);
      expect(calls, [0, 0, 1, 0]);
      expect(layout.header, same(header));
      final malformed = _fragment(2);
      final run = latin1.decode(malformed).indexOf('trun');
      malformed.setAll(run + 16, _word(100000));
      expect(() => layout.fragment(1, malformed), throwsFormatException);
    },
  );

  test('WAV reads map byte ranges to the requested seconds only', () async {
    final layout = MovieSound(37500);
    expect(layout.length, 44 + 37500 * 192);
    final calls = <int>[];
    Future<MovieWindow> fetch(int index) async {
      calls.add(index);
      final size = layout.duration(index) * 192;
      return layout.fragment(index, Uint8List(size)..fillRange(0, size, index));
    }

    final header = await layout.read(0, 44, fetch);
    expect(calls, isEmpty);
    expect(ascii.decode(header.sublist(0, 4)), 'RIFF');
    final data = ByteData.sublistView(header);
    expect(data.getUint32(24, Endian.little), 48000);
    expect(data.getUint32(40, Endian.little), layout.length - 44);
    expect(await layout.read(44 + 9000 * 192 - 2, 4, fetch), [2, 2, 3, 3]);
    expect(await layout.read(layout.length - 2, 2, fetch), [12, 12]);
    expect(calls, [2, 3, 12]);
    expect(() => MovieSound(43200000), throwsFormatException);
    await expectLater(layout.read(-1, 2, fetch), throwsFormatException);
    await expectLater(layout.read(0, 262145, fetch), throwsFormatException);
    await expectLater(
      layout.read(layout.length, 1, fetch),
      throwsFormatException,
    );
    expect(calls, [2, 3, 12]);
  });

  test(
    'video timestamps and last fragment are bounded without scanning earlier pictures',
    () {
      final layout = MovieFragments(37724, fps: 25, audio: true);
      expect(layout.count, 19);
      expect(layout.frames, 943);
      expect(layout.duration(18), 1720);
      expect(layout.duration(8), 2000);
      expect(() => layout.fragment(0, Uint8List(0)), throwsFormatException);
      expect(() => layout.fragment(0, Uint8List(16)), throwsFormatException);
      expect(() => layout.fragment(19, Uint8List(16)), throwsFormatException);
      expect(
        () => MovieFragments(4000, fps: 60, audio: false),
        throwsFormatException,
      );
      expect(
        () => MovieFragments(0, fps: 30, audio: false),
        throwsFormatException,
      );
    },
  );

  test(
    'AC-3 and enhanced AC-3 require matching independent six-block layouts',
    () {
      Uint8List packet(int rate, int mode, int flags) =>
          Uint8List.fromList([0x0b, 0x77, 0, 0, rate, mode, flags]);
      expect(ac3Layout(packet(0, 0x40, 0xe1), enhanced: false), (
        rate: 48000,
        channels: 6,
      ));
      expect(ac3Layout(packet(0x40, 0x40, 0x40), enhanced: false), (
        rate: 44100,
        channels: 2,
      ));
      expect(ac3Layout(packet(0x72, 0x87, 0), enhanced: true), (
        rate: 44100,
        channels: 1,
      ));
      expect(ac3Layout(packet(0x3f, 0x87, 0), enhanced: true), (
        rate: 48000,
        channels: 6,
      ));
      expect(
        () => ac3Layout(packet(0x1f, 0x87, 0), enhanced: true),
        throwsFormatException,
      );
      expect(
        () => ac3Layout(packet(0x3f, 0x87, 0), enhanced: false),
        throwsFormatException,
      );
      expect(
        () => ac3Layout(packet(0, 0x40, 0x60), enhanced: false),
        throwsFormatException,
      );
      expect(
        () => ac3Layout(Uint8List(3), enhanced: true),
        throwsFormatException,
      );
    },
  );

  group('local MP4 sample labels', () {
    late Directory directory;
    late File movie;
    late Uint8List original;
    late int video, audio;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('movie-label-test-');
      movie = File('${directory.path}/movie.mp4');
      original = await File('../../example/assets/portrait.mp4').readAsBytes();
      final text = latin1.decode(original);
      video = text.indexOf('avc1', text.indexOf('stsd'));
      audio = text.indexOf('mp4a', text.indexOf('stsd'));
      expect(video, greaterThan(0));
      expect(audio, greaterThan(video));
    });
    tearDown(() => directory.delete(recursive: true));

    test(
      'omitted MPEG audio or DTS keeps the video and maps only PCM requests',
      () async {
        final config = latin1.decode(original).indexOf('esds', audio);
        expect(original[config + 21], 0x40);
        for (final type in [0x6b, 0xa9]) {
          final source = Uint8List.fromList(original)..[config + 21] = type;
          await movie.writeAsBytes(source);
          final wav = _Wave();
          final view = (await MovieLabels.inspect(
            movie,
            source.length,
            missingAudio: true,
            openSound: () async => wav,
          ))!;
          expect(view.length, source.length + 8 + 4000 * 192);
          final head = (await view.read(0, 4900))!;
          final text = latin1.decode(head);
          expect(text.indexOf('avc1', text.indexOf('stsd')), video);
          expect(text, contains('sowt'));
          final base = text.indexOf('co64') + 12;
          expect(
            ByteData.sublistView(head).getUint64(base + 8),
            source.length + 8 + 192000,
          );
          expect(await view.read(80000, 230), source.sublist(80000, 80230));
          expect(wav.offsets, isEmpty);
          expect(await view.read(source.length - 2, 12), [
            ...source.sublist(source.length - 2),
            ..._word(8 + 4000 * 192),
            ...ascii.encode('mdat'),
            73,
            73,
          ]);
          expect(await view.read(view.length - 1, 1), [73]);
          expect(wav.offsets, [44, wav.length - 1]);
          view.close();
          expect(wav.closed, isTrue);
          expect(await view.read(view.length - 1, 1), isNull);
          expect(await movie.readAsBytes(), source);
        }
      },
    );

    test(
      'omitted sound requires verified metadata and a matching duration',
      () async {
        final config = latin1.decode(original).indexOf('esds', audio);
        final wav = _Wave(6000);
        for (final type in [0x40, 0xff, 0xa9]) {
          await movie.writeAsBytes(
            Uint8List.fromList(original)..[config + 21] = type,
          );
          expect(
            await MovieLabels.inspect(
              movie,
              original.length,
              missingAudio: true,
              openSound: () async => wav,
            ),
            isNull,
          );
          expect(wav.closed, type == 0xa9);
        }
      },
    );

    test(
      'unknown sample labels are overlaid without touching payload or original',
      () async {
        final bad = Uint8List.fromList(original)
          ..setAll(video, ascii.encode('badV'))
          ..setAll(audio, ascii.encode('badA'));
        await movie.writeAsBytes(bad);
        final view = (await MovieLabels.inspect(movie, bad.length))!;
        addTearDown(view.close);
        expect(view.length, original.length);
        for (final at in [audio, video, audio + 2, video - 16, 10000, 0]) {
          expect(await view.read(at, 33), original.sublist(at, at + 33));
        }
        expect(await view.read(-1, 4), isNull);
        expect(await view.read(0, 262145), isNull);
        expect(await movie.readAsBytes(), bad);
        await movie.writeAsBytes([1], mode: FileMode.append);
        expect(await view.read(video, 4), isNull);
        view.close();
        expect(await view.read(0, 2), isNull);
      },
    );

    test(
      'valid, protected and malformed files never receive a speculative repair',
      () async {
        for (final tag in ['avc1', 'avc3', 'encv']) {
          await movie.writeAsBytes(
            Uint8List.fromList(original)..setAll(video, ascii.encode(tag)),
          );
          expect(await MovieLabels.inspect(movie, original.length), isNull);
        }
        final bad = Uint8List.fromList(original)
          ..setAll(video, ascii.encode('badV'));
        final config = latin1.decode(bad).indexOf('avcC', video) + 4;
        for (final offset in [5, 8]) {
          // Remove the SPS count or change its NAL type.
          await movie.writeAsBytes(
            Uint8List.fromList(bad)..[config + offset] = 0,
          );
          expect(await MovieLabels.inspect(movie, bad.length), isNull);
        }
        await movie.writeAsBytes(bad);
        expect(
          await MovieLabels.inspect(movie, original.length, maxSeconds: 1),
          isNull,
        );
        expect(
          await MovieLabels.inspect(movie, original.length, maxPixels: 8),
          isNull,
        );
        expect(
          await MovieLabels.inspect(movie, original.length, missingAudio: true),
          isNull,
        );
        expect(await MovieLabels.inspect(movie, original.length - 1), isNull);
        await movie.writeAsBytes(bad.sublist(0, 512));
        expect(await MovieLabels.inspect(movie, original.length), isNull);
        await movie.writeAsBytes(bad..fillRange(video - 4, video, 0));
        expect(await MovieLabels.inspect(movie, original.length), isNull);
      },
    );

    test(
      'Apple HEVC label repair requires all three out-of-band parameter sets',
      () async {
        for (final complete in [false, true]) {
          final init = Uint8List(23)
            ..[0] = 1
            ..[12] = 153
            ..[22] = complete ? 3 : 2;
          final config = _box('hvcC', [
            ...init,
            for (final type in [32, 33, if (complete) 34]) ...[
              type,
              0,
              1,
              0,
              2,
              type << 1,
              1,
            ],
          ]);
          final sample = _box('hev1', [...List.filled(78, 0), ...config]);
          final media = _box('mdia', [
            ..._box('hdlr', [...List.filled(8, 0), ...ascii.encode('vide')]),
            ..._box(
              'minf',
              _box('stbl', _box('stsd', [..._word(0), ..._word(1), ...sample])),
            ),
          ]);
          final input = [
            ..._box('ftyp', List.filled(8, 0)),
            ..._box('moov', _box('trak', media)),
          ];
          await movie.writeAsBytes(input);
          expect(await MovieLabels.inspect(movie, input.length), isNull);
          final view = await MovieLabels.inspect(
            movie,
            input.length,
            preferHvc1: true,
          );
          if (!complete) {
            expect(view, isNull);
          } else {
            final bytes = (await view!.read(0, view.length))!;
            final text = latin1.decode(bytes);
            expect(text, contains('hvc1'));
            final arrays = text.indexOf('hvcC') + 4 + 23;
            for (var i = 0; i < 3; i++) {
              expect(bytes[arrays + i * 7], 0x80 + 32 + i);
            }
            view.close();
          }
          expect(await movie.readAsBytes(), input);
        }
      },
    );
  });
}
