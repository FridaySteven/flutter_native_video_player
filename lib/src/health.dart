import 'models.dart';

/// All timestamps come from one monotonic clock. Never infer a stalled
/// picture from pixel colours (e.g. an intentionally black opening frame).
class PlaybackHealth {
  int _frames = 0;
  int _position = 0;
  int _buffer = 0;
  bool _hasDuration = false;
  int _lastFrame = 0;
  int _lastVisible = 0;
  int _lastMovement = 0;
  int _lastData = 0;
  int _start = 0;
  int _lastEvent = 0;
  int _dropStart = 0;
  int _baseFrames = 0;
  int _baseDrops = 0;
  int? _sampleTexture;
  int _badWindows = 0;
  int _steadyWindows = 0;
  bool _waiting = true;

  bool get underPressure => _badWindows >= 1;
  bool get overloaded => _badWindows >= 2;
  bool get steady => _steadyWindows >= 2;

  void reset(int now) {
    _waiting = true;
    _dropStart = now;
    _sampleTexture = null;
    _baseFrames = _baseDrops = _badWindows = _steadyWindows = 0;
    _frames = _position = _buffer = 0;
    _hasDuration = false;
    _start = _lastFrame = _lastVisible = _lastMovement = _lastData =
        _lastEvent = now;
  }

  void sample(FeedPlayback value, int now) {
    final waiting =
        value.phase == FeedPhase.preparing ||
        value.phase == FeedPhase.buffering;
    if (waiting != _waiting) {
      _waiting = waiting;
      _lastData = _lastFrame = _lastMovement = now;
    }
    final rendered = value.renderedFrames - _baseFrames;
    final dropped = value.droppedFrames - _baseDrops;
    // Native counters can keep increasing across an output replacement.
    // Drop and recovery windows must describe a single visible texture.
    final replaced =
        _sampleTexture != null && _sampleTexture != value.textureId;
    _sampleTexture = value.textureId;
    if (!value.isPlaying ||
        !value.hasFrame ||
        replaced ||
        rendered < 0 ||
        dropped < 0) {
      _dropStart = now;
      _baseFrames = value.renderedFrames;
      _baseDrops = value.droppedFrames;
      _badWindows = _steadyWindows = 0;
    } else if (now - _dropStart >= 700) {
      // Evaluate consecutive intervals, never the cumulative rate after a
      // seek. A single late frame must not trigger a rendition change.
      // On a 60 Hz output, a 120 fps source can omit every second frame
      // while still filling every display interval.
      final atDisplayRate = rendered * 1000 >= (now - _dropStart) * 54;
      _badWindows =
          !atDisplayRate && dropped >= 6 && dropped * 4 >= rendered + dropped
          ? _badWindows + 1
          : 0;
      // A stationary or repeatedly interrupted output is not recovery. Wait
      // for two full intervals delivering pictures with at most 10% loss.
      _steadyWindows =
          rendered >= 6 && (atDisplayRate || dropped * 10 <= rendered + dropped)
          ? _steadyWindows + 1
          : 0;
      _dropStart = now;
      _baseFrames = value.renderedFrames;
      _baseDrops = value.droppedFrames;
    }
    if (value.renderedFrames != _frames) _lastFrame = now;
    if (value.hasFrame) _lastVisible = now;
    if (value.position.inMilliseconds != _position) _lastMovement = now;
    if (!_hasDuration && value.duration > Duration.zero) {
      _hasDuration = true;
      _lastData = now;
    }
    if (value.buffered.inMilliseconds > _buffer) _lastData = now;
    _lastEvent = now;
    _frames = value.renderedFrames;
    _position = value.position.inMilliseconds;
    _buffer = value.buffered.inMilliseconds;
  }

  FeedFailure? check(
    FeedPlayback value,
    int now, {
    bool retryRemote = false,
    bool retryLocalOpening = false,
  }) {
    if (value.phase == FeedPhase.ended || value.phase == FeedPhase.paused) {
      return null;
    }
    if (now - _lastEvent > 12000) return FeedFailure.stalled;
    // A running decoder is not evidence that the Flutter texture is bound.
    // This clock survives loop boundaries, including very short clips.
    if (!value.hasFrame &&
        now - _lastVisible >= 5000 &&
        (value.isPlaying || _frames > 0 || _position > 2000)) {
      return FeedFailure.rendering;
    }
    if (value.phase == FeedPhase.buffering ||
        value.phase == FeedPhase.preparing) {
      // A local source can stall before the player even reports tracks.
      // Require evidence of a native opening, then allow one early retry.
      if (retryLocalOpening &&
          !value.hasFrame &&
          (value.playerCount > 0 ||
              value.duration > Duration.zero && value.audioSelected != null) &&
          now - _lastData >= 4000 &&
          now - _lastMovement >= 4000 &&
          now - _lastFrame >= 4000) {
        return FeedFailure.stalled;
      }
      // Reopen an interrupted stream sooner when all three progress signals
      // have stopped. Leave the longer timeout for cold opens, seeks before
      // the first picture, local decoders and the single recovery attempt.
      if (retryRemote &&
          value.hasFrame &&
          _position > 0 &&
          now - _lastData >= 4000 &&
          now - _lastMovement >= 4000 &&
          now - _lastFrame >= 4000) {
        return FeedFailure.stalled;
      }
      if (now - _lastData >= 12000 ||
          now - _start >= 30000 && !value.hasFrame) {
        return FeedFailure.stalled;
      }
      // A stream may report buffering while the audio clock is advancing.
      if (_position > 2000 &&
          now - _lastMovement < 1000 &&
          now - _lastFrame > 5000) {
        return FeedFailure.rendering;
      }
      return null;
    }
    if (value.phase == FeedPhase.playing) {
      if (now - _lastMovement >= 5000) return FeedFailure.stalled;
      if (now - _lastFrame >= 5000) return FeedFailure.rendering;
    }
    return null;
  }
}
