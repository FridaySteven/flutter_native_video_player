import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player_example/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the Flutter pager coalesces and commits the settled index', (
    tester,
  ) async {
    const channel = MethodChannel('flutter_native_video_player');
    final log = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'activate') {
        log.add(call.arguments['item']['id'] as String);
      }
      return null;
    });
    await tester.pumpWidget(const MaterialApp(home: ExampleFeed()));
    await tester.drag(find.byKey(const Key('feed')), const Offset(0, -470));
    await tester.pumpAndSettle();
    expect(log, ['clip-0', 'clip-1']);
    await tester.drag(find.byKey(const Key('feed')), const Offset(0, 470));
    await tester.pumpAndSettle();
    expect(log.last, 'clip-0');
    await tester.pumpWidget(const SizedBox.shrink());
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    );
  });
}
