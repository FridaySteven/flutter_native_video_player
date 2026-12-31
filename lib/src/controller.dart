import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'compatibility.dart';
import 'health.dart';
import 'models.dart';

part 'tracks.dart';

enum _Preloads { normal, suspended, reduced, disabled }

typedef FeedSurface = ({
  String id,
  int textureId,
  int width,
  int height,
  int rotation,
});

// Keep the public surface record stable. A crop belongs to the same picture
// as its texture and follows it into the outgoing or preview slot on a drag.
class _SurfaceNotifier extends ValueNotifier<FeedSurface?> {
  _SurfaceNotifier() : super(null);
  Rect? crop;

  void show(FeedSurface? frame, Rect? source) {
    final changed = crop != source;
    crop = source;
    if (changed && value == frame) {
      notifyListeners();
    } else {
      value = frame;
    }
  }
}

Rect? _readCrop(Object? value) {
  if (value case [num left, num top, num right, num bottom]) {
    if (left >= 0 &&
        top >= 0 &&
        right <= 1 &&
        bottom <= 1 &&
        right > left &&
        bottom > top) {
      return Rect.fromLTRB(
        left.toDouble(),
        top.toDouble(),
        right.toDouble(),
        bottom.toDouble(),
      );
    }
  }
  return null;
}

/// Controls playback for one feed or movie list.
///
/// Selecting an entry takes ownership of the Flutter engine's native pool.
/// The previous controller loses ownership, including pending preparations
/// and recovery attempts. Call [dispose] when the host route closes.
class FeedPlayerController extends ValueNotifier<FeedPlayback>
    with WidgetsBindingObserver {
  /// Creates an idle controller for [videos], which must have unique IDs.
  ///
  /// Call [select] to start playback. [mode] controls the playback pool.
  /// Supply a separate [compatibility] instance to each controller.
  FeedPlayerController({
    required List<FeedVideo> videos,
    this.policy = DecoderPolicy.adaptive,
    this.mode = FeedPlaybackMode.feed,
    this._loop = true,
    this.resumeOnReturn = false,
    bool muted = false,
    this.refreshSource,
    this.compatibility,
    this.collectDiagnostics = false,
  }) : _videos = _validate(videos),
       _volume = muted ? 0 : 1,
       super(const FeedPlayback()) {
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _inactive = _background =
        lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden;
  }

  final DecoderPolicy policy;
  final FeedPlaybackMode mode;
  final _preparation = ValueNotifier<FeedPreparation?>(null);

  /// The current preparation stage and progress, or `null` between jobs.
  ///
  /// On-demand streams can finish inspection without reporting a percentage.
  /// Check [FeedPlayback.hasFrame] to confirm a picture is available.
  ValueListenable<FeedPreparation?> get preparation => _preparation;
  bool _loop;
  bool get loop => _loop;

  /// Whether to remember up to 32 positions by video ID and source URI.
  final bool resumeOnReturn;
  final _positions = <(String, Uri), ({int ms, int? token})>{};

  /// The optional recovery adapter owned and disposed by this controller.
  final FeedCompatibility? compatibility;

  /// Opt in to bounded, in-memory Android playback and seek-map details.
  /// Nothing is logged, persisted or sent to a server by this option.
  final bool collectDiagnostics;
  String? _nativeDiagnostics;
  final _failedAttempts = <String>[];

  /// Native details for the active selection, including up to two previous
  /// failed attempts when recovery switched to a different media source.
  String get playbackDiagnostics =>
      [..._failedAttempts, ?_nativeDiagnostics].join('\n');

  void _resetDiagnostics() {
    _nativeDiagnostics = null;
    _failedAttempts.clear();
  }

  /// A callback to replace an expired remote source once per selection.
  ///
  /// Return an HTTP or HTTPS URI without credentials, or `null` to decline.
  /// The controller waits up to eight seconds and ignores superseded replies.
  final Future<Uri?> Function(FeedVideo video)? refreshSource;

  static const _channel = MethodChannel('flutter_native_video_player');
  static FeedPlayerController? _owner;
  static int _sequence = 0;

  static List<FeedVideo> _validate(List<FeedVideo> videos) {
    final ids = <String>{};
    if (!videos.every((item) => ids.add(item.id))) {
      throw ArgumentError('Video IDs must be unique within a feed');
    }
    return List.unmodifiable(videos);
  }

  List<FeedVideo> _videos;
  List<FeedVideo> get videos => _videos;
  final _surface = _SurfaceNotifier();
  ValueListenable<FeedSurface?> get surface => _surface;
  final _preview = _SurfaceNotifier();
  final _outgoing = _SurfaceNotifier();

  /// Returns the normalized crop for [frame] before rotation.
  ///
  /// A `null` result means the entire texture is visible or the controller
  /// no longer holds that frame.
  Rect? sourceRectFor(FeedSurface frame) {
    if (_surface.value == frame) return _surface.crop;
    if (_preview.value == frame) return _preview.crop;
    return _outgoing.value == frame ? _outgoing.crop : null;
  }

  final _caption = ValueNotifier<String>('');

  /// Plain text to render in Flutter. Empty between cues and after a swipe.
  ValueListenable<String> get caption => _caption;

  /// A muted, paused frame for an adjacent page. On a single-player device
  /// this may be the outgoing frame while a drag can still reverse.
  ValueListenable<FeedSurface?> get preview => _preview;

  /// The paused outgoing frame during a drag when [preview] is already
  /// showing the incoming page. This uses the original player's texture.
  ValueListenable<FeedSurface?> get outgoing => _outgoing;
  final _health = PlaybackHealth();
  final _clock = Stopwatch()..start();
  final _firstFrameClock = Stopwatch();

  Timer? _watchdog;
  Timer? _settle;
  Timer? _retryTimer;
  Timer? _pipExit;
  int _generation = 0;
  int _index = -1;
  int _direction = 1;
  int _committedIndex = -1;
  int _previousStep = 0;
  bool _favorNext = false;
  int _attempts = 0;
  int _lastChange = -1000;
  bool _disposed = false;
  bool _wantsPlay = true;
  bool _background = false;
  bool _inactive = false;
  bool _pip = false;
  bool _enteringPip = false;
  bool _backgroundAudio = false;
  bool _changingAudio = false;
  int _audioRequest = 0;
  int _previewRequest = 0;
  int _seekSerial = 0;
  int? _pendingSeek;
  int? _initialPositionMs;
  Uri? _rendition;
  bool _manualVariant = false;
  bool _held = false;
  bool _alternative = false;
  bool _triedAlternative = false;
  bool _retried = false;
  bool _refreshed = false;
  bool _recovering = false;
  bool _reconnected = false;
  _Preloads _preloads = _Preloads.normal;
  bool _downgraded = false;
  bool _triedAudio = false;
  bool _triedVideoWindows = false;
  // Don't immediately preload a rejected original as a neighbour when
  // the user swipes away from its software stream.
  final _rejectedPreloads = <Uri>{};
  bool _rejectedRemux = false;
  bool _checkedMissingAudio = false;
  Object? _audioInspection;
  int _resumeMs = 0;
  double _volume;
  double _audibleVolume = 1;
  double _speed = 1;
  double? _temporarySpeed;
  Uri? _replacement;
  Uri? _copy;
  FeedMovieStream? _stream;

  /// Whether the adapter supplies a virtual source for the current selection.
  ///
  /// Either playback mode can use a virtual source. Direct native playback
  /// of a URL and playback of a completed file both leave this `false`.
  bool get isStreamingMovie => _stream != null;
  MovieRecovery? _windowMode;

  /// Whether the adapter re-encodes local or remote video in short sections.
  bool get isStreamingSoftware =>
      isStreamingMovie && _windowMode == MovieRecovery.software;

  bool get _separateAudio =>
      isStreamingMovie && _windowMode == MovieRecovery.audio;

  /// Whether a replacement soundtrack is generated in short sections.
  ///
  /// The compressed picture is preserved. Use [FeedPlayback.audioSelected]
  /// to check whether the native player selected an audio track.
  bool get isStreamingAudio =>
      _separateAudio ||
      isStreamingMovie &&
          compatibility is FeedWindowedCompatibility &&
          (compatibility as FeedWindowedCompatibility).hasWindowedAudio;

  Duration? _firstFrame;

  int get _now => _clock.elapsedMilliseconds;
  bool get _owns => !_disposed && identical(_owner, this);
  bool get _shouldPlay => _wantsPlay && !_background && !_held;

  /// Forward playback was requested, even if a selection is still loading
  /// or buffering. Use [FeedPlayback.isPlaying] for the native playback state.
  bool get playWhenReady =>
      _owns && _wantsPlay && value.phase != FeedPhase.failed;

  bool get _ready =>
      _owns &&
      !_background &&
      !_held &&
      !_recovering &&
      value.phase != FeedPhase.failed &&
      value.hasFrame;
  bool get muted => _volume == 0;
  double get volume => _volume;
  double get speed => _temporarySpeed ?? _speed;
  bool get isFastForwarding => _temporarySpeed != null;
  bool get isInPictureInPicture => _pip;
  bool get backgroundAudioEnabled => _backgroundAudio;
  bool get canGoNext => _owns && _index + 1 < _videos.length;
  bool get canGoPrevious => _owns && _index > 0;
  FeedVideo get _video => _videos[_index];
  bool get _remuxed {
    final adapter = compatibility;
    final copy = _copy;
    return copy != null &&
        adapter is FeedRemuxCompatibility &&
        adapter.isRemuxed(copy);
  }

  bool get _canPrepare => compatibility != null && (_copy == null || _remuxed);

  bool get _hasAlternative {
    final uri = _video.alternative;
    return !_alternative &&
        !_triedAlternative &&
        uri != null &&
        uri != _video.uri &&
        uri != _replacement;
  }

  bool get _canDowngrade {
    if (_rendition != null || _manualVariant) return true;
    if (_hasAlternative) return true;
    if (isStreamingMovie || _alternative && !_remuxed) return false;
    // Keep the current decoder running if no cheaper source is allowed.
    // Reopening the same picture interrupts playback without reducing load.
    final adapter = compatibility;
    if (adapter == null) return false;
    // A burst of 4K drops does not make decoding and encoding the same
    // pictures in software cheaper. Keep the working movie and its clock.
    // An actual freeze still goes through the watchdog.
    if (adapter is FeedWindowedCompatibility && _video.uri.scheme == 'file' ||
        adapter is FeedRangeCompatibility &&
            adapter.usesNetworkWindows(_replacement ?? _video.uri)) {
      return false;
    }
    return mode != FeedPlaybackMode.movie ||
        adapter is! FeedMovieCompatibility ||
        adapter.allowSoftwareVideo;
  }

  static Uri? _localCopy(Uri source, Uri? copy) =>
      copy != null &&
          copy != source &&
          copy.scheme == 'file' &&
          copy.host.isEmpty &&
          copy.path.startsWith('/') &&
          copy.path.length > 1 &&
          !copy.pathSegments.contains('..')
      ? copy
      : null;

  /// Replaces the feed while retaining the active entry by ID.
  ///
  /// Removing the ID stops playback. Changing its primary or fallback URI,
  /// or removing the selected rendition URI, normally reopens the entry.
  /// During [holdForScroll] these changes stop playback until a new selection.
  /// Reordering alone updates [FeedPlayback.index] without restarting playback.
  void replaceVideos(List<FeedVideo> videos) {
    _checkAlive();
    final old = _index < 0 ? null : _video;
    final previous = _videos;
    _videos = _validate(videos);
    // A rolling window can drop its far edge during a drag or while the
    // standby is being promoted. Never transfer a picture to a new URI.
    for (final slot in [_outgoing, _preview]) {
      final id = slot.value?.id;
      if (id == null) continue;
      final source = previous.where((v) => v.id == id).firstOrNull;
      final promoting = value.phase == FeedPhase.preparing && value.id == id;
      if ((!_held && !promoting) ||
          source == null ||
          !_videos.any(
            (v) =>
                v.id == id &&
                v.uri == source.uri &&
                v.alternative == source.alternative,
          )) {
        slot.value = null;
      }
    }
    if (old == null) return;
    final index = _videos.indexWhere((item) => item.id == old.id);
    if (index < 0) {
      stop();
      return;
    }
    // The held index is still the origin of the swipe. Keep consecutive
    // forward commits recognizable when the host removes the oldest page.
    if (_waitingForSelection && _committedIndex == _index) {
      _committedIndex = index;
    }
    _index = index;
    if (!_owns) return;
    if (!_held && _committedIndex != index) {
      _committedIndex = index;
      _previousStep = 0;
      _favorNext = false;
    }
    if (old.uri != _video.uri ||
        old.alternative != _video.alternative ||
        (_rendition != null && !_video.qualities.containsValue(_rendition))) {
      if (_waitingForSelection) {
        stop();
        return;
      }
      if (old.uri != _video.uri) _initialPositionMs = null;
      _start();
    } else {
      if (value.index != index) {
        _publish(value.atIndex(index), crop: _surface.crop);
      }
      if (!_held && !_background && _owns && !_recovering) {
        _send('window', _window());
      }
    }
  }

  void _rememberPosition() {
    if (!resumeOnReturn || _index < 0 || _held) return;
    final key = (_video.id, _video.uri);
    _positions.remove(key);
    if (_resumeMs > 0 && value.phase != FeedPhase.ended) {
      // A still-parked slot has a more recent picture than the sampled
      // position. An unconfirmed seek must always use its requested time.
      _positions[key] = (
        ms: _resumeMs,
        token: _ready && _pendingSeek == null && !value.isReversing
            ? _generation
            : null,
      );
      if (_positions.length > 32) _positions.remove(_positions.keys.first);
    }
  }

  void _hold() {
    if (_held) return;
    if (_preview.value == null) {
      _preview.show(_surface.value, _surface.crop);
    } else {
      _outgoing.show(_surface.value, _surface.crop);
    }
    _send('hold');
    _invalidate();
    _held = true;
  }

  bool get _waitingForSelection => _held && _settle == null;

  /// Silences the current clip and holds its pictures until a new selection.
  ///
  /// Use this when the destination index or URL is unknown. No timer opens
  /// a crossed page. Call [select] on settlement, including after a reversal,
  /// or [stop] on cancellation. Background release ends the hold.
  void holdForScroll() {
    _checkAlive();
    if (!_owns || _inactive || _waitingForSelection) return;
    _rememberPosition();
    _wantsPlay = false;
    _settle?.cancel();
    _settle = null;
    _hold();
    _publish(
      FeedPlayback(index: _index, id: _video.id, phase: FeedPhase.selecting),
    );
  }

  /// Selects the video at [index] with the requested [autoplay] intent.
  ///
  /// Set [scrolling] to `true` during a drag or fling and call [settle] at
  /// [ScrollEndNotification] to commit the final index immediately. Without
  /// a settle notification the latest pending selection starts after 80 ms.
  ///
  /// [initialPosition] opens a new selection at a saved offset in the same
  /// native request, overriding [resumeOnReturn]. Use [seekTo] to reposition
  /// a clip that is already selected.
  void select(
    int index, {
    bool scrolling = false,
    bool autoplay = true,
    Duration? initialPosition,
  }) {
    _checkAlive();
    RangeError.checkValidIndex(index, _videos);
    if (initialPosition != null && initialPosition.isNegative) {
      throw ArgumentError.value(initialPosition, 'initialPosition');
    }
    final same = _owns && _index == index;
    if (same && !_held) {
      if (value.phase == FeedPhase.failed) return;
      if (autoplay != _wantsPlay) autoplay ? play() : pause();
      return;
    }
    if (!_owns) {
      _owner?._revoke();
      _owner = this;
      _channel.setMethodCallHandler(_receive);
    }
    if (!same) {
      _resetDiagnostics();
      _rememberPosition();
    }
    if (index != _index && _index >= 0) _direction = index > _index ? 1 : -1;
    final rapid = !same && !_waitingForSelection && _now - _lastChange < 70;
    // A second call for the same held page may just be the pager settling.
    // A different page must never inherit that page's requested offset.
    if (!same || initialPosition != null) {
      _initialPositionMs = initialPosition?.inMilliseconds;
    }
    _index = index;
    // A parked picture or a standby primed at zero does not establish
    // ownership of the requested scene. Leave other cells' previews alone.
    if (_initialPositionMs != null) {
      if (_preview.value?.id == _video.id) _preview.value = null;
      if (_outgoing.value?.id == _video.id) _outgoing.value = null;
    }
    _wantsPlay = autoplay;
    _lastChange = _now;
    _settle?.cancel();
    final warm = value.preparedId == _video.id;
    if (!_inactive && (scrolling || (rapid && !warm))) {
      _hold();
      _publish(
        FeedPlayback(index: index, id: _video.id, phase: FeedPhase.selecting),
      );
      _settle = Timer(const Duration(milliseconds: 80), _start);
      return;
    }
    _start();
  }

  /// Commits the page at [index] immediately, including after a fast fling.
  void settle(int index) {
    _checkAlive();
    RangeError.checkValidIndex(index, _videos);
    if (_owns && _held && _index == index) {
      _start();
    } else if (!_owns || _index != index) {
      select(index);
      if (_held) _start();
    }
  }

  void _start() {
    if (!_owns || _index < 0) return;
    _resetDiagnostics();
    // Count settled pages only. A fling across many intermediate indices
    // provides no evidence of a sustained sequence of adjacent plays.
    final step = _committedIndex < 0 ? 0 : _index - _committedIndex;
    _favorNext = step.abs() == 1 && step == _previousStep;
    _previousStep = step;
    _committedIndex = _index;
    _held = false;
    _attempts = 0;
    final resume = _positions.remove((_video.id, _video.uri));
    final initial = _initialPositionMs;
    _initialPositionMs = null;
    _resumeMs = initial ?? resume?.ms ?? 0;
    _rendition = null;
    _retried = _triedAlternative = _refreshed = _reconnected = false;
    _preloads = _Preloads.normal;
    _downgraded = false;
    _triedAudio = _triedVideoWindows = _rejectedRemux = false;
    _replacement = null;
    _copy = _localCopy(_video.uri, compatibility?.cached(_video.uri));
    _alternative = _copy != null;
    _firstFrame = null;
    _firstFrameClock
      ..reset()
      ..start();
    _load(
      resumeToken: initial == null ? resume?.token : null,
      restartParked: initial == 0 && resume != null,
    );
  }

  Map<String, Object> _itemMessage(FeedVideo video, Uri? source) {
    final message = video.toMessage(source);
    final uri = source ?? video.uri;
    final adapter = compatibility;
    if ((uri.isScheme('https') || uri.isScheme('http')) &&
        adapter is FeedRangeCompatibility &&
        adapter.usesNetworkWindows(uri)) {
      message['range'] = true;
    }
    return message;
  }

  Map<String, Object> _window() {
    final limit = switch (_preloads) {
      _Preloads.normal => 3,
      _Preloads.reduced => 1,
      _Preloads.suspended || _Preloads.disabled => 0,
    };
    final near = _index + _direction;
    final back = _index - _direction;
    final far = _index + 2 * _direction;
    bool valid(int i) =>
        i >= 0 &&
        i < _videos.length &&
        !_rejectedPreloads.contains(_videos[i].uri);
    final adapter = compatibility;
    Map<String, Object> neighbor(FeedVideo video) {
      final hint = adapter is FeedPreloadCompatibility
          ? adapter.peek(video.uri)
          : null;
      return _itemMessage(video, _localCopy(video.uri, hint));
    }

    return {
      'neighbors': [
        for (final i in [
          near,
          if (mode == FeedPlaybackMode.feed && !isStreamingMovie) ...[
            back,
            far,
          ],
        ].where(valid).take(limit))
          neighbor(_videos[i]),
      ],
    };
  }

  void _load({
    int? resumeToken,
    bool restartParked = false,
    FeedMovieStream? stream,
    MovieRecovery? windowMode,
  }) {
    if (!_owns) {
      stream?.close();
      return;
    }
    // A programmatic selection can occur during background playback. End
    // the previous clip before deferring the new one to foreground resume.
    if (_inactive && !_background) _send('release');
    final revision = _invalidate();
    if (!_current(revision)) {
      stream?.close();
      return;
    }
    _recovering = false;
    _firstFrame = null;
    _checkedMissingAudio = false;
    if (stream != null) {
      if (_background) {
        stream.close();
        _triedAudio = false;
      } else {
        _stream = stream;
        _windowMode = windowMode;
      }
    }
    if (_background) {
      _publish(
        FeedPlayback(index: _index, id: _video.id, phase: FeedPhase.paused),
      );
      return;
    }
    _attempts++;
    final source = isStreamingMovie && !_separateAudio
        ? Uri.parse('feedmovie://local/$_generation/${_stream!.length}.mp4')
        : _rendition ??
              _copy ??
              (_alternative ? _video.alternative : _replacement);
    final scheme = (source ?? _video.uri).scheme;
    final remote = scheme == 'https' || scheme == 'http';
    final token = _generation;
    _publish(
      FeedPlayback(
        index: _index,
        id: _video.id,
        phase: FeedPhase.preparing,
        attempts: _attempts,
        usedAlternative: _alternative || isStreamingMovie,
      ),
    );
    if (!_current(token)) return;
    _health.reset(_now);
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_current(token) ||
          !_shouldPlay ||
          _recovering ||
          _inactive ||
          _pip ||
          value.isReversing) {
        return;
      }
      final issue = _health.check(
        value,
        _now,
        retryRemote: remote && !_retried && !_reconnected,
        retryLocalOpening: !remote && !_retried && _firstFrame == null,
      );
      if (issue == FeedFailure.stalled && !value.isPlaying && remote) {
        _fail(FeedFailure.network);
      } else if (issue != null) {
        _fail(issue);
      }
    });
    _send('activate', {
      if (collectDiagnostics) 'diagnostics': true,
      'item': _itemMessage(_video, source),
      if (_separateAudio) 'audioBytes': _stream!.length,
      'play': _shouldPlay,
      'loop': loop,
      'volume': _volume,
      'speed': speed,
      'position': _resumeMs,
      'resumeToken': ?resumeToken,
      'single':
          mode == FeedPlaybackMode.movie ||
          isStreamingMovie ||
          policy == DecoderPolicy.single ||
          _retried ||
          // Only a previously completed stream copy can promote an eligible
          // standby. Keep recovery and software-prepared encodes single.
          (_copy != null && (_attempts > 1 || !_remuxed)) ||
          _preloads != _Preloads.normal,
      'fresh': isStreamingMovie || _retried || _refreshed || restartParked,
      'favorNext': _favorNext,
      ..._window(),
    });
    final adapter = compatibility;
    if (mode == FeedPlaybackMode.movie &&
        source == null &&
        !isStreamingMovie &&
        !_alternative &&
        _video.uri.scheme == 'file' &&
        adapter is FeedStreamingCompatibility) {
      adapter.indexMovie(_video.uri);
    }
  }

  bool _current(int token) => _owns && token == _generation;
  int _invalidate() {
    final revision = _generation = ++_sequence;
    _audioInspection = null;
    _closeMovie();
    compatibility?.cancel();
    _previewRequest++;
    _audioRequest++;
    _temporarySpeed = null;
    _manualVariant = false;
    _pendingSeek = null;
    _pip = _enteringPip = _backgroundAudio = _changingAudio = false;
    _background = _inactive;
    _settle?.cancel();
    _retryTimer?.cancel();
    _watchdog?.cancel();
    _pipExit?.cancel();
    _pipExit = null;
    _caption.value = '';
    if (revision == _generation) _preparation.value = null;
    return revision;
  }

  void _closeMovie() {
    final stream = _stream;
    _stream = null;
    stream?.close();
  }

  Future<Object?> _receive(MethodCall call) async {
    if (call.method == 'movieRead') {
      final request = call.arguments as Map;
      final token = request['token'] as int;
      final offset = request['offset'] as int;
      final count = request['count'] as int;
      final stream = _stream;
      if (!_current(token) ||
          stream == null ||
          offset < 0 ||
          count <= 0 ||
          count > 262144 ||
          offset > stream.length - count) {
        return null;
      }
      try {
        final bytes = await stream.read(offset, count);
        if (_current(token) &&
            identical(stream, _stream) &&
            bytes?.length == count) {
          return bytes;
        }
      } on FeedPreparationException catch (error) {
        if (_current(token) && identical(stream, _stream)) _fail(error.reason);
      } on Exception {
        // Native read failure returns to ordinary local recovery.
      }
      return null;
    }
    await _receiveEvent(call);
    return null;
  }

  Future<void> _receiveEvent(MethodCall call) async {
    if (call.method != 'event') return;
    final m = call.arguments as Map;
    if (!_current(m['token'] as int)) return;
    final kind = m['kind'];
    if (kind == 'online') {
      if (!_reconnected && value.failure == FeedFailure.network) {
        _reconnected = true;
        _triedVideoWindows = false;
        _load();
      }
      return;
    }
    if (_recovering || value.phase == FeedPhase.failed) return;
    if (collectDiagnostics && (kind == 'state' || kind == 'error')) {
      final summary = m['diagnostics'];
      if (summary is String && summary.length <= 1400) {
        _nativeDiagnostics = summary;
      }
    }
    if (kind == 'caption') {
      _caption.value = m['text'] as String? ?? '';
      return;
    }
    if (kind == 'pip') {
      _pip = m['active'] == true;
      _enteringPip = false;
      _pipExit?.cancel();
      _pipExit = null;
      if (!_pip && _inactive) {
        // Android can leave PiP just before the activity regains focus.
        // Keep the slot through that handoff, but release on dismissal.
        final token = _generation;
        _pipExit = Timer(const Duration(milliseconds: 900), () {
          if (!_current(token)) return;
          _pipExit = null;
          _updateVisibility();
        });
      } else {
        _updateVisibility();
      }
      if (!_disposed) notifyListeners();
      return;
    }
    if (kind == 'remote') {
      switch (m['command']) {
        case 'pause':
          pause();
        case 'play':
          play();
        case 'stop':
          stop();
        case 'disableBackground':
          _backgroundAudio = false;
          _updateVisibility();
          if (!_disposed) notifyListeners();
      }
      return;
    }
    if (kind == 'error') {
      _fail(
        FeedFailure.values.firstWhere(
          (f) => f.name == m['failure'],
          orElse: () => FeedFailure.platform,
        ),
      );
      return;
    }
    if (kind == 'interrupted') {
      pause();
      return;
    }
    if (kind != 'state') return;
    if (isStreamingMovie &&
        !muted &&
        m['audioUnsupported'] == true &&
        m['audioSelected'] != true) {
      _fail(FeedFailure.unsupported);
      return;
    }
    if ((mode == FeedPlaybackMode.movie ||
            compatibility is FeedWindowedCompatibility) &&
        compatibility is FeedMovieCompatibility &&
        _video.uri.scheme == 'file' &&
        !_alternative &&
        !_triedAudio &&
        !muted &&
        m['audioUnsupported'] == true &&
        m['audioSelected'] != true) {
      _triedAudio = true;
      _fail(FeedFailure.unsupported, audioOnly: true);
      return;
    }
    final texture = m['texture'] as int?;
    if (texture != null &&
        (m['width'] as int? ?? 0) > 0 &&
        (m['height'] as int? ?? 0) > 0 &&
        _firstFrame == null) {
      _firstFrame = _firstFrameClock.elapsed;
      _firstFrameClock.stop();
      if (!isStreamingMovie && !_alternative && _rendition == null) {
        _rejectedPreloads.remove(_video.uri);
      }
      final adapter = compatibility;
      if (mode == FeedPlaybackMode.movie &&
          !isStreamingMovie &&
          adapter is FeedStreamingCompatibility) {
        adapter.cancel();
      }
    }
    final state = FeedPlayback(
      index: _index,
      id: _video.id,
      phase: FeedPhase.values.byName(m['phase'] as String),
      textureId: texture,
      width: m['width'] as int? ?? 0,
      height: m['height'] as int? ?? 0,
      rotation: m['rotation'] as int? ?? 0,
      position: Duration(milliseconds: m['position'] as int? ?? 0),
      duration: Duration(milliseconds: m['duration'] as int? ?? 0),
      buffered: Duration(milliseconds: m['buffered'] as int? ?? 0),
      firstFrame: _firstFrame,
      renderedFrames: m['frames'] as int? ?? 0,
      droppedFrames: m['dropped'] as int? ?? 0,
      decoder: m['decoder'] as String?,
      audioSelected: m['audioSelected'] as bool?,
      audioUnsupported: m['audioUnsupported'] == true,
      preparedId: m['prepared'] as String?,
      preloaded: List.unmodifiable(
        (m['preloaded'] as List? ?? const []).cast<String>(),
      ),
      playerCount: m['players'] as int? ?? 0,
      attempts: _attempts,
      usedAlternative: _alternative || isStreamingMovie,
      warmHit: m['warm'] == true,
      cacheHit: m['cached'] == true,
      isReversing: m['reverse'] == true,
      isSeekable: m['seekable'] == true,
    );
    final backgroundClock =
        _inactive && _backgroundAudio && !_pip && _firstFrame != null;
    if (state.phase == FeedPhase.ended && !state.hasFrame && !backgroundClock) {
      // An audio clock or a successful demux is insufficient for a video feed.
      _fail(FeedFailure.rendering);
      return;
    }
    // Audio can advance on a blank output. Only trust it after a confirmed
    // picture and an explicit switch to background audio.
    if (m['seekSerial'] == _seekSerial) _pendingSeek = null;
    if (_pendingSeek == null &&
        (backgroundClock ||
            state.hasFrame &&
                (!value.hasFrame ||
                    state.renderedFrames != value.renderedFrames))) {
      _resumeMs = state.position.inMilliseconds;
    }
    _health.sample(state, _now);
    final foreground = _shouldPlay && !_inactive && !_pip && speed <= 1;
    if (foreground && _health.underPressure) {
      if (_preloads == _Preloads.normal || _preloads == _Preloads.reduced) {
        // A transient burst during startup can pass. Only a light feed gets
        // one opportunity to resume compressed preloading. Another burst,
        // a user trim or an OS warning disables it for this selection.
        final canRecover =
            _preloads == _Preloads.normal &&
            mode == FeedPlaybackMode.feed &&
            !isStreamingMovie &&
            state.width * state.height <= 1920 * 1088;
        _trim(canRecover ? _Preloads.suspended : _Preloads.disabled);
      } else if (_health.overloaded && !_downgraded && _canDowngrade) {
        // Let Auto shed a manual override first. A later overload on the
        // automatic source can still fall back to a lighter file once.
        _downgraded = _rendition == null && !_manualVariant;
        _fail(FeedFailure.overloaded);
        return;
      }
    } else if (foreground &&
        _preloads == _Preloads.suspended &&
        _health.steady &&
        state.isPlaying &&
        state.hasFrame &&
        !state.isReversing &&
        state.textureId == _surface.value?.textureId &&
        state.playerCount == 1 &&
        !isStreamingMovie &&
        state.width * state.height <= 1920 * 1088) {
      _preloads = _Preloads.reduced;
      _send('window', {..._window(), 'single': true});
    }
    final next = m['preview'] as Map?;
    final nextId = state.preparedId;
    if (_preloads == _Preloads.normal &&
        nextId != null &&
        nextId != state.id &&
        next != null &&
        next['texture'] is int &&
        (next['width'] as int? ?? 0) > 0 &&
        (next['height'] as int? ?? 0) > 0) {
      _preview.show((
        id: nextId,
        textureId: next['texture'] as int,
        width: next['width'] as int,
        height: next['height'] as int,
        rotation: next['rotation'] as int? ?? 0,
      ), _readCrop(next['crop']));
    } else {
      _preview.value = null;
    }
    final ended = state.phase == FeedPhase.ended;
    if (ended) {
      _wantsPlay = false;
      if (backgroundClock) _resumeMs = 0;
      _endBackgroundAudio();
    }
    _publish(state, crop: _readCrop(m['crop']));
    final adapter = compatibility;
    final token = m['token'] as int;
    if (_current(token) &&
        adapter is FeedWindowedCompatibility &&
        !_checkedMissingAudio &&
        !_triedAudio &&
        !muted &&
        !_alternative &&
        !isStreamingMovie &&
        _rendition == null &&
        _video.uri.scheme == 'file' &&
        state.hasFrame &&
        !ended &&
        state.audioSelected == false &&
        !state.audioUnsupported) {
      _checkedMissingAudio = true;
      unawaited(_checkAudioLabel(adapter, token, state.textureId!));
    }
    if (ended && _inactive && _current(m['token'] as int)) {
      _updateVisibility();
    }
  }

  // Some demuxers silently omit an unknown audio sample entry. Keep the
  // picture playing unless a matching decoder configuration proves the error.
  Future<void> _checkAudioLabel(
    FeedWindowedCompatibility adapter,
    int token,
    int surface,
  ) async {
    final inspection = _audioInspection = Object();
    try {
      final stream = await adapter.repairMovieLabels(
        _video.uri,
        missingAudio: true,
      );
      if (stream == null) return;
      if (!_current(token) ||
          _audioInspection != inspection ||
          _recovering ||
          _inactive ||
          _held ||
          muted ||
          value.textureId != surface ||
          value.audioSelected != false ||
          value.phase == FeedPhase.ended ||
          stream.length <= 0) {
        stream.close();
        return;
      }
      _triedAudio = true;
      _load(stream: stream);
    } on Exception {
      // The audio inspection is optional. A genuinely silent file is playable.
    } finally {
      if (_audioInspection == inspection) _audioInspection = null;
    }
  }

  void _publish(FeedPlayback state, {Rect? crop}) {
    if (state.phase != FeedPhase.selecting) _outgoing.value = null;
    if (!state.hasFrame &&
        state.phase != FeedPhase.selecting &&
        !(state.phase == FeedPhase.preparing &&
            state.id == _preview.value?.id)) {
      _preview.value = null;
    }
    _surface.show(
      state.hasFrame
          ? (
              id: state.id!,
              textureId: state.textureId!,
              width: state.width,
              height: state.height,
              rotation: state.rotation,
            )
          : null,
      state.hasFrame ? crop : null,
    );
    value = state;
  }

  void _fail(FeedFailure issue, {bool audioOnly = false}) {
    if (!_owns || _recovering || value.phase == FeedPhase.failed) return;
    if (collectDiagnostics) {
      if (_failedAttempts.length == 2) _failedAttempts.removeAt(0);
      _failedAttempts.add(
        'attempt=$_attempts failure=${issue.name} positionMs=${value.position.inMilliseconds} '
        'alternative=${_alternative || isStreamingMovie}\n${_nativeDiagnostics ?? "no native details"}',
      );
      _nativeDiagnostics = null;
    }
    _audioInspection = null;
    _recovering = true;
    _watchdog?.cancel();
    if (!_firstFrameClock.isRunning) {
      _firstFrameClock
        ..reset()
        ..start();
    }
    final token = _generation;
    _send('release');
    _caption.value = '';
    _backgroundAudio = _pip = _enteringPip = false;
    _background = _inactive;
    if (isStreamingMovie) {
      // Only an explicitly playable original can safely return to video-only
      // playback. An indexed movie may have failed container admission too.
      final sound = _triedAudio;
      _closeMovie();
      if (_video.uri.isScheme('https') || _video.uri.isScheme('http')) {
        _finishNetworkStream(token, issue);
        return;
      }
      if (issue == FeedFailure.memoryPressure || issue == FeedFailure.thermal) {
        _finish(issue);
      } else {
        _pending();
        unawaited(
          _prepareCopy(
            token,
            issue,
            tryStream: false,
            audioOnly:
                sound &&
                issue != FeedFailure.decoderLost &&
                issue != FeedFailure.overloaded,
          ),
        );
      }
      return;
    }
    final failedRendition = _rendition;
    _rendition = null;
    if (audioOnly) {
      _pending();
      unawaited(_prepareCopy(token, issue, audioOnly: true));
      return;
    }
    if ((failedRendition != null || _manualVariant) &&
        issue != FeedFailure.memoryPressure &&
        issue != FeedFailure.decoderLost) {
      // A broken rendition or pinned adaptive stream should not strand
      // a previously working clip. Releasing the pool clears its overrides.
      _load();
      return;
    }
    // After an entire attempt produced no picture, prefer a different
    // source over waiting for the same blank timeline a second time.
    final canSwitch =
        issue == FeedFailure.rendering &&
        _firstFrame == null &&
        (_hasAlternative || _canPrepare);
    if (issue == FeedFailure.expired &&
        !_refreshed &&
        !_alternative &&
        refreshSource != null) {
      _refreshed = true;
      _pending();
      unawaited(_refresh(token));
    } else if (!canSwitch &&
        !_retried &&
        (issue == FeedFailure.decoder ||
            issue == FeedFailure.rendering ||
            issue == FeedFailure.stalled ||
            issue == FeedFailure.network)) {
      _retried = true;
      _pending();
      _retryTimer = Timer(
        Duration(milliseconds: issue == FeedFailure.network ? 700 : 100),
        () {
          if (_current(token)) _load();
        },
      );
    } else {
      _alternativeOrFinish(issue, failedRendition: failedRendition);
    }
  }

  void _finishNetworkStream(int token, FeedFailure issue) {
    if (issue == FeedFailure.expired && !_refreshed && refreshSource != null) {
      _refreshed = true;
      _triedVideoWindows = false;
      _pending();
      unawaited(_refresh(token));
    } else {
      _finish(issue);
    }
  }

  Future<void> _refresh(int token) async {
    try {
      final fresh = await refreshSource!(
        _video,
      ).timeout(const Duration(seconds: 8));
      if (!_current(token)) return;
      if (fresh != null &&
          ['https', 'http'].contains(fresh.scheme) &&
          fresh.userInfo.isEmpty &&
          fresh.host.isNotEmpty) {
        // A range request for the original can expire after the alternate
        // already failed. Reopen the refreshed source without retrying it.
        _alternative = false;
        _replacement = fresh;
        _load();
        return;
      }
    } catch (_) {
      // A rejected refresh belongs only to this clip.
    }
    if (_current(token)) _alternativeOrFinish(FeedFailure.expired);
  }

  void _pending() => _publish(
    FeedPlayback(
      index: _index,
      id: _video.id,
      phase: FeedPhase.buffering,
      attempts: _attempts,
      usedAlternative: _alternative || isStreamingMovie,
    ),
  );

  void _alternativeOrFinish(FeedFailure issue, {Uri? failedRendition}) {
    // A host can offer the same lower-cost URL in both its quality menu
    // and its fallback. Do not try it again after a resource failure.
    if (_hasAlternative && _video.alternative != failedRendition) {
      _triedAlternative = _alternative = true;
      _retried = false;
      _load();
      return;
    }
    final stalledOpening =
        issue == FeedFailure.stalled &&
        _firstFrame == null &&
        compatibility is FeedWindowedCompatibility &&
        _video.uri.scheme == 'file';
    if (_canPrepare &&
        (stalledOpening ||
            {
              FeedFailure.unsupported,
              FeedFailure.corrupt,
              FeedFailure.decoder,
              FeedFailure.decoderLost,
              FeedFailure.rendering,
              FeedFailure.overloaded,
            }.contains(issue))) {
      final token = _generation;
      _pending();
      unawaited(_prepareCopy(token, issue));
      return;
    }
    _finish(issue);
  }

  // A successful result is handed off exactly once. Every asynchronous
  // boundary rechecks the selection before trying another decoder or source.
  Future<bool> _tryMovieStream(
    int token,
    Uri source,
    FeedStreamingCompatibility adapter,
    MovieRecovery recovery,
  ) async {
    bool accept(FeedMovieStream? stream, MovieRecovery mode) {
      if (!_current(token)) {
        stream?.close();
        return true;
      }
      if (stream == null) return false;
      if (stream.length <= 0) {
        stream.close();
        return false;
      }
      if (mode == MovieRecovery.software && _copy != null) {
        // This stream replaces a rejected remux. Resume from the original
        // timeline, and do not reopen that file on a later fallback.
        _rejectedRemux = true;
        _copy = null;
        _alternative = false;
      }
      _retried = false;
      _load(stream: stream, windowMode: mode);
      return true;
    }

    final audioOnly = recovery == MovieRecovery.audio;
    if (recovery != MovieRecovery.software) {
      if (adapter is FeedWindowedCompatibility) {
        final labels = await adapter.repairMovieLabels(
          source,
          missingAudio: audioOnly,
        );
        if (accept(labels, MovieRecovery.repackage)) return true;
        if (audioOnly && defaultTargetPlatform == TargetPlatform.android) {
          final sound = await adapter.openMovieWindows(
            source,
            recovery: recovery,
          );
          if (accept(sound, MovieRecovery.audio)) return true;
        }
      }
      final indexed = await adapter.openMovie(source);
      if (accept(indexed, MovieRecovery.repackage)) return true;
    }
    if (audioOnly ||
        _triedVideoWindows ||
        !adapter.allowSoftwareVideo ||
        adapter is! FeedWindowedCompatibility) {
      return false;
    }
    final video = await adapter.openMovieWindows(source, recovery: recovery);
    // A packaging attempt may defer to a lossless remux without ever
    // starting a video encoder. Keep the software attempt available.
    if (_current(token) &&
        (video != null || recovery == MovieRecovery.software)) {
      _triedVideoWindows = true;
    }
    return accept(video, MovieRecovery.software);
  }

  Future<void> _prepareCopy(
    int token,
    FeedFailure issue, {
    bool audioOnly = false,
    bool tryStream = true,
  }) async {
    if (!_current(token)) return;
    try {
      final source = _replacement ?? _video.uri;
      final adapter = compatibility!;
      if ((source.isScheme('https') || source.isScheme('http')) &&
          adapter is FeedRangeCompatibility &&
          adapter.usesNetworkWindows(source)) {
        // A network source is never handed to the local indexer. Reuse
        // the same stream handoff and generation checks as a local file.
        _rejectedPreloads.add(_video.uri);
        if (_rejectedPreloads.length > 8) {
          _rejectedPreloads.remove(_rejectedPreloads.first);
        }
        _preparation.value = (
          stage: FeedPreparationStage.inspecting,
          fraction: null,
        );
        if (!_current(token)) return;
        if (tryStream &&
            await _tryMovieStream(
              token,
              source,
              adapter,
              MovieRecovery.software,
            )) {
          return;
        }
        if (!_current(token)) return;
        if (issue == FeedFailure.overloaded) {
          _load();
        } else {
          _finish(issue);
        }
        return;
      }
      final local =
          (mode == FeedPlaybackMode.movie ||
              adapter is FeedWindowedCompatibility) &&
          source.scheme == 'file' &&
          adapter is FeedMovieCompatibility;
      // A rejected container can appear as a parser or decoder error.
      // Never retry the same bitstream after a service crash or overload.
      final forceEncode =
          _copy != null ||
          _rejectedRemux ||
          (local
              ? issue == FeedFailure.decoderLost ||
                    issue == FeedFailure.overloaded ||
                    issue == FeedFailure.stalled && adapter.allowSoftwareVideo
              : issue != FeedFailure.unsupported);
      final Future<Uri?> job;
      if (local) {
        if (forceEncode && !adapter.allowSoftwareVideo) {
          _finish(issue);
          return;
        }
        _preparation.value = (
          stage: FeedPreparationStage.inspecting,
          fraction: null,
        );
        if (!_current(token)) return;
        final recovery = audioOnly
            ? MovieRecovery.audio
            : forceEncode
            ? MovieRecovery.software
            : MovieRecovery.repackage;
        // If an indexed picture cannot decode, never claim the same index
        // again. Try a bounded video conversion before a completed file.
        // An audio-only repair must preserve the playable picture.
        final afterIndex =
            !tryStream &&
            !audioOnly &&
            !_triedVideoWindows &&
            adapter is FeedWindowedCompatibility &&
            adapter.allowSoftwareVideo;
        if ((tryStream || afterIndex) &&
            adapter is FeedStreamingCompatibility) {
          final handled = await _tryMovieStream(
            token,
            source,
            adapter,
            afterIndex ? MovieRecovery.software : recovery,
          );
          if (handled || !_current(token)) return;
        }
        job = adapter.prepareMovie(
          source,
          recovery: recovery,
          onProgress: (progress) {
            if (_current(token) && _recovering && _preparation.value != null) {
              _preparation.value = progress;
            }
          },
        );
      } else {
        job = forceEncode && adapter is FeedRemuxCompatibility
            ? adapter.transcode(source)
            : adapter.prepare(source);
      }
      final copy = _localCopy(
        source,
        await job.timeout(
          local && mode == FeedPlaybackMode.movie
              ? const Duration(hours: 3)
              : const Duration(seconds: 35),
        ),
      );
      if (!_current(token)) return;
      if (copy != null &&
          copy != _copy &&
          !(forceEncode &&
              adapter is FeedRemuxCompatibility &&
              adapter.isRemuxed(copy))) {
        _copy = copy;
        _alternative = true;
        _retried = false;
        _load();
        return;
      }
    } on FeedPreparationException catch (error) {
      if (_current(token) &&
          !(audioOnly && error.reason == FeedFailure.storage)) {
        compatibility?.cancel();
        if (error.reason == FeedFailure.expired &&
            (_video.uri.isScheme('https') || _video.uri.isScheme('http'))) {
          _finishNetworkStream(token, error.reason);
        } else {
          _finish(error.reason);
        }
        return;
      }
    } catch (_) {
      // The native reason is more useful to a consumer than a conversion error.
    }
    if (_current(token)) {
      compatibility?.cancel();
      if (audioOnly || issue == FeedFailure.overloaded) {
        // A copy that exceeds the budget must not strand a playable original.
        _load();
      } else {
        _finish(issue);
      }
    }
  }

  void _finish(FeedFailure issue) {
    if (compatibility is FeedStreamingCompatibility) compatibility?.cancel();
    _recovering = false;
    _preparation.value = null;
    _publish(
      FeedPlayback(
        index: _index,
        id: _video.id,
        phase: FeedPhase.failed,
        failure: issue,
        attempts: _attempts,
        usedAlternative: _alternative || isStreamingMovie,
      ),
    );
  }

  /// Restarts the current selection if this controller owns the player pool.
  void retry() {
    _checkAlive();
    if (_owns) _start();
  }

  /// Commits the next entry and updates [FeedPlayback.index] for the pager.
  ///
  /// Returns `false` at the end of the feed or after losing ownership.
  bool next() {
    if (!canGoNext) return false;
    settle(_index + 1);
    return true;
  }

  bool previous() {
    if (!canGoPrevious) return false;
    settle(_index - 1);
    return true;
  }

  void togglePlayPause() {
    _checkAlive();
    if (value.phase == FeedPhase.failed) {
      retry();
    } else if (value.isReversing || playWhenReady) {
      pause();
    } else {
      play();
    }
  }

  /// Restart the current seekable clip on the same player. Returns false
  /// when no visible, seekable picture is available.
  bool replay() {
    _checkAlive();
    if (!_ready || !value.isSeekable || _inactive || _pip) return false;
    endFastForward();
    seekTo(Duration.zero);
    play();
    return true;
  }

  void pause() {
    final changed = playWhenReady;
    _wantsPlay = false;
    _previewRequest++;
    _endBackgroundAudio();
    endFastForward();
    if (_owns && !_held) _send('pause');
    if (_inactive) _updateVisibility();
    if (changed && _owns) notifyListeners();
  }

  void play() {
    _checkAlive();
    final changed = !_wantsPlay;
    _wantsPlay = true;
    _previewRequest++;
    _health.reset(_now);
    if (!_owns && _index >= 0) {
      select(_index);
    } else if (_owns && _shouldPlay && value.phase != FeedPhase.failed) {
      _send('play');
    }
    if (changed && playWhenReady) notifyListeners();
  }

  void seekTo(Duration position) {
    if (!_owns ||
        _held ||
        position.isNegative ||
        value.phase == FeedPhase.failed) {
      return;
    }
    _health.reset(_now);
    _previewRequest++;
    _resumeMs = _clampMs(position.inMilliseconds);
    _pendingSeek = _resumeMs;
    _caption.value = '';
    _send('seek', {'position': _resumeMs, 'serial': ++_seekSerial});
  }

  int _clampMs(int ms) {
    final end = value.duration.inMilliseconds;
    return end > 0 ? ms.clamp(0, end) : (ms < 0 ? 0 : ms);
  }

  void seekForward([Duration by = const Duration(seconds: 10)]) => _jump(by, 1);

  void seekBackward([Duration by = const Duration(seconds: 10)]) =>
      _jump(by, -1);

  void _jump(Duration by, int direction) {
    if (by.isNegative) throw ArgumentError.value(by, 'by');
    final ms = _pendingSeek ?? value.position.inMilliseconds;
    seekTo(
      Duration(milliseconds: _clampMs(ms + direction * by.inMilliseconds)),
    );
  }

  void setLooping(bool enabled) {
    _checkAlive();
    if (_loop == enabled) return;
    _loop = enabled;
    if (_owns && !_held) _send('loop', {'loop': enabled});
    notifyListeners();
  }

  void mute() => setVolume(0);
  void unmute() => setVolume(_audibleVolume);
  void toggleMute() => muted ? unmute() : mute();

  void setVolume(double volume) {
    _checkAlive();
    if (!volume.isFinite || volume < 0 || volume > 1) {
      throw RangeError.value(volume);
    }
    if (volume > 0) _audibleVolume = volume;
    _volume = volume;
    if (muted) {
      if (_audioInspection != null) {
        // A subsequent unmute can request a new inspection. It must not
        // revive a conversion that the user already cancelled.
        _audioInspection = null;
        _checkedMissingAudio = false;
        compatibility?.cancel();
      }
      _endBackgroundAudio();
    }
    if (_owns && !_held) _send('volume', {'volume': volume});
    if (_inactive) _updateVisibility();
    notifyListeners();
  }

  static void _checkSpeed(double rate) {
    if (!rate.isFinite || rate < 0.1 || rate > 4) throw RangeError.value(rate);
  }

  void setSpeed(double speed) {
    _checkAlive();
    _checkSpeed(speed);
    _speed = speed;
    _temporarySpeed = null;
    if (_owns && !_held) _send('speed', {'speed': speed});
    notifyListeners();
  }

  /// Temporary press-and-hold speed from 0.1× to 4×, including slow motion.
  /// Call again to change the rate without replacing the user's normal speed.
  /// Release with [endFastForward].
  /// Pausing, leaving the clip or losing focus also cancels the hold.
  void fastForward([double rate = 2]) {
    _checkAlive();
    _checkSpeed(rate);
    if (!_ready || _inactive) return;
    _temporarySpeed = rate;
    _send('speed', {'speed': rate});
    if (!_wantsPlay || value.phase == FeedPhase.ended) play();
    notifyListeners();
  }

  void endFastForward() {
    if (_temporarySpeed == null) return;
    _temporarySpeed = null;
    if (_owns && !_held) _send('speed', {'speed': _speed});
    notifyListeners();
  }

  /// Optional controls may be unavailable for a specific stream or device.
  /// A refusal or a late reply must never take down the playback session.
  Future<T?> _query<T>(
    String method, [
    Map<String, Object> data = const {},
  ]) async {
    if (!_owns ||
        _held ||
        _recovering ||
        _background ||
        value.phase == FeedPhase.failed) {
      return null;
    }
    final token = _generation;
    try {
      final result = await _channel
          .invokeMethod<T>(method, {'token': token, ...data})
          .timeout(const Duration(seconds: 6));
      return _current(token) && !_recovering && value.phase != FeedPhase.failed
          ? result
          : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  /// Samples the active native playback clock once, e.g. when marking a cue.
  /// Use [FeedPlayback.position] for continuous UI updates. Returns null if
  /// the output is unavailable or a selection or seek supersedes the read.
  Future<Duration?> readPosition() async {
    if (!_ready || _pendingSeek != null) return null;
    final seek = _seekSerial;
    final texture = value.textureId;
    final ms = await _query<int>('position');
    if (ms == null ||
        ms < 0 ||
        !_ready ||
        _seekSerial != seek ||
        value.textureId != texture) {
      return null;
    }
    return Duration(milliseconds: ms);
  }

  /// Pause and advance by one picture on a seekable clip.
  Future<bool> stepForward() => _step(1);
  Future<bool> stepBackward() => _step(-1);

  Future<bool> _step(int direction) async {
    if (!_ready || !value.isSeekable || _inactive || _pip) return false;
    pause();
    _pendingSeek = null;
    _caption.value = '';
    return await _query<bool>('step', {'direction': direction}) == true;
  }

  /// Silent rewind. Uses the same decoder, stops at zero, and never loops.
  /// [play] returns to normal forward playback at the previous speed.
  Future<bool> playReverse([double rate = 1]) async {
    if (!rate.isFinite || rate < 0.25 || rate > 3) throw RangeError.value(rate);
    if (!_ready || !value.isSeekable || _inactive || _pip) return false;
    pause();
    _pendingSeek = null;
    _caption.value = '';
    return await _query<bool>('reverse', {'speed': rate}) == true;
  }

  /// Returns a bounded JPEG for a seek preview. Requests superseded by
  /// another preview or a selection change complete with null.
  Future<Uint8List?> thumbnailAt(Duration position, {int maxSize = 240}) async {
    RangeError.checkValueInInterval(maxSize, 32, 512, 'maxSize');
    if (!_ready ||
        !value.isSeekable ||
        value.isReversing ||
        position.isNegative ||
        _inactive ||
        _pip) {
      return null;
    }
    final request = ++_previewRequest;
    // Several pointer updates can arrive synchronously. Drop superseded
    // timestamps before allocating an image generator or crossing the channel.
    await Future<void>.value();
    if (request != _previewRequest || !_ready || _inactive || _pip) return null;
    final bytes = await _query<Uint8List>('thumbnail', {
      'position': _clampMs(position.inMilliseconds),
      'size': maxSize,
    });
    return request == _previewRequest ? bytes : null;
  }

  Future<FeedTracks> getTracks() async {
    if (!_ready) return const FeedTracks._();
    final selection = _generation;
    final data = await _query<List<dynamic>>('tracks');
    if (!_current(selection) || !_ready) return const FeedTracks._();
    return FeedTracks._parse(selection, data ?? const [], _video, _rendition);
  }

  /// Pass null to restore the player's automatic audio choice.
  Future<bool> selectAudioTrack(FeedTrack? track) =>
      _track(FeedTrackType.audio, track);

  /// Pass null to turn off subtitle output.
  Future<bool> selectSubtitleTrack(FeedTrack? track) =>
      _track(FeedTrackType.subtitle, track);

  /// Pass null to return to the original source and automatic quality.
  Future<bool> setQuality(FeedTrack? track) =>
      _track(FeedTrackType.video, track);

  Future<bool> _track(FeedTrackType type, FeedTrack? track) async {
    if (!_ready ||
        _inactive ||
        _pip ||
        (track != null &&
            (track.type != type || !_current(track._selection)))) {
      return false;
    }
    if (type == FeedTrackType.video &&
        (track?._source != null || _rendition != null)) {
      if (track != null && _video.qualities[track._key] != track._source) {
        return false;
      }
      if (_rendition == track?._source) return true;
      _rendition = track?._source;
      _resumeMs = _pendingSeek ?? value.position.inMilliseconds;
      _retried = _refreshed = _reconnected = _downgraded = false;
      _preloads = _Preloads.normal;
      _triedAlternative = _alternative = false;
      _triedAudio = _triedVideoWindows = _rejectedRemux = false;
      _copy = _replacement = null;
      _attempts = 0;
      _firstFrameClock
        ..reset()
        ..start();
      _load();
      return true;
    }
    if (type == FeedTrackType.subtitle) _caption.value = '';
    final selection = _generation;
    final applied =
        await _query<bool>('track', {
          'type': type.name,
          if (track != null) 'key': track._key,
        }) ==
        true;
    if (applied && _current(selection) && type == FeedTrackType.video) {
      _manualVariant = track != null;
    }
    return applied;
  }

  /// These opt-ins belong to the active clip, and reset on replacement.
  Future<bool> setBackgroundAudio(bool enabled) async {
    // A disable must reach the native service even if its startup has not
    // replied yet. Only the latest request can commit the resulting state.
    if (!_owns ||
        enabled &&
            (_changingAudio ||
                !_ready ||
                _inactive ||
                !_wantsPlay ||
                muted ||
                !value.isPlaying ||
                value.isReversing ||
                value.audioSelected != true)) {
      return false;
    }
    final token = _generation;
    final request = ++_audioRequest;
    _changingAudio = true;
    final accepted =
        await _query<bool>('backgroundAudio', {'enabled': enabled}) == true;
    if (!_current(token) || request != _audioRequest) return false;
    _changingAudio = false;
    if (!accepted) return false;
    _backgroundAudio = enabled;
    _updateVisibility();
    if (!_disposed) notifyListeners();
    return true;
  }

  // An in-flight service start must not outlive a pause, mute or end event.
  void _endBackgroundAudio() {
    if (!_backgroundAudio && !_changingAudio) return;
    _audioRequest++;
    _backgroundAudio = _changingAudio = false;
    unawaited(_query<bool>('backgroundAudio', {'enabled': false}));
  }

  Future<bool> isPictureInPictureSupported() async =>
      await _query<bool>('pipSupported') == true;

  Future<bool> enterPictureInPicture() async {
    if (!_ready || _enteringPip || _pip || _inactive || value.isReversing) {
      return false;
    }
    final token = _generation;
    _enteringPip = true;
    notifyListeners();
    final started = await _query<bool>('enterPip') == true;
    if (!_current(token)) return false;
    if (_enteringPip) {
      _enteringPip = false;
      _pip = started;
      _updateVisibility();
      if (!_disposed) notifyListeners();
    }
    return _pip;
  }

  Future<bool> exitPictureInPicture() async {
    if (!_pip && !_enteringPip) return false;
    return await _query<bool>('exitPip') == true;
  }

  /// Releases speculative work and trims the adapter's temporary data.
  ///
  /// A foreground preparation in progress is canceled and reports
  /// [FeedFailure.memoryPressure]. An active virtual stream can keep playing.
  void trimMemory() => _trim(_Preloads.disabled);

  void _trim(_Preloads preloads) {
    if (_disposed) return;
    _preloads = preloads;
    _audioInspection = null;
    _previewRequest++;
    _outgoing.value = null;
    _preview.value = null;
    if (_owns && _preparation.value != null) {
      // Flutter on iOS also sends memoryPressure on entering the background.
      // It may arrive between inactive and hidden. Cancel immediately and
      // recheck the budget on resume, as with the normal hidden transition.
      if (_inactive && !_background) {
        compatibility?.trim(keep: _replacement ?? _video.uri);
        _updateVisibility();
        return;
      }
      // Preparation already released the player. Revoke its generation so
      // a completion racing the pressure signal cannot allocate a decoder.
      _invalidate();
      compatibility?.trim();
      _finish(FeedFailure.memoryPressure);
      return;
    }
    compatibility?.cancel();
    if (_index >= 0) compatibility?.trim(keep: _replacement ?? _video.uri);
    if (_owns) _send('trim');
  }

  @override
  void didHaveMemoryPressure() => trimMemory();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final inactive = state != AppLifecycleState.resumed;
    // Android's first full-screen hint can take focus while the app stays
    // visible. Preparation has already released the player. Keep that work,
    // defer any new decoder until resume, and still cancel on hidden/paused.
    final preparing = _owns && _preparation.value != null;
    if (preparing && state == AppLifecycleState.inactive && !_background) {
      _inactive = true;
      return;
    }
    if (inactive == _inactive &&
        state != AppLifecycleState.detached &&
        !(preparing && inactive && !_background)) {
      return;
    }
    _inactive = inactive;
    if (!inactive || state == AppLifecycleState.detached) {
      _pipExit?.cancel();
      _pipExit = null;
    }
    if (inactive) endFastForward();
    if (state == AppLifecycleState.detached) {
      _pip = _enteringPip = _backgroundAudio = false;
    }
    _updateVisibility();
  }

  void _updateVisibility() {
    if (_pipExit != null && _inactive) return;
    final keep =
        _owns &&
        !_held &&
        !_recovering &&
        (_pip || _enteringPip || (_backgroundAudio && !muted && _wantsPlay));
    final hidden = _inactive && !keep;
    if (keep || (_owns && !_background && !_inactive)) {
      _health.reset(_now);
      _send('visibility', {'visible': !_inactive, 'pip': _pip || _enteringPip});
    }
    if (_background == hidden) return;
    _background = hidden;
    if (!_owns || value.phase == FeedPhase.failed) return;
    if (hidden) {
      if (_waitingForSelection) {
        // The host has not committed a page to restore on foregrounding.
        stop();
        return;
      }
      if (_preparation.value != null || isStreamingMovie) {
        _triedAudio = _triedVideoWindows = false;
      }
      if (_held) {
        _start();
        _send('release');
        return;
      }
      _send('release');
      _invalidate();
      _held = false;
      _publish(
        FeedPlayback(
          index: _index,
          id: _video.id,
          phase: FeedPhase.paused,
          position: Duration(milliseconds: _resumeMs),
        ),
      );
    } else {
      _firstFrameClock
        ..reset()
        ..start();
      _load();
    }
  }

  void _send(String method, [Map<String, Object> payload = const {}]) {
    final token = _generation;
    unawaited(
      _channel
          .invokeMethod<void>(method, {'token': token, ...payload})
          .catchError((Object error) {
            if (method != 'release' && _current(token)) {
              _fail(FeedFailure.platform);
            }
          }),
    );
  }

  void _checkAlive() {
    if (_disposed) throw StateError('This feed has been disposed');
  }

  void _revoke() {
    _resetDiagnostics();
    _send('release');
    _invalidate();
    _held = false;
    _initialPositionMs = null;
    _committedIndex = -1;
    _previousStep = 0;
    _favorNext = false;
    _owner = null;
    _channel.setMethodCallHandler(null);
    _publish(const FeedPlayback());
  }

  /// Releases this controller's playback and clears remembered positions.
  ///
  /// Call [select] to start again or [dispose] to release the adapter too.
  void stop() {
    if (_owns) _revoke();
    _rejectedPreloads.clear();
    _positions.clear();
    _index = -1;
  }

  @override
  void dispose() {
    if (_disposed) return;
    WidgetsBinding.instance.removeObserver(this);
    if (_owns) {
      _send('release');
      _owner = null;
      _channel.setMethodCallHandler(null);
    }
    _invalidate();
    _disposed = true;
    compatibility?.dispose();
    _outgoing.dispose();
    _caption.dispose();
    _preparation.dispose();
    _preview.dispose();
    _surface.dispose();
    super.dispose();
  }
}
