package dev.nativevideo.flutter_native_video_player

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.session.MediaController
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ResultReceiver

/** Opt-in foreground notification for the engine's existing player. No
 * playback survives destruction of the owning Flutter engine or task.
 * A host enables it by declaring this service and its permissions. */
class FeedAudioService : Service() {
    private var controller: MediaController? = null
    private var receiver: ResultReceiver? = null
    private var showingPlay: Boolean? = null
    private var events: MediaController.Callback? = null
    private var latestStart = 0
    // Use only an explicit service icon. An adaptive launcher icon does
    // not provide a usable monochrome mask in the notification shade.
    @Suppress("DEPRECATION")
    private val notificationIcon by lazy(LazyThreadSafetyMode.NONE) {
        val resource = try {
            packageManager.getServiceInfo(ComponentName(this, FeedAudioService::class.java), 0).icon
        } catch (_: PackageManager.NameNotFoundException) { 0 }
        resource.takeIf { it != 0 } ?: android.R.drawable.ic_media_play
    }

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStart = startId
        val token = intent?.getParcelableExtra<MediaSession.Token>("session")
        val callback = intent?.getParcelableExtra<ResultReceiver>("result")
        if (intent?.action != null) {
            val current = controller
            if (current == null) stopSelf(startId)
            else if (current.sessionToken == token) {
                when (intent.action) {
                    "play" -> current.transportControls.play()
                    "pause" -> current.transportControls.pause()
                }
            }
            return START_NOT_STICKY
        }
        if (token == null || callback == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        events?.let { controller?.unregisterCallback(it) }
        receiver?.send(0, null)
        receiver = callback
        // Promote first, even when a swipe has already closed the session.
        // Cancelling startForegroundService before promotion crashes the app.
        if (!show(token, true)) return START_NOT_STICKY
        try {
            val current = MediaController(this, token)
            controller = current
            val listener = object : MediaController.Callback() {
                override fun onSessionDestroyed() {
                    if (controller === current) stopSelf(latestStart)
                }
                override fun onPlaybackStateChanged(state: PlaybackState?) {
                    if (controller !== current) return
                    val playing = state?.state == PlaybackState.STATE_PLAYING
                    if (playing != showingPlay) show(token, playing)
                }
            }
            events = listener
            current.registerCallback(listener)
            val stop = object : ResultReceiver(Handler(Looper.getMainLooper())) {
                override fun onReceiveResult(code: Int, data: Bundle?) {
                    // A delayed cancellation can only stop its own session.
                    if (controller === current) stopSelf(latestStart)
                }
            }
            callback.send(1, Bundle().apply { putParcelable("stop", stop) })
        } catch (_: RuntimeException) {
            callback.send(0, null)
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    private fun show(token: MediaSession.Token, playing: Boolean): Boolean {
        val title = applicationInfo.loadLabel(packageManager)
        return try {
            val channel = "native_video_playback"
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(channel, title, NotificationManager.IMPORTANCE_LOW))
                Notification.Builder(this, channel)
            } else Notification.Builder(this)
            val action = if (playing) "pause" else "play"
            val icon = if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
            val command = Intent(this, FeedAudioService::class.java).setAction(action).putExtra("session", token)
            val options = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val control = PendingIntent.getService(this, 0, command, options)
            packageManager.getLaunchIntentForPackage(packageName)?.let {
                builder.setContentIntent(PendingIntent.getActivity(this, 0, it, options))
            }
            val notification = builder.setSmallIcon(notificationIcon)
                .setContentTitle(title).setCategory(Notification.CATEGORY_TRANSPORT)
                .setOnlyAlertOnce(true).setOngoing(playing)
                .addAction(icon, action, control)
                .setStyle(Notification.MediaStyle().setMediaSession(token).setShowActionsInCompactView(0))
                .build()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(0x46454544, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            } else startForeground(0x46454544, notification)
            showingPlay = playing
            true
        } catch (_: RuntimeException) {
            receiver?.send(0, null)
            stopSelf(latestStart)
            false
        }
    }

    override fun onDestroy() {
        events?.let { controller?.unregisterCallback(it) }
        events = null
        controller = null
        receiver?.send(0, null)
        receiver = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
