import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support.dart';

// Only the bundled fixture's ordinary 32-bit boxes are needed here.
int _box(ByteData data, String name, {int? parent}) {
  final end = parent == null
      ? data.lengthInBytes
      : parent + data.getUint32(parent);
  var at = parent == null ? 0 : parent + 8;
  while (at + 8 <= end) {
    final length = data.getUint32(at);
    expect(length, inInclusiveRange(8, end - at));
    final type = String.fromCharCodes(
      Uint8List.sublistView(data, at + 4, at + 8),
    );
    if (type == name) return at;
    at += length;
  }
  fail('Missing $name in test fixture');
}

// Move the shared timing and flags into trex. A free box fills the space
// vacated by the three tfhd fields so all sample offsets stay unchanged.
void _inheritTiming(ByteData init, ByteData part) {
  final mvex = _box(init, 'mvex', parent: _box(init, 'moov'));
  final trex = _box(init, 'trex', parent: mvex);
  final traf = _box(part, 'traf', parent: _box(part, 'moof'));
  final tfhd = _box(part, 'tfhd', parent: traf);
  final trun = _box(part, 'trun', parent: traf);
  expect(part.getUint32(tfhd), 28);
  expect(part.getUint32(tfhd + 8), 0x20038);
  expect(part.getUint32(tfhd + 12), init.getUint32(trex + 12));
  expect(part.getUint32(trun + 8), 0x205); // Each size is explicit.
  init.setUint32(trex + 20, part.getUint32(tfhd + 16));
  init.setUint32(trex + 28, part.getUint32(tfhd + 24));
  part.setUint32(tfhd, 16);
  part.setUint32(tfhd + 8, 0x20000);
  part.setUint32(tfhd + 16, 12);
  part.setUint32(tfhd + 20, 0x66726565); // free
  part.setUint32(tfhd + 24, 0);
}

// Reuse the bundled H.264 fragments without their streaming segment indexes.
// This matches a local recording closed before the final seek table was written.
Future<File> _recording(Directory folder) async {
  final file = File('${folder.path}/recording.mp4');
  final bytes = BytesBuilder(copy: false);
  Future<ByteData> copy(String asset) async => ByteData.sublistView(
    Uint8List.sublistView(await rootBundle.load(asset)).sublist(0),
  );
  final init = await copy('assets/cmaf-init.mp4');
  for (var i = 1; i <= 3; i++) {
    final part = await copy('assets/cmaf-$i.m4s');
    // Exercise both inherited and explicit timing on the same timeline.
    if (i != 2) _inheritTiming(init, part);
    if (i == 1) bytes.add(Uint8List.sublistView(init));
    final view = Uint8List.sublistView(part);
    var offset = 0;
    while (offset < view.length) {
      final length = part.getUint32(offset);
      final type = String.fromCharCodes(view, offset + 4, offset + 8);
      expect(length, inInclusiveRange(8, view.length - offset));
      if (type == 'moof' || type == 'mdat') {
        bytes.add(Uint8List.sublistView(view, offset, offset + length));
      }
      offset += length;
    }
  }
  return file.writeAsBytes(bytes.takeBytes());
}

Future<Uint8List> _preview(FeedPlayerController player, int ms) async {
  final bytes = await player.thumbnailAt(
    Duration(milliseconds: ms),
    maxSize: 160,
  );
  expect(bytes, isNotNull, reason: 'Expected a preview at $ms ms');
  final codec = await ui.instantiateImageCodec(
    bytes!,
    targetWidth: 80,
    targetHeight: 45,
  );
  final image = (await codec.getNextFrame()).image;
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    return Uint8List.sublistView(data!);
  } finally {
    image.dispose();
    codec.dispose();
  }
}

int _difference(Uint8List a, Uint8List b) {
  var error = 0;
  for (var i = 0; i < a.length; i++) {
    error += (a[i] - b[i]).abs();
  }
  return error;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('seek and reopen an unindexed local fragmented MP4', (t) async {
    final folder = await Directory.systemTemp.createTemp('seek-fixture-');
    addTearDown(() => folder.delete(recursive: true));
    final file = await _recording(folder);
    final original = await file.readAsBytes();
    final p = FeedPlayerController(
      videos: [
        FeedVideo(id: 'recording', uri: file.uri),
        FeedVideo.asset('reference', 'assets/landscape.mp4'),
      ],
      mode: FeedPlaybackMode.movie,
      collectDiagnostics: true,
      loop: false,
    );
    addTearDown(p.dispose);
    await t.pumpWidget(surface(p));
    p.select(0);
    await moving(t, p, 0);
    expect(p.value.isSeekable, isTrue);
    expect(p.playbackDiagnostics, contains('index=rebuilt'));
    expect(p.playbackDiagnostics, contains('durationSource=trex'));
    expect(p.value.duration.inMilliseconds, closeTo(3000, 50));
    p.pause();
    await waitFor(t, p, (s) => s.phase == FeedPhase.paused);
    const times = [2430, 470, 1630];
    final pictures = <int, Uint8List>{};
    for (final target in times) {
      final position = await p.readPosition();
      expect(position, isNotNull);
      pictures[target] = await _preview(p, target);
      expect(await p.readPosition(), position);
      final frames = p.value.renderedFrames;
      p.seekTo(Duration(milliseconds: target));
      await waitFor(
        t,
        p,
        (s) =>
            s.isSeekable &&
            s.hasFrame &&
            s.renderedFrames > frames &&
            (s.position.inMilliseconds - target).abs() < 80,
      );
      expect(p.value.usedAlternative, isFalse);
      expect(p.value.playerCount, 1);
    }
    final bookmark = p.value.position;
    p.stop();
    p.select(0, initialPosition: bookmark, autoplay: false);
    await waitFor(t, p, (s) => s.hasFrame && s.phase == FeedPhase.paused);
    expect(
      p.value.position.inMilliseconds,
      closeTo(bookmark.inMilliseconds, 80),
    );
    expect(p.value.isSeekable, isTrue);
    expect(p.value.usedAlternative, isFalse);
    expect(p.value.playerCount, 1);
    // The bundled CMAF fragments contain the same samples as landscape.mp4.
    // Compare decoded pictures, not JPEG bytes, across the two extractors.
    p.select(1, autoplay: false);
    await waitFor(
      t,
      p,
      (s) => s.index == 1 && s.hasFrame && s.phase == FeedPhase.paused,
    );
    for (final ms in times) {
      final reference = await _preview(p, ms);
      final match = _difference(reference, pictures[ms]!);
      for (final other in times.where((time) => time != ms)) {
        expect(
          match,
          lessThan(_difference(reference, pictures[other]!)),
          reason:
              'The preview at $ms ms should match its own scene, not $other ms',
        );
      }
    }
    expect(await file.readAsBytes(), original);
    p.stop();
  }, skip: !Platform.isAndroid);
}
