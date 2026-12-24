import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feed_video_compat/src/matroska.dart';
import 'package:flutter_test/flutter_test.dart';

// Structural fixture only. No native audio or video decoder is needed to
// validate the index, timestamp tables, range boundaries or admission.
List<int> _element(int id, List<int> data) => [
  if (id > 0xffffff) id >> 24,
  if (id > 0xffff) (id >> 16) & 255,
  if (id > 0xff) (id >> 8) & 255,
  id & 255,
  0x40 | (data.length >> 8),
  data.length & 255,
  ...data,
];

List<int> _movie({
  int level = 0,
  int second = 40,
  int lace = 4,
  int channels = 0xe1,
}) {
  List<int> track(int id, String codec, List<int> tags) => _element(0xae, [
    ..._element(0xd7, [id]),
    ..._element(0x86, ascii.encode(codec)),
    ...tags,
  ]);
  final config = Uint8List(23)
    ..[1] = 1
    ..[12] = level
    ..[16] = 1
    ..[21] = 3
    ..[22] = 3;
  final packet = [0x0b, 0x77, 0, 0, 0, 0x40, channels, ...List.filled(121, 0)];
  final picture = [0, 0, 0, 2, 38, 1];
  return [
    ..._element(0x1a45dfa3, []),
    ..._element(0x18538067, [
      ..._element(0x1654ae6b, [
        ...track(1, 'V_MPEGH/ISO/HEVC', [
          ..._element(0x23e383, [2, 98, 90, 0]),
          ..._element(0xe0, [
            ..._element(0xb0, [64]),
            ..._element(0xba, [32]),
          ]),
          ..._element(0x63a2, [
            ...config,
            for (final type in [32, 33, 34]) ...[
              type,
              0,
              1,
              0,
              18,
              type * 2,
              ...List.filled(13, 1),
              0,
              1,
              1,
              0,
            ],
          ]),
        ]),
        ...track(2, 'A_AC3', []),
        ...track(3, 'S_TEXT/UTF8', []),
      ]),
      ..._element(0x1f43b675, [
        ..._element(0xe7, [0]),
        ..._element(0xa3, [129, 0, 0, 128, ...picture]),
        ..._element(0xa3, [129, 0, second, 0, ...picture]),
        ..._element(0xa3, [
          130,
          0,
          0,
          lace,
          2,
          ...packet,
          ...packet,
          ...packet,
        ]),
        ..._element(0xa0, [
          ..._element(0xa1, [131, 0, 0, 0, ...ascii.encode('Cue')]),
          ..._element(0x9b, [60]),
        ]),
      ]),
    ]),
  ];
}

void main() {
  late Directory dir;
  late File file;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('movie-index-');
    file = File('${dir.path}/source.mkv');
  });
  tearDown(() => dir.delete(recursive: true));
  Future<MatroskaMovie> open({int pixels = 2048}) => MatroskaMovie.open(
    file,
    maxSeconds: 1,
    maxPixels: pixels,
    cancelled: () => false,
  );
  test(
    'index exposes seekable hvc1, PCM and timed text without decoding sound',
    () async {
      final input = _movie();
      await file.writeAsBytes(input);
      final movie = await open();
      addTearDown(movie.close);
      expect(movie.pictures, 2);
      expect(movie.subtitles, 1);
      final start = movie.length - 3 * 6144 - 12;
      final header = movie.read(0, start);
      final data = latin1.decode(header);
      for (final atom in [
        'ftyp',
        'moov',
        'hvc1',
        'sowt',
        'tx3g',
        'mdat',
        'Cue',
      ]) {
        expect(data, contains(atom));
      }
      final hvcc = data.indexOf('hvcC') + 4;
      expect(header[hvcc], 1);
      expect(header[hvcc + 12], 120);
      final offsets = data.indexOf('stco') + 12;
      expect(ByteData.sublistView(header).getUint32(offsets), start);
      expect(movie.read(start + 6, 6), [0, 0, 0, 2, 38, 1]);
      expect(movie.read(start + 4, 6), [38, 1, 0, 0, 0, 2]);
      expect(movie.decodedPackets, 0);
      expect(() => movie.read(movie.length, 1), throwsFormatException);
      expect(() => movie.read(-1, 1), throwsFormatException);
      movie.close();
      expect(() => movie.read(0, 1), throwsFormatException);
      expect(await file.readAsBytes(), input);
    },
  );
  test(
    'other layouts and truncated inputs stay on the existing recovery path',
    () async {
      for (final bytes in [
        _movie(level: 120),
        _movie(second: 0),
        _movie(lace: 6),
        _movie(channels: 0x40),
        _movie()..removeLast(),
        [0, 1, 2, 3],
      ]) {
        await file.writeAsBytes(bytes);
        await expectLater(open(), throwsFormatException);
      }
      await file.writeAsBytes(_movie());
      await expectLater(open(pixels: 2047), throwsFormatException);
    },
  );
}
