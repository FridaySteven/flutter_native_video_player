import 'package:flutter/widgets.dart';

import 'controller.dart';

/// Displays only a frame belonging to [videoId]. Feed cells own their UI.
/// The native texture repaints independently of Dart progress notifications.
class NativeVideoSurface extends StatelessWidget {
  const NativeVideoSurface({
    super.key,
    required this.controller,
    required this.videoId,
    this.fit = BoxFit.cover,
    this.placeholder = const SizedBox.expand(),
  });

  final FeedPlayerController controller;
  final String videoId;
  final BoxFit fit;
  final Widget placeholder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      controller.surface,
      controller.preview,
      controller.outgoing,
    ]),
    child: placeholder,
    builder: (context, child) {
      final current = controller.surface.value;
      final preview = controller.preview.value;
      final frame = current?.id == videoId
          ? current
          : preview?.id == videoId
          ? preview
          : controller.outgoing.value;
      if (frame == null || frame.id != videoId) return child!;
      return ClipRect(
        child: SizedBox.expand(
          child: FittedBox(
            fit: fit,
            child: SizedBox(
              width: frame.width.toDouble(),
              height: frame.height.toDouble(),
              child: RotatedBox(
                quarterTurns: frame.rotation ~/ 90,
                child: Texture(textureId: frame.textureId),
              ),
            ),
          ),
        ),
      );
    },
  );
}
