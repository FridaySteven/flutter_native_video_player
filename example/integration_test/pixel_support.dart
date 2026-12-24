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
