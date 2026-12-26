import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// Readback is only for testing. The player never examines video colours.
typedef Capture = ({int width, int height, ByteData rgba});

Future<Capture> capture(GlobalKey key, {double pixelRatio = 1}) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: pixelRatio);
  try {
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    return (width: image.width, height: image.height, rgba: bytes);
  } finally {
    image.dispose();
  }
}

Future<List<int>> centerRgb(GlobalKey key) async {
  final image = await capture(key, pixelRatio: 0.5);
  final offset = 4 * ((image.height ~/ 2) * image.width + image.width ~/ 2);
  expect(
    image.rgba.getUint8(offset + 3),
    greaterThan(240),
    reason: 'transparent output',
  );
  return List.generate(3, (channel) => image.rgba.getUint8(offset + channel));
}

// The synthetic testsrc2 pattern has six bands. Check their channel order
// in the actual Flutter image without requiring identical colour conversion.
// A few samples can be covered by the moving foreground shapes.
int bandMatches(Capture image, Rect rect, bool rotated) {
  var matches = 0;
  for (var band = 0; band < 6; band++) {
    // Red, green, yellow, blue, magenta and cyan in RGB bit order.
    final mask = band + 1;
    final across = (band + 0.5) / 6;
    for (var sample = 1; sample <= 9; sample++) {
      final along = sample / 10;
      final x = (rect.left + rect.width * (rotated ? along : across)).floor();
      final y = (rect.top + rect.height * (rotated ? 1 - across : along))
          .floor();
      final offset = 4 * (y * image.width + x);
      var brightestOff = 0;
      var dimmestOn = 255;
      for (var c = 0; c < 3; c++) {
        final value = image.rgba.getUint8(offset + c);
        if ((mask & (1 << c)) != 0) {
          dimmestOn = math.min(dimmestOn, value);
        } else {
          brightestOff = math.max(brightestOff, value);
        }
      }
      if (dimmestOn - brightestOff >= 16 &&
          image.rgba.getUint8(offset + 3) >= 240) {
        matches++;
      }
    }
  }
  return matches;
}

int changedPixels(Capture first, Capture second, Rect rect) {
  var count = 0;
  for (var y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
    for (var x = rect.left.ceil(); x < rect.right.floor(); x++) {
      final offset = 4 * (y * first.width + x);
      for (var c = 0; c < 3; c++) {
        final delta =
            first.rgba.getUint8(offset + c) - second.rgba.getUint8(offset + c);
        if (delta.abs() > 32) {
          count++;
          break;
        }
      }
    }
  }
  return count;
}
