package dev.nativevideo.flutter_native_video_player

import android.os.SystemClock
import android.os.Handler
import android.os.Looper
import android.os.DeadObjectException
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.Tracks
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.ExoTimeoutException
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.mediacodec.MediaCodecDecoderException
import androidx.media3.exoplayer.source.MediaSource
import io.flutter.view.TextureRegistry.SurfaceTextureEntry

@UnstableApi
internal class FeedSlot(
    val player: ExoPlayer, private val texture: SurfaceTextureEntry, private val owner: FeedPool,
    private val admission: CodecAdmission
) : Player.Listener, AnalyticsListener {
    val tracks = FeedTracks(player, admission)
    private val renderer = (0 until player.rendererCount)
        .firstNotNullOfOrNull { player.getRenderer(it) as? FeedVideoRenderer }
    private val main = Handler(Looper.getMainLooper())
    private var reverseRate = 0f
    private var reverseOrigin = 0L
    private var reverseStart = 0L
    private var lastReverseSeek = 0L
    private var waitingForPicture = false
    private var audioOnly = false
    private var seekSerial = 0L
    private var initialMs = 0L
    private var lastSeekMs: Long? = null
    private var lastError: String? = null
    val output: Surface? get() = surface
    val reversing: Boolean get() = reverseRate > 0
    val seekable: Boolean get() = player.isCurrentMediaItemSeekable && player.duration > 0
    var item: MediaItem = MediaItem.EMPTY
        private set
    var first = false
        private set
    var failed = false
        private set
    private var closed = false
    private var surface: Surface? = null
    private var attachedAt = 0L
    var decoder: String? = null
        private set
    var decoderStartedAt: Long? = null
        private set
    private var volume = 0f
    private var audioEnabled = true
    private var rejectedAudio = false
    private var handlesFocus = false
    private var speculating = false
    private var selection: Long? = null
    private var loop = false
    private val window = Timeline.Window()

    // FeedSelector checks all speculative tracks before they are selected.
    // A selection can be ready before MediaCodec reports its first buffer.
    val canPromote: Boolean
        get() = !failed && !closed && player.currentMediaItem == item &&
            (first || player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO))

    init {
        player.addListener(this)
        player.addAnalyticsListener(this)
        player.setHandleAudioBecomingNoisy(true)
        // SurfaceTexture applies the decoder's per-buffer transform, including
        // the visible crop, texel inset and rotation. Some SurfaceProducer
        // backends expose the padded hardware buffer without this transform.
        val output = Surface(texture.surfaceTexture())
        try {
            player.setVideoSurface(output)
            surface = output
        } catch (e: Exception) {
            output.release()
            throw e
        }
    }

    fun load(value: MediaItem, source: MediaSource, position: Long, warm: Boolean, audible: Boolean = false) {
        selection = null
        resetControls()
        initialMs = position
        lastError = null
        speculating = warm
        (player.trackSelector as FeedSelector).speculative = warm
        player.volume = 0f
        // A direct autoplay replacement can keep playWhenReady and audio focus.
        // Hold/park and non-playing selections are paused separately.
        if (warm) player.pause()
        rejectedAudio = false
        selectAudio(audible && !warm)
        attachedAt = SystemClock.elapsedRealtime()
        item = value
        loop = false
        player.repeatMode = Player.REPEAT_MODE_OFF
        // Media3 can retain a compatible decoder across source replacement.
        // Lifetime is tracked by the initialization and release callbacks.
        first = false
        failed = false
        player.setMediaSource(source, position)
        player.prepare()
    }

    fun ownsPicture(token: Long?) = token != null && selection == token &&
        first && surface != null && player.playbackState == Player.STATE_READY

    fun activate(token: Long, loop: Boolean, level: Float, speed: Float, play: Boolean) {
        selection = token
        speculating = false
        (player.trackSelector as FeedSelector).speculative = false
        setLooping(loop)
        player.setPlaybackSpeed(speed)
        setVolume(level)
        player.playWhenReady = play
    }

    fun setLooping(enabled: Boolean) {
        loop = enabled
        player.repeatMode = if (loop && first && !reversing) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
    }

    fun setAudioOnly(enabled: Boolean) {
        if (audioOnly == enabled) return
        audioOnly = enabled
        player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_VIDEO, enabled).build()
        if (enabled) player.volume = volume
    }

    fun resetControls() {
        stopReverse()
        tracks.reset()
        setAudioOnly(false)
        seekSerial = 0
        lastSeekMs = null
    }

    fun seek(position: Long, serial: Long = 0) {
        stopReverse()
        lastSeekMs = position
        player.seekTo(position.coerceAtLeast(0))
        seekSerial = serial
    }

    // Media3 has no negative playback rate. Rewind the one paused player,
    // waiting for each output before requesting another seek. A slow codec
    // skips intervals instead of building a backlog of pending seeks.
    private val rewind = object : Runnable {
        override fun run() {
            if (!reversing || !owner.current(this@FeedSlot) || failed || closed) return
            val now = SystemClock.elapsedRealtime()
            if (now - lastReverseSeek >= 2500) {
                stopReverse()
                owner.changed(this@FeedSlot)
                return
            }
            if (player.playbackState == Player.STATE_BUFFERING ||
                (waitingForPicture && now - lastReverseSeek < 300)) {
                main.postDelayed(this, 32)
                return
            }
            val target = (reverseOrigin - ((now - reverseStart) * reverseRate).toLong()).coerceAtLeast(0)
            lastReverseSeek = now
            waitingForPicture = true
            player.seekTo(target)
            if (target > 0) main.postDelayed(this, 66) else stopReverse()
            owner.changed(this@FeedSlot)
        }
    }

    fun reverse(rate: Float): Boolean {
        if (!seekable || player.currentPosition <= 0 || rate !in 0.25f..3f) return false
        stopReverse()
        player.pause()
        player.repeatMode = Player.REPEAT_MODE_OFF
        player.volume = 0f
        reverseOrigin = player.currentPosition
        reverseStart = SystemClock.elapsedRealtime()
        lastReverseSeek = reverseStart
        reverseRate = rate
        main.postDelayed(rewind, 66)
        return true
    }

    fun stopReverse() {
        if (!reversing) return
        main.removeCallbacks(rewind)
        reverseRate = 0f
        waitingForPicture = false
        setLooping(loop)
        player.volume = if (first && !speculating) volume else 0f
    }

    fun setVolume(level: Float) {
        volume = level
        selectAudio(!rejectedAudio && !speculating && level > 0f)
        if (handlesFocus != (level > 0f)) {
            handlesFocus = level > 0f
            player.setAudioAttributes(AudioAttributes.DEFAULT, handlesFocus)
        }
        player.volume = if ((first || audioOnly) && !speculating && !reversing) level else 0f
    }

    private fun selectAudio(enabled: Boolean) {
        if (enabled == audioEnabled) return
        audioEnabled = enabled
        player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, !enabled)
            .build()
    }

    fun hold() {
        stopReverse()
        player.volume = 0f
        player.pause()
    }

    fun park() {
        resetControls()
        speculating = true
        (player.trackSelector as FeedSelector).speculative = true
        hold()
        setVolume(0f)
    }

    private fun matches(event: AnalyticsListener.EventTime): Boolean {
        if (closed || failed || event.timeline.isEmpty ||
            event.windowIndex !in 0 until event.timeline.windowCount) return false
        return event.timeline.getWindow(event.windowIndex, window).mediaItem == item
    }

    override fun onRenderedFirstFrame(
        eventTime: AnalyticsListener.EventTime, output: Any, renderTimeMs: Long
    ) {
        if (!matches(eventTime) || output !== surface || surface?.isValid != true ||
            renderTimeMs < attachedAt) return
        // Media3 can fall back to the current window for a queued callback
        // whose old period has already left the analytics queue. A reused
        // surface and an equal item alone cannot prove frame ownership.
        val period = eventTime.mediaPeriodId ?: return
        if (player.currentMediaItem != item ||
            player.currentTimeline.getIndexOfPeriod(period.periodUid) == C.INDEX_UNSET) return
        first = true
        waitingForPicture = false
        if (loop && !reversing) player.repeatMode = Player.REPEAT_MODE_ONE
        if (!reversing && !speculating && owner.current(this)) player.volume = volume
        owner.changed(this)
    }

    override fun onVideoDecoderInitialized(
        eventTime: AnalyticsListener.EventTime, decoderName: String,
        initializedTimestampMs: Long, initializationDurationMs: Long
    ) {
        if (matches(eventTime)) {
            decoder = decoderName
            decoderStartedAt = initializedTimestampMs
        }
    }

    override fun onVideoDecoderReleased(eventTime: AnalyticsListener.EventTime, decoderName: String) {
        if (decoder == decoderName) {
            decoder = null
            decoderStartedAt = null
        }
    }

    override fun onTracksChanged(tracks: Tracks) {
        if (closed || failed || tracks.isEmpty || player.currentMediaItem != item) return
        if (!audioOnly && !tracks.isTypeSelected(C.TRACK_TYPE_VIDEO)) {
            val limited = (player.trackSelector as FeedSelector).memoryLimited
            fail(if (limited) "memoryPressure" else "unsupported")
        }
    }

    override fun onCues(cueGroup: CueGroup) {
        if (!owner.current(this) || player.currentMediaItem != item || failed || reversing ||
            C.TRACK_TYPE_TEXT in player.trackSelectionParameters.disabledTrackTypes) return
        owner.caption(this, cueGroup.cues.take(16).mapNotNull { it.text?.take(2048) }
            .joinToString("\n").take(4096))
    }

    override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
        if (!playWhenReady && owner.current(this) &&
            (reason == Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_BECOMING_NOISY ||
                reason == Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_FOCUS_LOSS)) {
            owner.interrupted()
        }
    }

    override fun onEvents(player: Player, events: Player.Events) {
        if (closed || failed || player.currentMediaItem != item) return
        if (events.containsAny(Player.EVENT_PLAYBACK_STATE_CHANGED, Player.EVENT_IS_PLAYING_CHANGED,
                Player.EVENT_VIDEO_SIZE_CHANGED, Player.EVENT_POSITION_DISCONTINUITY,
                Player.EVENT_PLAY_WHEN_READY_CHANGED, Player.EVENT_TRACKS_CHANGED)) {
            owner.changed(this)
        }
    }

    override fun onPlayerError(error: PlaybackException) {
        if (closed) {
            if ((error.cause as? ExoTimeoutException)?.timeoutOperation ==
                ExoTimeoutException.TIMEOUT_OPERATION_RELEASE) {
                admission.cooldown.releaseTimedOut(renderer?.configuringDecoder ?: decoder)
            }
            return
        }
        if (failed || player.currentMediaItem != item) return
        if (owner.collectDiagnostics) lastError = PlaybackDiagnostics.error(error)
        val causes = generateSequence<Throwable>(error) { it.cause }.take(8).toList()
        val http = causes.filterIsInstance<HttpDataSource.InvalidResponseCodeException>().firstOrNull()
        val problem = when {
            causes.any { it is PictureMemoryException } -> "memoryPressure"
            http?.responseCode in listOf(401, 403, 410) -> "expired"
            // DEAD_OBJECT (-EPIPE) is a dead codec service. Replaying the
            // same stream through it immediately can kill its replacement too.
            causes.any { it is DeadObjectException ||
                (it is MediaCodecDecoderException && it.errorCode == -32) } -> "decoderLost"
            error.errorCode in listOf(
                PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES,
                PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED,
                PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
                PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED
            ) -> "unsupported"
            error.errorCode in 4000..5999 -> "decoder"
            error.errorCode in 3000..3999 -> "corrupt"
            error.errorCode in 2000..2999 &&
                item.localConfiguration?.uri?.scheme in listOf("http", "https") -> "network"
            else -> "platform"
        }
        // Capability checks can succeed before the decoder or the device's
        // AudioTrack rejects the actual channel layout. Expose this track
        // once to the audio adapter. Leave transient writes and service
        // failures to the normal error path.
        val audioStart = error.errorCode in 4000..4999 ||
            error.errorCode == PlaybackException.ERROR_CODE_AUDIO_TRACK_INIT_FAILED ||
            error.errorCode == PlaybackException.ERROR_CODE_AUDIO_TRACK_OFFLOAD_INIT_FAILED
        if (problem in listOf("decoder", "unsupported") && audioStart &&
            error is ExoPlaybackException && error.type == ExoPlaybackException.TYPE_RENDERER &&
            MimeTypes.isAudio(error.rendererFormat?.sampleMimeType) &&
            player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO) &&
            !rejectedAudio && !speculating && !audioOnly && owner.current(this)) {
            val token = selection
            val target = surface
            if (token != null && target?.isValid == true) {
                rejectedAudio = true
                main.post {
                    if (owner.currentSlot(token) !== this || surface !== target ||
                        !target.isValid || player.currentMediaItem != item || player.playerError !== error) return@post
                    selectAudio(false)
                    player.prepare()
                    owner.changed(this)
                }
                return
            }
        }
        fail(problem)
    }

    private fun fail(problem: String) {
        if (closed || failed) return
        failed = true
        player.volume = 0f
        owner.error(this, problem)
    }

    fun diagnostics(observation: SeekMapDiagnostics?): String =
        PlaybackDiagnostics.snapshot(player, decoder, observation, lastError, initialMs, lastSeekMs,
            seekSerial, surface?.isValid == true)

    fun snapshot(): MutableMap<String, Any?> {
        val counters = player.videoDecoderCounters
        counters?.ensureUpdated()
        val size = player.videoSize
        val tracks = player.currentTracks
        val width = PlaybackPolicy.displayWidth(size.width, size.pixelWidthHeightRatio)
        val phase = when {
            reversing -> "playing"
            player.playbackState == Player.STATE_ENDED -> "ended"
            !first && player.playbackState != Player.STATE_READY -> "preparing"
            !player.playWhenReady -> "paused"
            player.playbackState == Player.STATE_BUFFERING -> "buffering"
            player.playbackSuppressionReason != Player.PLAYBACK_SUPPRESSION_REASON_NONE -> "paused"
            else -> "playing"
        }
        return mutableMapOf(
            "phase" to phase, "decoder" to if (first) decoder else null,
            "reverse" to reversing, "seekable" to seekable, "seekSerial" to seekSerial,
            "audioSelected" to tracks.isTypeSelected(C.TRACK_TYPE_AUDIO),
            "audioUnsupported" to (rejectedAudio || tracks.containsType(C.TRACK_TYPE_AUDIO) &&
                !tracks.isTypeSupported(C.TRACK_TYPE_AUDIO)),
            "texture" to if (first && surface?.isValid == true && width > 0 && size.height > 0) texture.id() else null,
            "width" to width, "height" to size.height, "rotation" to 0,
            "duration" to player.duration.coerceAtLeast(0),
            "position" to player.currentPosition.coerceAtLeast(0),
            "buffered" to player.bufferedPosition.coerceAtLeast(0),
            "frames" to (counters?.renderedOutputBufferCount ?: 0),
            "dropped" to (counters?.droppedBufferCount ?: 0)
        )
    }

    fun close() {
        if (closed) return
        closed = true
        main.removeCallbacksAndMessages(null)
        // Media3 reports a release timeout to Player.Listener synchronously
        // before clearing listeners. The closed slot publishes no events.
        player.removeAnalyticsListener(this)
        try { player.release() } finally {
            surface?.release()
            surface = null
            texture.release()
        }
    }
}
