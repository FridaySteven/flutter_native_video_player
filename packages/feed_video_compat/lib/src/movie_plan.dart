import 'package:flutter_native_video_player/flutter_native_video_player.dart';

/// Convert length-prefixed units before editing parameter sets. Older Matroska
/// writers may put level zero in both the private data and the first packet.
/// An ordinary stream copy of these files can even produce an empty hvcC.
List<String> hevcRepair(Map video) {
  if (video['codec_name'] != 'hevc' || (video['level'] as int? ?? -1) > 0) {
    return const [];
  }
  return const ['-bsf:v', 'hevc_mp4toannexb,hevc_metadata=level=auto'];
}

typedef StreamInfo = Map<String, dynamic>;

/// A conversion plan for a finite local file or progressive range source.
///
/// Audio encoder and subtitle queue counts are bounded independently of size.
class MoviePlan {
  static const shortClipBytes = 64 * 1024 * 1024;
  static const shortClipSeconds = 45;

  MoviePlan._(
    this.video,
    this.audio,
    this.subtitles,
    this.seconds,
    this.inputBytes,
    this.apple,
    this.audioOnly,
    this.container,
  );

  final StreamInfo video;
  final List<StreamInfo> audio;
  final List<StreamInfo> subtitles;
  final double seconds;
  final int inputBytes;
  final bool apple;
  final bool audioOnly;
  final String container;

  static MoviePlan? inspect(
    StreamInfo metadata, {
    required int inputBytes,
    required int maxSeconds,
    required int maxPixels,
    required bool apple,
    required bool audioOnly,
  }) {
    final streams = (metadata['streams'] as List?)?.whereType<StreamInfo>();
    final seconds = double.tryParse('${metadata['format']?['duration']}');
    if (inputBytes <= 0 ||
        streams == null ||
        streams.length > 128 ||
        seconds == null ||
        !seconds.isFinite ||
        seconds <= 0 ||
        seconds > maxSeconds) {
      return null;
    }
    // An attached JPEG cover may precede the movie in the stream table.
    // Probe, budget and map the same moving picture in both recovery modes.
    final video = streams
        .where(
          (s) =>
              s['codec_type'] == 'video' &&
              s['disposition']?['attached_pic'] != 1,
        )
        .firstOrNull;
    if (video == null || video['index'] is! int) return null;
    final width = video['width'] as int? ?? 0;
    final height = video['height'] as int? ?? 0;
    if (width < 1 ||
        height < 1 ||
        width > 8192 ||
        height > 8192 ||
        width * height > maxPixels) {
      return null;
    }
    final audio = streams
        .where((s) => s['codec_type'] == 'audio')
        .take(8)
        .toList();
    if (audioOnly && audio.isEmpty) return null;
    if (audio.any((s) => (s['channels'] as int? ?? 0) > 16)) return null;
    final subtitles = streams
        .where((s) {
          if (s['codec_type'] != 'subtitle' || s['index'] is! int) return false;
          final codec = s['codec_name'];
          return const {
                'subrip',
                'ass',
                'ssa',
                'webvtt',
                'mov_text',
                'text',
              }.contains(codec) ||
              !apple &&
                  const {
                    'hdmv_pgs_subtitle',
                    'dvd_subtitle',
                    'dvb_subtitle',
                  }.contains(codec);
        })
        .take(64)
        .toList();
    return MoviePlan._(
      video,
      audio,
      subtitles,
      seconds,
      inputBytes,
      apple,
      audioOnly,
      metadata['format']?['format_name'] as String? ?? '',
    );
  }

  String get codec => video['codec_name'] as String? ?? '';
  bool get canRemux =>
      const {'hevc', 'h264', 'mpeg4'}.contains(codec) ||
      !apple && const {'av1', 'vp8', 'vp9', 'mpeg2video'}.contains(codec);
  bool get canEncode =>
      !audioOnly &&
      !const {'smpte2084', 'arib-std-b67'}.contains(video['color_transfer']);

  // Windowed video and completed feed clips can convert a fully identified
  // HDR signal to SDR. Completed movie encodes still exclude PQ and HLG.
  bool get toneMap =>
      !audioOnly &&
      const {'smpte2084', 'arib-std-b67'}.contains(video['color_transfer']) &&
      video['color_primaries'] == 'bt2020' &&
      video['color_space'] == 'bt2020nc' &&
      video['pix_fmt'] == 'yuv420p10le';

  // After native playback and indexing have failed, favour lossless stream
  // copy for short clips. Do not wait for a complete long movie just to fix
  // its container when on-demand software playback is allowed and viable.
  bool get preferRemux =>
      canRemux &&
      inputBytes <= shortClipBytes &&
      seconds <= shortClipSeconds &&
      (apple ||
          (video['width'] as int) * (video['height'] as int) <= 4096 * 2304) &&
      (codec == 'hevc' && (apple || hevcRepair(video).isNotEmpty) ||
          codec == 'mpeg4' ||
          (codec == 'h264' || codec == 'hevc') &&
              const {'yuv420p', 'yuvj420p'}.contains(video['pix_fmt']));

  int get windowFps {
    final parts = '${video['avg_frame_rate']}'.split('/');
    if (parts.length != 2) return 30;
    final n = int.tryParse(parts.first) ?? 0;
    final d = int.tryParse(parts.last) ?? 0;
    if (n <= 0 || d <= 0) return 30;
    return (n / d).round().clamp(1, 30);
  }

  // Allow extra reference pictures for high-resolution and HDR video.
  // windowMemory accounts for those buffers before decoding begins.
  int get windowThreads {
    if (audioOnly) return 1;
    final pixels = (video['width'] as int) * (video['height'] as int);
    if (pixels > 1920 * 1088) return 4;
    return toneMap && pixels >= 1280 * 720 ? 3 : 2;
  }

  int get windowMemory {
    final pixels = (video['width'] as int) * (video['height'] as int);
    return memoryLimit(audioOnly) +
        10 * 1024 * 1024 +
        (windowThreads - 1) * pixels * (video['pix_fmt'] == 'yuv420p' ? 2 : 3);
  }

  /// One short fragment from a file or the adapter's bounded loopback input.
  List<String> windowArguments(
    List<String> input,
    String output, {
    required int maxPixels,
    required int startMs,
    required int durationMs,
    required int byteLimit,
    bool last = false,
  }) {
    // A seek to zero can jump past FLV's first keyframe. Program streams
    // can seek into the middle of MP2 audio. Decode a bounded lead-in for
    // those containers, trimming it before writing the requested section.
    final transport = container == 'mpegts';
    final lead = transport
        ? startMs.clamp(0, 3000)
        : codec == 'mpeg2video' ||
              codec == 'flv1' ||
              audio.any((track) => track['codec_name'] == 'mp2')
        ? startMs.clamp(0, 2000)
        : 0;
    String time(int ms) => (ms / 1000).toStringAsFixed(3);
    // An input seek can rebase MPEG-TS picture and sound differently.
    // Keep the original relative timeline, then trim both to the same origin.
    String origin(String prefix) => transport && startMs > 0
        ? '${prefix}trim=start=${time(startMs)},${prefix}setpts=PTS-${time(startMs)}/TB,'
        : '';
    return [
      '-nostdin',
      '-v',
      'error',
      if (transport) ...['-copyts', '-start_at_zero'],
      '-filter_threads',
      windowThreads >= 3 ? '2' : '1',
      if (!audioOnly) ...['-max_pixels', '$maxPixels'],
      if (startMs > lead) ...['-ss', time(startMs - lead)],
      ...input,
      if (!transport && lead > 0) ...['-ss', time(lead)],
      if (!audioOnly) ...['-map', '0:${video['index']}'],
      if (audio.isNotEmpty) ...['-map', '0:a:0'],
      if (audioOnly) '-vn',
      '-map_metadata',
      '-1',
      '-dn',
      '-sn',
      '-t',
      time(durationMs),
      if (!audioOnly) ...[
        '-vf',
        '${origin('')}${_windowFilter(last)}',
        '-pix_fmt',
        'yuv420p',
        '-c:v',
        'mpeg4',
        '-threads:v',
        '2',
        '-b:v',
        '1200k',
        '-maxrate',
        '1800k',
        '-bufsize',
        '480k',
        '-g',
        '60',
      ],
      if (audio.isNotEmpty) ...[
        '-af',
        '${origin('a')}aresample=48000:async=1:first_pts=0,apad',
        '-c:a',
        'pcm_s16le',
        '-ac',
        '2',
        '-ar',
        '48000',
        '-threads:a',
        '1',
      ],
      if (!audioOnly) ...[
        '-avoid_negative_ts',
        'disabled',
        '-movflags',
        'empty_moov+default_base_moof+frag_custom+skip_trailer${toneMap ? '+write_colr' : ''}',
      ],
      '-f',
      audioOnly ? 's16le' : 'mov',
      '-fs',
      '$byteLimit',
      output,
    ];
  }

  String _windowFilter(bool last) => [
    'fps=$windowFps:start_time=0',
    _scale,
    if (toneMap) ...[
      // Resize in the original signal first. Apply the tone curve to
      // linear light, then explicitly signal the new BT.709 picture.
      'format=yuv420p10le',
      'zscale=transfer=linear:npl=100:matrixin=bt2020nc:primariesin=bt2020:transferin=${video['color_transfer']}',
      'format=gbrpf32le',
      'zscale=primaries=bt709',
      // Do not turn highly saturated highlights into white bands.
      'tonemap=tonemap=hable:desat=0',
      'zscale=transfer=bt709:matrix=bt709:range=limited',
      'format=yuv420p',
      'sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA',
      'sidedata=mode=delete:type=CONTENT_LIGHT_LEVEL',
    ],
    // Some ASF timelines finish slightly after their last picture.
    if (last) 'tpad=stop_mode=clone:stop_duration=0.5',
  ].join(',');

  static const _scale =
      "scale=w='min(854,iw)':h='min(854,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1";

  // Bundled feed clips also need explicit HDR conversion before writing SDR.
  String get shortClipFilter =>
      toneMap ? _windowFilter(false) : 'fps=30,$_scale';

  bool _convert(StreamInfo track) => audioOnly || track['codec_name'] != 'aac';

  // The output cap alone can append two extra pictures to a 60/120 fps
  // source. Drop surplus frames by timestamp before paying to scale them.
  // For unknown or lower rates keep the input cadence and the output cap.
  String get _videoFilter {
    final parts = '${video['avg_frame_rate']}'.split('/');
    final frames = parts.length == 2 ? int.tryParse(parts.first) : null;
    final seconds = int.tryParse(parts.last);
    final reduce =
        frames != null &&
        seconds != null &&
        seconds > 0 &&
        frames / seconds > 30;
    return "${reduce ? 'fps=30,' : ''}$_scale";
  }

  FeedPreparationStage stage(bool copy) => !copy
      ? FeedPreparationStage.convertingVideo
      : audio.any(_convert)
      ? FeedPreparationStage.convertingAudio
      : FeedPreparationStage.repackaging;

  String filename(bool copy) => copy
      ? (apple ? 'remuxed.mp4' : 'remuxed.mkv')
      : (apple ? 'playable.mp4' : 'playable.mkv');

  // A stream copy needs muxer and audio buffers. A software decode also
  // needs a pool of reference pictures at the input resolution.
  int memoryLimit(bool copy) {
    final audioBytes = audio.where(_convert).length * 2 * 1024 * 1024;
    final pixels = (video['width'] as int) * (video['height'] as int);
    final picture = copy
        ? 0
        : pixels * (video['pix_fmt'] == 'yuv420p' ? 16 : 32);
    return 64 * 1024 * 1024 + audioBytes + picture;
  }

  // Reserve enough for input-rate video and new stereo audio or for the
  // bounded software encode, plus mux headers, subtitles and seek tables.
  int outputLimit(bool copy) {
    final picture = copy ? inputBytes : (seconds * 240000).ceil();
    final sound = (seconds * 22000 * audio.where(_convert).length).ceil();
    final copiedAudio = copy || audio.every(_convert) ? 0 : inputBytes;
    return picture + sound + copiedAudio + (picture ~/ 10) + 8 * 1024 * 1024;
  }

  List<String> arguments(
    List<String> input,
    String output, {
    required bool copy,
    required int maxPixels,
  }) => [
    '-nostdin', '-v', 'error', '-xerror', '-filter_threads', '1',
    '-max_pixels', '$maxPixels', ...input,
    '-map', '0:${video['index']}',
    for (var i = 0; i < audio.length; i++) ...['-map', '0:a:$i'],
    for (final s in subtitles) ...['-map', '0:${s['index']}'],
    '-map_metadata:g', '-1', '-dn',
    if (copy) ...[
      '-c:v',
      'copy',
      ...hevcRepair(video),
      if (apple && codec == 'hevc') ...['-tag:v', 'hvc1'],
    ] else ...[
      '-vf',
      _videoFilter,
      '-fpsmax',
      '30',
      '-pix_fmt',
      'yuv420p',
      '-c:v',
      'mpeg4',
      '-threads:v',
      '1',
      '-b:v',
      '1200k',
      '-maxrate',
      '1800k',
      '-bufsize',
      '2400k',
      '-g',
      '30',
    ],
    for (var i = 0; i < audio.length; i++)
      if (_convert(audio[i])) ...[
        '-c:a:$i',
        'aac',
        '-ac:a:$i',
        '2',
        '-ar:a:$i',
        '48000',
        '-b:a:$i',
        '160k',
        '-threads:a:$i',
        '1',
      ] else ...[
        '-c:a:$i',
        'copy',
      ],
    for (var i = 0; i < subtitles.length; i++) ...[
      '-c:s:$i',
      if (apple)
        'mov_text'
      else if (const {
        'mov_text',
        'text',
        'webvtt',
      }.contains(subtitles[i]['codec_name']))
        'subrip'
      else
        'copy',
    ],
    // Never let a muxer run the device out of space on a misleading input.
    '-fs', '${outputLimit(copy)}', output,
  ];

  bool validOutput(StreamInfo metadata, bool copy) {
    final output = (metadata['streams'] as List?)?.whereType<StreamInfo>();
    final duration = double.tryParse('${metadata['format']?['duration']}');
    if (output == null ||
        duration == null ||
        !duration.isFinite ||
        duration <= 0 ||
        (seconds - duration).abs() > (seconds * .05).clamp(.25, 1.5)) {
      return false;
    }
    final picture = output.where((s) => s['codec_type'] == 'video').firstOrNull;
    if (picture == null ||
        picture['codec_name'] != (copy ? codec : 'mpeg4') ||
        hevcRepair(picture).isNotEmpty) {
      return false;
    }
    if (copy &&
        (picture['width'] != video['width'] ||
            picture['height'] != video['height'])) {
      return false;
    }
    if (!copy) {
      final width = picture['width'] as int? ?? 0;
      final height = picture['height'] as int? ?? 0;
      if (width <= 0 || height <= 0 || width > 854 || height > 854) {
        return false;
      }
    }
    final sound = output.where((s) => s['codec_type'] == 'audio');
    return sound.length == audio.length &&
        sound.every((s) => s['codec_name'] == 'aac') &&
        output.where((s) => s['codec_type'] == 'subtitle').length ==
            subtitles.length;
  }
}
