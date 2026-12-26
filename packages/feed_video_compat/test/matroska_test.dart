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
  int first = 0,
  int second = 40,
  int lace = 4,
  int channels = 0xe1,
  bool uhd = false,
  List<int>? aac,
  String? externalAudio,
  bool currentRecord = false,
  int periodNs = 40000000,
}) {
  List<int> track(int id, String codec, List<int> tags) => _element(0xae, [
    ..._element(0xd7, [id]),
    ..._element(0x86, ascii.encode(codec)),
    ...tags,
  ]);
  final config = Uint8List(23)
    ..[0] = currentRecord ? 1 : 0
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
          ..._element(
            0x23e383,
            (ByteData(4)..setUint32(0, periodNs)).buffer.asUint8List(),
          ),
          ..._element(0xe0, [
            ..._element(0xb0, uhd ? [15, 0] : [64]),
            ..._element(0xba, uhd ? [8, 112] : [32]),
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
        ...track(
          2,
          externalAudio ?? (aac == null ? 'A_AC3' : 'A_AAC'),
          aac == null ? [] : _element(0x63a2, [0x11, 0xb0]),
        ),
        ...track(3, 'S_TEXT/UTF8', []),
      ]),
      ..._element(0x1f43b675, [
        ..._element(0xe7, [0]),
        ..._element(0xa3, [129, 0, first, 128, ...picture]),
        ..._element(0xa3, [129, 0, second, 0, ...picture]),
        ..._element(0xa3, [
          130,
          0,
          0,
          lace,
          if (aac != null) ...aac else ...[2, ...packet, ...packet, ...packet],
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
    'large media skips a sparse block during indexing and keeps later offsets',
    () async {
      const skip = 513 * 1024 * 1024;
      final input = _movie(aac: [1, 2], lace: 0);
      // The fixture starts with a six-byte EBML header and a six-byte
      // Segment prefix. Insert an EBML Void without writing its payload.
      final payload = input.sublist(12);
      List<int> size(int n) => [
        8,
        ...(ByteData(4)..setUint32(0, n)).buffer.asUint8List(),
      ];
      final handle = await file.open(mode: FileMode.write);
      try {
        await handle.writeFrom([
          ...input.take(10),
          ...size(payload.length + skip + 6),
          0xec,
          ...size(skip),
        ]);
        await handle.setPosition(await handle.position() + skip);
        await handle.writeFrom(payload);
      } finally {
        await handle.close();
      }
      final movie = await open();
      addTearDown(movie.close);
      expect(movie.indexedBytes, lessThan(10000));
      expect(movie.pictures, 2);
      expect(movie.read(movie.length - 8, 8), [0, 0, 0, 2, 38, 1, 1, 2]);
    },
    skip: Platform.isWindows,
  );
  test(
    'level-zero UHD60 with laced AAC keeps exact compressed access units',
    () async {
      const payload = [11, 12, 13, 14, 15, 16, 17, 18, 19];
      for (final (lace, prefix) in [
        (0, <int>[]),
        (2, [2, 2, 4]), // Xiph: 2 + 4 + 3
        (4, [2]), // fixed: 3 + 3 + 3
        (6, [2, 0x82, 0xc1]), // EBML: 2, delta +2, remainder
      ]) {
        await file.writeAsBytes(
          _movie(
            uhd: true,
            periodNs: 16666666,
            second: 17,
            lace: lace,
            aac: [...prefix, ...payload],
          ),
        );
        final movie = await open(pixels: 3840 * 2160);
        try {
          final data = movie.read(0, movie.length);
          final header = latin1.decode(data);
          expect(data[header.indexOf('hvcC') + 16], 153);
          expect(header, contains('mp4a'));
          expect(header, contains('esds'));
          expect(header, isNot(contains('sowt')));
          expect(
            movie.read(movie.length - payload.length, payload.length),
            payload,
          );
          expect(movie.decodedPackets, 0);
          final sizes = header.lastIndexOf('stsz', header.indexOf('tx3g')) + 12;
          final words = ByteData.sublistView(data);
          expect(words.getUint32(sizes), lace == 0 ? 1 : 3);
          if (lace != 0) {
            expect(words.getUint32(sizes + 4), lace == 4 ? 3 : 2);
            expect(words.getUint32(sizes + 8), lace == 4 ? 3 : 4);
            expect(words.getUint32(sizes + 12), 3);
          }
        } finally {
          movie.close();
        }
      }
    },
  );
  test(
    'fractional HEVC rate is preserved and invalid lacing is rejected',
    () async {
      await file.writeAsBytes(
        _movie(periodNs: 33366700, second: 33, lace: 0, aac: [1, 2]),
      );
      final movie = await open();
      final bytes = movie.read(0, movie.length);
      final text = latin1.decode(bytes);
      final data = ByteData.sublistView(bytes);
      expect(data.getUint32(text.indexOf('mdhd') + 16), 30000);
      expect(data.getUint32(text.indexOf('stts') + 16), 1001);
      movie.close();
      for (final (lace, packets) in [
        (2, [2, 20, 10]),
        (4, [2, 1, 2]),
        (6, [2, 0x81, 0xbc, 1, 2, 3]),
      ]) {
        await file.writeAsBytes(_movie(lace: lace, aac: packets));
        await expectLater(open(), throwsFormatException);
      }
    },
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
    'early audio stays on the original clock before the first picture',
    () async {
      await file.writeAsBytes(
        _movie(first: 84, second: 124, lace: 0, aac: [1, 2]),
      );
      final movie = await open();
      addTearDown(movie.close);
      final bytes = movie.read(0, movie.length);
      final text = latin1.decode(bytes);
      final data = ByteData.sublistView(bytes);
      final edit = text.indexOf('elst');
      expect(data.getUint32(text.indexOf('mvhd') + 20), 164);
      expect(data.getUint32(text.indexOf('tkhd') + 24), 164);
      expect(data.getUint32(edit + 8), 2);
      expect(data.getUint32(edit + 12), 84);
      expect(data.getInt32(edit + 16), -1);
      expect(data.getUint32(edit + 24), 80);
      expect(movie.soundBytes, 0);
    },
  );
  test(
    'irregular picture times retain the source and reserve only the matching PCM duration',
    () async {
      for (final audio in ['A_OPUS', 'A_DTS', 'A_FLAC']) {
        final input = _movie(
          level: 120,
          currentRecord: true,
          second: 65,
          externalAudio: audio,
        );
        await file.writeAsBytes(input);
        final movie = await open();
        addTearDown(movie.close);
        expect(movie.decodedPackets, 0);
        expect(movie.soundBytes, (65 + 40) * 192);
        final end = movie.length - movie.soundBytes;
        final bytes = movie.read(0, end);
        final text = latin1.decode(bytes);
        expect(text, contains('sowt'));
        expect(text, contains('tx3g'));
        final data = ByteData.sublistView(bytes);
        expect(data.getUint32(text.indexOf('stts') + 16), 65);
        expect(
          data.getUint32(text.indexOf('stco', text.indexOf('sowt')) + 12),
          end,
        );
        expect(movie.read(end - 6, 6), [0, 0, 0, 2, 38, 1]);
        expect(() => movie.read(end, 1), throwsFormatException);
        expect(await file.readAsBytes(), input);
      }
    },
  );
  test(
    'other layouts and truncated inputs stay on the existing recovery path',
    () async {
      for (final bytes in [
        _movie(level: 120),
        _movie(second: 0),
        _movie(lace: 6),
        _movie(channels: 0x60), // 3/0 without LFE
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
