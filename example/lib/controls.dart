import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_video_player/flutter_native_video_player.dart';

const _panel = Color(0xe612151b);
const _accent = Color(0xff6de1cb);

String _time(int ms) =>
    '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}';

/// The entire in-app control layer lives in the example. A host is free to
/// replace it, including gesture policy, captions, and the settings menu.
class FeedControls extends StatelessWidget {
  const FeedControls({
    super.key,
    required this.player,
    required this.navigate,
    required this.toggle,
  });
  final FeedPlayerController player;
  final ValueChanged<bool> navigate;
  final VoidCallback toggle;

  // A playback position update should not rebuild the buttons. Keep the
  // Material buttons mounted and swap an instance only when its action changes.
  Widget _actions(BuildContext context, bool showPrevious) {
    Widget Function(bool) button(
      String label,
      IconData icon,
      VoidCallback tap,
    ) {
      final glyph = Icon(icon);
      final active = IconButton(tooltip: label, onPressed: tap, icon: glyph);
      final disabled = IconButton(tooltip: label, onPressed: null, icon: glyph);
      return (enabled) => enabled ? active : disabled;
    }

    Widget transport(String label, IconData icon) => IconButton.filled(
      style: IconButton.styleFrom(
        backgroundColor: _accent,
        foregroundColor: Colors.black,
      ),
      tooltip: label,
      onPressed: toggle,
      icon: Icon(icon),
    );

    final previous = button(
      'Previous',
      Icons.skip_previous_rounded,
      () => navigate(false),
    );
    final next = button('Next', Icons.skip_next_rounded, () => navigate(true));
    final settings = button(
      'Playback settings',
      Icons.tune_rounded,
      () => _settings(context, player),
    );
    final play = transport('Play', Icons.play_arrow_rounded);
    final pause = transport('Pause', Icons.pause_rounded);
    final retry = transport('Retry', Icons.refresh);
    final mute = IconButton(
      tooltip: 'Mute',
      onPressed: player.toggleMute,
      icon: const Icon(Icons.volume_up_outlined),
    );
    final unmute = IconButton(
      tooltip: 'Unmute',
      onPressed: player.toggleMute,
      icon: const Icon(Icons.volume_off_outlined),
    );

    return IconButtonTheme(
      data: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: Colors.white,
          disabledForegroundColor: Colors.white30,
        ),
      ),
      child: ValueListenableBuilder(
        valueListenable: player,
        builder: (_, state, _) => Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            if (showPrevious) previous(player.canGoPrevious),
            state.failure != null
                ? retry
                : player.playWhenReady || state.isReversing
                ? pause
                : play,
            next(player.canGoNext),
            player.muted ? unmute : mute,
            settings(state.hasFrame),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: LayoutBuilder(
      builder: (context, bounds) {
        if (bounds.maxWidth < 260 || bounds.maxHeight < 190) {
          return const SizedBox.shrink();
        }
        return Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: ValueListenableBuilder(
              valueListenable: player,
              child: _actions(context, bounds.maxWidth >= 290),
              builder: (context, s, actions) {
                if (player.isInPictureInPicture) return const SizedBox.shrink();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (bounds.maxHeight > 310)
                      IgnorePointer(
                        child: ValueListenableBuilder(
                          valueListenable: player.caption,
                          builder: (_, cue, _) => cue.isEmpty
                              ? const SizedBox.shrink()
                              : Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 4,
                                    horizontal: 8,
                                  ),
                                  color: Colors.black87,
                                  child: Text(
                                    cue,
                                    textAlign: TextAlign.center,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 18,
                                    ),
                                  ),
                                ),
                        ),
                      ),
                    Container(
                      margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                      padding: const EdgeInsets.fromLTRB(8, 10, 8, 6),
                      decoration: BoxDecoration(
                        color: _panel,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '${s.index + 1} / ${player.videos.length}    ${s.failure?.name ?? s.phase.name}'
                                    '    ${s.width} × ${s.height}    ${s.firstFrame?.inMilliseconds ?? '–'} ms'
                                    '    ${s.playerCount} player${s.playerCount == 1 ? '' : 's'}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                                if (player.speed != 1 || s.isReversing)
                                  Text(
                                    s.isReversing
                                        ? 'Reverse'
                                        : '${player.speed}×',
                                    style: const TextStyle(
                                      color: _accent,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          Visibility(
                            visible: s.duration > Duration.zero && s.isSeekable,
                            maintainState: true,
                            child: _Timeline(player: player, state: s),
                          ),
                          actions!,
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    ),
  );
}

class _Timeline extends StatefulWidget {
  const _Timeline({required this.player, required this.state});
  final FeedPlayerController player;
  final FeedPlayback state;

  @override
  State<_Timeline> createState() => _TimelineState();
}

class _TimelineState extends State<_Timeline> {
  Timer? sample;
  bool reading = false;
  int? drag;
  int revision = 0;
  Uint8List? image;
  bool resume = false;

  bool ownsPicture(FeedPlayback state) {
    final current = widget.player.value;
    return current.hasFrame &&
        current.isSeekable &&
        current.id == state.id &&
        current.attempts == state.attempts &&
        current.textureId == state.textureId;
  }

  @override
  void didUpdateWidget(_Timeline oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.state;
    final now = widget.state;
    // The slider can stay mounted across clips. Its drag and preview
    // belong to the picture the user touched.
    if (drag != null &&
        (oldWidget.player != widget.player ||
            before.id != now.id ||
            before.attempts != now.attempts ||
            before.textureId != now.textureId ||
            !now.isSeekable)) {
      clearDrag();
    }
  }

  void clearDrag() {
    sample?.cancel();
    sample = null;
    reading = false;
    revision++;
    drag = null;
    image = null;
  }

  void preview(double value) {
    setState(() => drag = value.round());
    schedulePreview();
  }

  // Sample a continuous drag. Never queue a frame for every pointer update.
  void schedulePreview() {
    if (reading || sample != null) return;
    final id = revision;
    sample = Timer(const Duration(milliseconds: 90), () async {
      sample = null;
      final ms = drag;
      if (ms == null || !mounted || !ownsPicture(widget.state)) return;
      reading = true;
      final bytes = await widget.player.thumbnailAt(Duration(milliseconds: ms));
      if (!mounted || revision != id) return;
      reading = false;
      if (drag == null || !ownsPicture(widget.state)) return;
      setState(() => image = bytes);
      if (ms != drag) schedulePreview();
    });
  }

  @override
  void dispose() {
    sample?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final end = state.duration.inMilliseconds;
    final ms = (drag ?? state.position.inMilliseconds).clamp(0, end);
    const style = TextStyle(
      color: Colors.white,
      fontSize: 12,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return Stack(
      alignment: Alignment.center,
      clipBehavior: Clip.none,
      children: [
        if (drag != null && image != null)
          Positioned(
            bottom: 56,
            child: IgnorePointer(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(
                  image!,
                  width: 128,
                  height: 78,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                ),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              Text(_time(ms), style: style),
              Expanded(
                child: Slider(
                  key: const Key('seek'),
                  activeColor: _accent,
                  inactiveColor: Colors.white24,
                  max: end.toDouble(),
                  value: ms.toDouble(),
                  onChangeStart: (v) {
                    if (!ownsPicture(state)) return;
                    final current = widget.player.value;
                    resume =
                        widget.player.playWhenReady && !current.isReversing;
                    widget.player.pause();
                    preview(v);
                  },
                  onChanged: (v) {
                    if (drag != null) preview(v);
                  },
                  onChangeEnd: (v) {
                    if (drag == null) return;
                    setState(clearDrag);
                    if (!ownsPicture(state)) return;
                    widget.player.seekTo(Duration(milliseconds: v.round()));
                    if (resume) widget.player.play();
                  },
                ),
              ),
              Text(_time(end), style: style),
            ],
          ),
        ),
      ],
    );
  }
}

Future<void> _settings(BuildContext context, FeedPlayerController p) async {
  final id = p.value.id;
  final tracks = await p.getTracks();
  final pip = await p.isPictureInPictureSupported();
  if (!context.mounted || p.value.id != id || !p.value.hasFrame) return;
  final messenger = ScaffoldMessenger.of(context);
  void report(bool applied) {
    if (!applied && messenger.mounted && p.value.id == id) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Unavailable for this video')),
      );
    }
  }

  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xff12151b),
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheet) => Theme(
      data: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: _accent,
          brightness: Brightness.dark,
        ),
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheet).height * 0.70,
          ),
          child: ValueListenableBuilder(
            valueListenable: p,
            builder: (_, s, _) {
              void close() => Navigator.pop(sheet);
              Widget choices(
                String title,
                List<FeedTrack> entries,
                String reset,
                Future<bool> Function(FeedTrack?) choose,
              ) => ExpansionTile(
                title: Text(title),
                children: [
                  for (final entry in <FeedTrack?>[null, ...entries])
                    ListTile(
                      leading: Icon(
                        (entry?.selected ?? !entries.any((e) => e.selected))
                            ? Icons.check
                            : Icons.circle_outlined,
                        size: 18,
                      ),
                      title: Text(
                        entry == null
                            ? reset
                            : '${entry.label}${entry.isLimit ? ' limit' : ''}',
                      ),
                      subtitle: entry?.bitrate == null
                          ? null
                          : Text('${entry!.bitrate! ~/ 1000} kbps'),
                      onTap: () {
                        close();
                        choose(entry).then(report);
                      },
                    ),
                ],
              );
              if (s.id != id) return const SizedBox.shrink();
              return ListView(
                shrinkWrap: true,
                children: [
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      IconButton(
                        tooltip: 'Replay',
                        onPressed: s.isSeekable
                            ? () {
                                close();
                                report(p.replay());
                              }
                            : null,
                        icon: const Icon(Icons.replay_rounded),
                      ),
                      IconButton(
                        tooltip: 'Previous frame',
                        onPressed: s.isSeekable
                            ? () => p.stepBackward().then(report)
                            : null,
                        icon: const Icon(Icons.first_page),
                      ),
                      IconButton(
                        tooltip: 'Reverse',
                        onPressed: s.isSeekable
                            ? () {
                                close();
                                p.playReverse().then(report);
                              }
                            : null,
                        icon: const Icon(Icons.fast_rewind_rounded),
                      ),
                      IconButton(
                        tooltip: 'Next frame',
                        onPressed: s.isSeekable
                            ? () => p.stepForward().then(report)
                            : null,
                        icon: const Icon(Icons.last_page),
                      ),
                      IconButton(
                        tooltip: 'Stop',
                        onPressed: () {
                          close();
                          p.stop();
                        },
                        icon: const Icon(Icons.stop_rounded),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        for (final rate in [0.5, 1.0, 1.5, 2.0, 3.0])
                          ChoiceChip(
                            label: Text('$rate×'),
                            selected: p.speed == rate,
                            onSelected: (_) => p.setSpeed(rate),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        const Icon(Icons.volume_down_outlined),
                        Expanded(
                          child: Slider(
                            value: p.volume,
                            onChanged: p.setVolume,
                            activeColor: _accent,
                          ),
                        ),
                        const Icon(Icons.volume_up_outlined),
                      ],
                    ),
                  ),
                  SwitchListTile(
                    title: const Text('Loop'),
                    value: p.loop,
                    onChanged: p.setLooping,
                  ),
                  if (tracks.qualities.isNotEmpty)
                    choices('Quality', tracks.qualities, 'Auto', p.setQuality),
                  if (tracks.audio.isNotEmpty)
                    choices(
                      'Audio track',
                      tracks.audio,
                      'Auto',
                      p.selectAudioTrack,
                    ),
                  if (tracks.subtitles.isNotEmpty)
                    choices(
                      'Subtitles',
                      tracks.subtitles,
                      'Off',
                      p.selectSubtitleTrack,
                    ),
                  if (pip)
                    ListTile(
                      title: const Text('Picture in picture'),
                      trailing: const Icon(Icons.picture_in_picture_alt),
                      onTap: () {
                        close();
                        p.enterPictureInPicture().then(report);
                      },
                    ),
                  SwitchListTile(
                    title: const Text('Background audio'),
                    value: p.backgroundAudioEnabled,
                    onChanged:
                        p.backgroundAudioEnabled ||
                            !p.muted &&
                                s.isPlaying &&
                                !s.isReversing &&
                                s.audioSelected == true
                        ? (v) => p.setBackgroundAudio(v).then(report)
                        : null,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
}
