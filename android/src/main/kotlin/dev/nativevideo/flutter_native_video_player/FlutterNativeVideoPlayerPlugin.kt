package dev.nativevideo.flutter_native_video_player

import android.app.Activity
import android.app.ActivityManager
import android.os.Build
import android.os.PowerManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

@UnstableApi
class FlutterNativeVideoPlayerPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    private var activity: Activity? = null
    private var system: FeedSystemControls? = null

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }
    override fun onDetachedFromActivity() {
        activity = null
        closeSystem()
    }
    private lateinit var binding: FlutterPlugin.FlutterPluginBinding
    private lateinit var channel: MethodChannel
    private val main = Handler(Looper.getMainLooper())
    private var pool: FeedPool? = null
    private val cooldown = DecoderCooldown(SystemClock::elapsedRealtime)
    private lateinit var frames: FrameReader
    private var lastToken = 0L
    private var registered = false
    private val callback = object : ConnectivityManager.NetworkCallback() {
        private var offline = true
        override fun onLost(network: Network) { offline = true }
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            val online = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            if (online && offline) main.post {
                if (registered) channel.invokeMethod("event", mapOf("kind" to "online", "token" to lastToken))
            }
            offline = !online
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        this.binding = binding
        channel = MethodChannel(binding.binaryMessenger, "flutter_native_video_player")
        frames = FrameReader(binding.applicationContext, channel)
        channel.setMethodCallHandler(this)
        val connectivity = binding.applicationContext.getSystemService(ConnectivityManager::class.java)
        registered = try {
            connectivity.registerDefaultNetworkCallback(callback)
            true
        } catch (_: RuntimeException) { false }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            val args = call.arguments as Map<*, *>
            when (call.method) {
                "resources" -> {
                    val app = binding.applicationContext
                    val memory = ActivityManager.MemoryInfo()
                    app.getSystemService(ActivityManager::class.java).getMemoryInfo(memory)
                    val hot = Build.VERSION.SDK_INT >= 29 &&
                        app.getSystemService(PowerManager::class.java).currentThermalStatus >=
                            PowerManager.THERMAL_STATUS_SEVERE
                    result.success(mapOf(
                        "freeBytes" to app.cacheDir.usableSpace,
                        "availableMemory" to (memory.availMem - memory.threshold).coerceAtLeast(0L),
                        "hot" to hot,
                        "constrained" to (hot || memory.lowMemory ||
                            memory.availMem - memory.threshold < 64L * 1024 * 1024)
                    ))
                    return
                }
                "activate" -> {
                    closeSystem()
                    lastToken = (args["token"] as Number).toLong()
                    val player = pool ?: FeedPool(binding.applicationContext,
                        binding.textureRegistry, binding.flutterAssets, frames, cooldown, channel) {
                            if (it["kind"] == "state") system?.update()
                            channel.invokeMethod("event", it)
                        }
                        .also { pool = it }
                    player.activate(args)
                }
                "release" -> release()
                "backgroundAudio", "pipSupported", "enterPip", "exitPip" -> {
                    val id = (args["token"] as Number).toLong()
                    val slot = pool?.currentSlot(id)
                    if (slot == null) { result.success(false); return }
                    val controls = system ?: FeedSystemControls(binding.applicationContext, { activity }, slot) {
                        if (slot === pool?.currentSlot(id)) {
                            channel.invokeMethod("event", it + ("token" to id))
                        }
                    }.also { system = it }
                    when (call.method) {
                        "pipSupported" -> result.success(controls.supportsPip())
                        "enterPip" -> controls.enter(result::success)
                        "exitPip" -> result.success(controls.exit())
                        "backgroundAudio" -> controls.background(args["enabled"] == true, result::success)
                    }
                    return
                }
                "position", "tracks", "track", "step", "thumbnail", "reverse" -> {
                    try {
                        pool?.query(call.method, args, result::success) ?: result.success(null)
                    } catch (_: Exception) { result.success(null) }
                    return
                }
                "hold" -> {
                    if (lastToken == (args["token"] as Number).toLong()) closeSystem()
                    pool?.control(call.method, args)
                }
                "window", "pause", "play", "volume", "speed", "trim", "seek", "loop", "visibility" ->
                    pool?.control(call.method, args)
                else -> { result.notImplemented(); return }
            }
            result.success(null)
        } catch (e: Exception) {
            release()
            result.error("playback", e.javaClass.simpleName, null)
        }
    }

    private fun closeSystem() {
        system?.close()
        system = null
    }

    private fun release() {
        closeSystem()
        val old = pool
        pool = null
        old?.close()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        if (registered) {
            registered = false
            binding.applicationContext.getSystemService(ConnectivityManager::class.java)
                .unregisterNetworkCallback(callback)
        }
        main.removeCallbacksAndMessages(null)
        release()
        frames.close()
    }
}
