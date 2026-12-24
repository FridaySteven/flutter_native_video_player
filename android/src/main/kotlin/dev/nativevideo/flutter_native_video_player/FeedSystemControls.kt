package dev.nativevideo.flutter_native_video_player

import android.app.Activity
import android.app.PictureInPictureParams
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.os.SystemClock
import android.util.Rational
import androidx.media3.common.util.UnstableApi
import kotlin.math.roundToInt

/** The only native controls are the OS's mandatory PiP and notification
 * surfaces. All transport commands flow through the same Flutter owner. */
@UnstableApi
internal class FeedSystemControls(
    private val app: Context, private val activity: () -> Activity?,
    private val slot: FeedSlot, private val emit: (Map<String, Any>) -> Unit
) {
    private val main = Handler(Looper.getMainLooper())
    private var session: MediaSession? = null
    private var audio = false
    private var audioReply: ((Boolean) -> Unit)? = null
    private var audioStop: ResultReceiver? = null
    private var audioId = 0
    private var pip = false
    private var pipReply: ((Boolean) -> Unit)? = null
    private var until = 0L
    private var closed = false

    private fun remote(command: String) {
        if (!closed) emit(mapOf("kind" to "remote", "command" to command))
    }

    private fun ensureSession(): MediaSession {
        session?.let { return it }
        return MediaSession(app, "NativeFeedPlayback").also { media ->
            session = media
            media.setCallback(object : MediaSession.Callback() {
                override fun onPlay() = remote("play")
                override fun onPause() = remote("pause")
                override fun onStop() = remote("stop")
            }, main)
            media.setMetadata(MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, app.applicationInfo.loadLabel(app.packageManager).toString())
                .putLong(MediaMetadata.METADATA_KEY_DURATION, slot.player.duration.coerceAtLeast(0))
                .build())
            update()
            media.isActive = true
        }
    }

    fun update() {
        val media = session ?: return
        val player = slot.player
        val playing = player.isPlaying && !slot.reversing
        val state = if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        media.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or
                PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_STOP)
            .setState(state, player.currentPosition, if (playing) player.playbackParameters.speed else 0f)
            .build())
    }

    private fun releaseUnused() {
        if (!pip && pipReply == null && !audio && audioReply == null) {
            session?.release()
            session = null
        }
    }

    @Suppress("DEPRECATION")
    private fun serviceConfigured(): Boolean {
        return try {
            val info = app.packageManager.getServiceInfo(ComponentName(app, FeedAudioService::class.java), 0)
            fun granted(name: String) = app.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED
            if (!info.enabled || info.exported) return false
            if (Build.VERSION.SDK_INT >= 28 && !granted("android.permission.FOREGROUND_SERVICE")) return false
            if (Build.VERSION.SDK_INT >= 29 &&
                info.foregroundServiceType and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK == 0) {
                return false
            }
            Build.VERSION.SDK_INT < 34 || granted("android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK")
        } catch (_: PackageManager.NameNotFoundException) { false }
          catch (_: RuntimeException) { false }
    }

    fun background(enabled: Boolean, reply: (Boolean) -> Unit) {
        if (!enabled) {
            endAudio()
            reply(true)
            return
        }
        if (audio || audioReply != null || !slot.player.isPlaying || slot.player.volume <= 0 ||
            !serviceConfigured()) {
            reply(audio)
            return
        }
        val request = ++audioId
        audioReply = reply
        val callback = object : ResultReceiver(main) {
            @Suppress("DEPRECATION")
            override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                val stop = resultData?.getParcelable<ResultReceiver>("stop")
                if (closed || request != audioId) {
                    // Even a cancelled start must post its foreground
                    // notification before Android will allow a safe stop.
                    stop?.send(0, null)
                    return
                }
                if (resultCode == 1 && stop != null) {
                    audioStop = stop
                    audio = true
                    val ready = audioReply
                    audioReply = null
                    ready?.invoke(true)
                } else {
                    val wasEnabled = audio
                    endAudio()
                    if (wasEnabled) remote("disableBackground")
                }
            }
        }
        try {
            val intent = Intent(app, FeedAudioService::class.java)
                .putExtra("session", ensureSession().sessionToken).putExtra("result", callback)
            val component = if (Build.VERSION.SDK_INT >= 26) app.startForegroundService(intent)
                else app.startService(intent)
            if (component == null) endAudio()
            else main.postDelayed({
                if (request == audioId && audioReply != null) endAudio()
            }, 3500)
        } catch (_: RuntimeException) { endAudio() }
    }

    private fun endAudio() {
        if (!audio && audioReply == null) return
        audioId++
        audio = false
        val ready = audioReply
        audioReply = null
        audioStop?.send(0, null)
        audioStop = null
        releaseUnused()
        ready?.invoke(false)
    }

    fun supportsPip() = Build.VERSION.SDK_INT >= 26 && activity()?.isFinishing == false &&
        app.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    fun enter(reply: (Boolean) -> Unit) {
        val host = activity()
        if (Build.VERSION.SDK_INT < 26 || host == null || !supportsPip() || pipReply != null ||
            pip || !slot.first || slot.reversing) { reply(false); return }
        val video = slot.player.videoSize
        val ratio = (video.width.toDouble() * video.pixelWidthHeightRatio / video.height)
            .takeIf { it.isFinite() && it > 0 }?.coerceIn(0.42, 2.38) ?: 1.0
        pipReply = reply
        try {
            ensureSession()
            val params = PictureInPictureParams.Builder()
                .setAspectRatio(Rational((ratio * 1000).roundToInt(), 1000)).build()
            if (host.enterPictureInPictureMode(params)) {
                until = SystemClock.elapsedRealtime() + 3000
                main.post(checkPip)
                return
            }
        } catch (_: RuntimeException) { /* The host or the OS denied PiP. */ }
        finishPip()
    }

    // FlutterActivity doesn't expose Activity.onPictureInPictureModeChanged
    // to plugins. Observe the mode only between explicit entry and exit.
    private val checkPip = object : Runnable {
        override fun run() {
            if (closed) return
            val host = activity()
            if (host?.isInPictureInPictureMode == true && !host.isDestroyed) {
                if (!pip) {
                    pip = true
                    val ready = pipReply
                    pipReply = null
                    emit(mapOf("kind" to "pip", "active" to true))
                    ready?.invoke(true)
                }
                main.postDelayed(this, 200)
            } else if (!pip && SystemClock.elapsedRealtime() < until) {
                main.postDelayed(this, 60)
            } else finishPip()
        }
    }

    private fun finishPip() {
        val ready = pipReply
        pipReply = null
        val wasActive = pip
        pip = false
        releaseUnused()
        if (wasActive && !closed) emit(mapOf("kind" to "pip", "active" to false))
        ready?.invoke(false)
    }

    fun exit(): Boolean {
        val host = activity() ?: return false
        if (!host.isInPictureInPictureMode || !pip) return false
        // Android expands an existing PiP task by bringing it back to front.
        return try {
            host.startActivity(Intent(host, host.javaClass).addFlags(
                Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP))
            true
        } catch (_: RuntimeException) { false }
    }

    fun close() {
        closed = true
        main.removeCallbacksAndMessages(null)
        endAudio()
        finishPip()
    }
}
