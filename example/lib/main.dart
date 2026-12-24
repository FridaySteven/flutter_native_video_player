import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

import 'controls.dart';

const fixtures = ['portrait', 'landscape', 'square'];

List<FeedVideo> demoVideos([int count = 60]) => List.generate(
  count,
  (i) =>
      FeedVideo.asset('clip-$i', 'assets/${fixtures[i % fixtures.length]}.mp4'),
);

void main() => runApp(
  const MaterialApp(debugShowCheckedModeBanner: false, home: ExampleFeed()),
);

/// A disposable integration harness. Production applications supply their own
/// widgets and only need to forward the selected and settled indices.
class ExampleFeed extends StatefulWidget {
  const ExampleFeed({super.key, this.controller});

  final FeedPlayerController? controller;

  @override
  State<ExampleFeed> createState() => _ExampleFeedState();
}

class _ExampleFeedState extends State<ExampleFeed> {
  late final FeedPlayerController player;
  final pages = PageController();

  @override
  void initState() {
    super.initState();
    player =
        widget.controller ??
        FeedPlayerController(
          videos: demoVideos()
            ..insert(
              3,
              FeedVideo(
                id: 'controls',
                uri: Uri.parse('asset:///assets/controls.mp4'),
                qualities: {
                  '90p': Uri.parse('asset:///assets/controls-90.mp4'),
                },
              ),
            ),
          muted: true,
          resumeOnReturn: true,
        );
    if (player.videos.isNotEmpty) player.select(0);
  }

  void navigate(bool forward) {
    if (forward ? player.next() : player.previous()) {
      pages.jumpToPage(player.value.index);
    }
  }

  void toggle() {
    if (player.value.phase == FeedPhase.idle) {
      if (player.videos.isNotEmpty) player.select(pages.page!.round());
    } else {
      player.togglePlayPause();
    }
  }

  bool forward = true;

  @override
  void dispose() {
    pages.dispose();
    if (widget.controller == null) player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: SystemUiOverlayStyle.light,
    child: Scaffold(
      backgroundColor: const Color(0xff101216),
      body: Stack(
        fit: StackFit.expand,
        children: [
          NotificationListener<ScrollEndNotification>(
            onNotification: (n) {
              if (n.depth == 0) player.settle(pages.page!.round());
              return false;
            },
            child: PageView.builder(
              key: const Key('feed'),
              controller: pages,
              scrollDirection: Axis.vertical,
              itemCount: player.videos.length,
              onPageChanged: (index) => player.select(index, scrolling: true),
              itemBuilder: (context, index) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: toggle,
                onDoubleTapDown: (details) {
                  forward =
                      details.localPosition.dx >=
                      MediaQuery.sizeOf(context).width / 2;
                },
                onDoubleTap: () {
                  const jump = Duration(seconds: 2);
                  forward
                      ? player.seekForward(jump)
                      : player.seekBackward(jump);
                },
                onLongPressStart: (_) => player.fastForward(),
                onLongPressEnd: (_) => player.endFastForward(),
                onLongPressCancel: player.endFastForward,
                child: NativeVideoSurface(
                  controller: player,
                  videoId: player.videos[index].id,
                  fit: BoxFit.contain,
                  placeholder: const ColoredBox(color: Color(0xff191d24)),
                ),
              ),
            ),
          ),
          FeedControls(player: player, navigate: navigate, toggle: toggle),
        ],
      ),
    ),
  );
}
