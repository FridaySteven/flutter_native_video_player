import 'dart:convert';
import 'dart:developer' as developer;
import 'package:flutter/material.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> waitFor(
  WidgetTester tester,
  FeedPlayerController p,
  bool Function(FeedPlayback) check, {
  int timeoutMs = 10000,
}) async {
  final elapsed = Stopwatch()..start();
  while (!check(p.value)) {
    if (elapsed.elapsedMilliseconds > timeoutMs || p.value.failure != null) {
      fail(
        'Unexpected ${describe(p.value)} after ${elapsed.elapsedMilliseconds} ms',
      );
    }
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Map<String, Object?> describe(FeedPlayback s) => {
  'id': s.id,
  'state': s.phase.name,
  'error': s.failure?.name,
  'attempts': s.attempts,
  'warm': s.warmHit,
  'cache': s.cacheHit,
  'decoder': s.decoder,
  'audioSelected': s.audioSelected,
  'width': s.width,
  'height': s.height,
  'firstMs': s.firstFrame?.inMilliseconds,
  'position': s.position.inMilliseconds,
  'frames': s.renderedFrames,
  'drops': s.droppedFrames,
  'players': s.playerCount,
  'nearby': s.preloaded,
  'spare': s.preparedId,
};

void logCase(String test, Map<String, Object?> data) {
  final message = 'FEED_$test ${jsonEncode(data)}';
  debugPrint(message);
  developer.Timeline.instantSync(test, arguments: {'case': message});
}

Widget surface(FeedPlayerController p) => MaterialApp(
  home: Scaffold(
    body: ValueListenableBuilder(
      valueListenable: p,
      builder: (_, s, _) =>
          NativeVideoSurface(controller: p, videoId: s.id ?? ''),
    ),
  ),
);

Future<void> moving(WidgetTester tester, FeedPlayerController p, int index) =>
    waitFor(
      tester,
      p,
      (s) =>
          s.index == index &&
          s.isPlaying &&
          s.hasFrame &&
          s.renderedFrames >= 3 &&
          s.position.inMilliseconds > 50,
    );
