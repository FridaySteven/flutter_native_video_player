package dev.nativevideo.flutter_native_video_player

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.net.toUri
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterAssets
import io.flutter.view.TextureRegistry

@UnstableApi
internal class FeedPool(
    private val app: Context, private val textures: TextureRegistry, private val assets: FlutterAssets,
    private val frames: FrameReader,
    private val cooldown: DecoderCooldown,
    channel: io.flutter.plugin.common.MethodChannel,
    private val emit: (Map<String, Any?>) -> Unit
) {
    private val main = Handler(Looper.getMainLooper())
    private val activity = app.getSystemService(ActivityManager::class.java)
    private val power = app.getSystemService(PowerManager::class.java)
    private val network = app.getSystemService(ConnectivityManager::class.java)
    private val memory = ActivityManager.MemoryInfo().also { activity.getMemoryInfo(it) }
    private val constrained = activity.isLowRamDevice || memory.totalMem < 4000L * MIB
    private val sources = FeedSources(app, constrained, cooldown, channel) { item ->
        if (!closed && !held && item in neighbors) {
            tryWarm()
            report()
        }
    }
    private var active: FeedSlot? = null
    val collectDiagnostics get() = sources.collectDiagnostics
    private var lastDiagnostic: String? = null
    private var standby: FeedSlot? = null
        set(value) {
            sources.admission.paired = value != null
            field = value
        }
    private var token = 0L
    private var single = true
    private var held = false
    private var closed = false
    private var switching = false
    private var visible = true
    private var request = 0L
    private var suppressStandby = false
    private var freshSource = false
    private var preloading = false
    private var warmTried = false
    private var warmHit = false
    private var cacheHit = false
    private var neighbors = emptyList<MediaItem>()
    private var changedAt = 0L
    private var interruptedAt: Long? = null
    private var lastOverlapAt: Long? = null
    private var pending: Map<*, *>? = null
    private val startLatest = Runnable {
        val args = pending ?: return@Runnable
        pending = null
        if (closed || token != (args["token"] as Number).toLong()) return@Runnable
        try {
            commit(args)
        } catch (_: Exception) {
            // The method call already returned. Use the usual owned error
            // path so Dart releases this pool before a retry.
            held = true
            emit(mapOf("token" to token, "kind" to "error", "failure" to "platform"))
        }
    }
    private var standbyStarted = 0L
    private var favorNext = false
    private var pressureUntil = 0L
    private val timer = object : Runnable {
        override fun run() {
            if (closed || held) return
            val slot = active ?: return
            if (slot.failed) return
            val counters = slot.player.videoDecoderCounters
            if (standby != null && (!secondAllowed() ||
                    slot.player.videoFormat?.let {
                        !PlaybackPolicy.lightAvc(it.sampleMimeType, it.width, it.height, it.frameRate)
                    } == true ||
                    (standby?.first == false && SystemClock.elapsedRealtime() - standbyStarted > 3000) ||
                    (counters?.maxConsecutiveDroppedBufferCount ?: 0) >= 5)) {
                trim()
            }
            if (visible && slot.first && slot.player.playbackState == Player.STATE_READY &&
                SystemClock.elapsedRealtime() - changedAt >= 160 &&
                (slot.player.totalBufferedDuration >= 450 ||
                    slot.player.bufferedPosition >= slot.player.duration && slot.player.duration > 0)) {
                if (!preloading) {
                    preloading = true
                    sources.update(slot.item, neighbors, true)
                }
                tryWarm()
            }
            val idle = slot.player.playbackState == Player.STATE_ENDED ||
                (!slot.player.playWhenReady && slot.first)
            if (idle) discardStandby(rearm = true)
            report()
            val elapsed = SystemClock.elapsedRealtime() - changedAt
            if (!idle) main.postDelayed(this, if (favorNext && elapsed < 180) 180 - elapsed else 250)
        }
    }

    private fun secondAllowed(): Boolean {
        if (single || !visible || frames.busy || suppressStandby || constrained || cooldown.active ||
            SystemClock.elapsedRealtime() < pressureUntil) return false
        activity.getMemoryInfo(memory)
        val hot = Build.VERSION.SDK_INT >= 29 &&
            power.currentThermalStatus >= PowerManager.THERMAL_STATUS_MODERATE
        return PlaybackPolicy.allowSecond(activity.isLowRamDevice, memory.totalMem / MIB,
            memory.availMem / MIB, hot, power.isPowerSaveMode, memory.lowMemory)
    }

    private fun slot(): FeedSlot {
        val texture = textures.createSurfaceTexture()
        val player = try { sources.player() } catch (e: Exception) {
            texture.release()
            throw e
        }
        return try { FeedSlot(player, texture, this, sources.admission) } catch (e: Exception) {
            player.release()
            texture.release()
            throw e
        }
    }

    private fun tryWarm() {
        if (closed || held || switching || !preloading || warmTried) return
        val now = active ?: return
        val next = neighbors.firstOrNull() ?: return
        val reverseWindow = if (favorNext) 160 else 450
        if (standby?.item == next || standby != null &&
            SystemClock.elapsedRealtime() - changedAt < reverseWindow) return
        if (next !in sources.loaded || !now.first || now.failed || !secondAllowed()) return
        if (!now.player.isPlaying || now.player.totalBufferedDuration < 450) return
        val format = now.player.videoFormat ?: return
        val decoder = now.decoder ?: return
        warmTried = true
        if (!FeedSelector.mayWarm(app, format, decoder)) return
        try {
            val other = standby ?: slot()
            standbyStarted = SystemClock.elapsedRealtime()
            standby = other
            other.load(next, sources.source(next), 0, true)
        } catch (_: Exception) {
            discardStandby()
            pressureUntil = SystemClock.elapsedRealtime() + 60000
        }
    }

    private fun item(map: Map<*, *>): MediaItem {
        val original = (map["uri"] as String).toUri()
        val uri = if (original.scheme == "asset") {
            val path = requireNotNull(original.path).removePrefix("/")
            Uri.Builder().scheme("asset").path("/" + assets.getAssetFilePathByName(path)).build()
        } else original
        return MediaItem.Builder().setMediaId(map["id"] as String).setUri(uri).apply {
            if (map["range"] == true && uri.scheme in listOf("http", "https")) setTag(true)
        }.build()
    }

    private fun window(args: Map<*, *>, playing: MediaItem): List<MediaItem> {
        val metered = try { network.isActiveNetworkMetered } catch (_: SecurityException) { true }
        val count = PlaybackPolicy.preloadCount(constrained, metered && playing.localConfiguration
            ?.uri?.scheme in listOf("http", "https"))
        return (args["neighbors"] as List<*>).take(count).map { item(it as Map<*, *>) }
            .filter { it.localConfiguration?.uri != playing.localConfiguration?.uri }
            .distinctBy { it.localConfiguration?.uri }
    }

    fun activate(args: Map<*, *>) {
        val previous = active
        val now = SystemClock.elapsedRealtime()
        val delay = PlaybackPolicy.openingDelay(
            elapsedMs = now - changedAt,
            opening = previous != null && !previous.first,
            immediate = previous == null || previous.failed || standby != null || args["fresh"] == true ||
                previous.first && previous.item.mediaId == (args["item"] as Map<*, *>)["id"],
            decoderAgeMs = previous?.decoderStartedAt?.let { now - it },
            burstMs = interruptedAt?.let { now - it },
            lastOverlapMs = lastOverlapAt?.let { now - it }
        )
        if (previous != null && delay > 0) {
            // Explicit settle calls can outrun MediaCodec even after Flutter
            // has coalesced gesture events. Never queue every crossed clip.
            if (!held) {
                held = true
                main.removeCallbacks(timer)
                cancelReads()
                previous.hold()
            }
            token = (args["token"] as Number).toLong()
            if (interruptedAt == null) interruptedAt = now else lastOverlapAt = now
            main.removeCallbacks(startLatest)
            pending = args
            main.postDelayed(startLatest, delay)
            return
        }
        takePending()
        commit(args)
    }

    private fun takePending(): Map<*, *>? {
        val args = pending ?: return null
        pending = null
        main.removeCallbacks(startLatest)
        return args
    }

    private fun commit(args: Map<*, *>) {
        interruptedAt = null
        val target = item(args["item"] as Map<*, *>)
        val fresh = args["fresh"] == true
        val volume = (args["volume"] as Number).toFloat()
        val play = args["play"] == true
        val position = (args["position"] as Number).toLong().coerceAtLeast(0)
        val resume = (args["resumeToken"] as? Number)?.toLong()
        main.removeCallbacks(timer)
        switching = true
        try {
            cancelReads()
            visible = true
            freshSource = fresh
            suppressStandby = false
            token = (args["token"] as Number).toLong()
            single = args["single"] == true
            sources.collectDiagnostics = args["diagnostics"] == true
            lastDiagnostic = null
            favorNext = args["favorNext"] == true
            held = false
            preloading = false
            warmTried = false
            neighbors = window(args, target)
            val spare = standby
            val same = active?.let { it.item == target && !it.tracks.pinned && !it.failed && it.first &&
                it.player.playbackState == Player.STATE_READY && !fresh &&
                (position == 0L || it.ownsPicture(resume)) } == true
            val promote = spare != null && spare.item == target && spare.canPromote &&
                !fresh && (position == 0L || spare.ownsPicture(resume)) && secondAllowed()
            cacheHit = promote || (!fresh && target in sources.loaded)
            warmHit = same || (promote && spare.first)
            if (same) {
                // A -> B -> A before B settled. The paused decoder still owns
                // the correct frame. Do not flush or reopen the media.
                if (single || standby?.item != neighbors.firstOrNull()) discardStandby()
                active?.resetControls()
            } else if (promote) {
                standby = null
                val previous = active
                previous?.hold()
                active = spare
                // Keep the reverse frame briefly, then recycle this same
                // player for the next lightweight neighbor. Never allocate a third.
                if (previous != null && previous.item in neighbors && previous.first &&
                    !previous.failed && !previous.tracks.pinned && previous.player.playbackState == Player.STATE_READY &&
                    previous.decoder != null &&
                    previous.player.videoFormat?.let { FeedSelector.mayWarm(app, it, previous.decoder) } == true) {
                    standby = previous
                    standbyStarted = SystemClock.elapsedRealtime()
                    previous.park()
                } else previous?.close()
            } else {
                discardStandby()
                val now = active ?: slot().also { active = it }
                if (!play) now.hold()
                val audioBytes = (args["audioBytes"] as? Number)?.toLong()
                val source = if (audioBytes != null) sources.withMovieAudio(target, token, audioBytes)
                    else sources.source(target, fresh)
                now.load(target, source, position, false, volume > 0f)
            }
            sources.update(target, neighbors, false)
            active!!.activate(token, args["loop"] == true, volume,
                (args["speed"] as Number).toFloat(), play)
            changedAt = SystemClock.elapsedRealtime()
        } finally { switching = false }
        main.post(timer)
    }

    fun control(method: String, args: Map<*, *>) {
        if (closed || (method != "trim" && token != (args["token"] as Number).toLong())) return
        // Resolving another neighbour must not force a queued decoder open
        // before the rapid-switch guard expires. Keep only the latest window.
        if (method == "window") {
            pending?.let { queued ->
                pending = buildMap<Any?, Any?> {
                    putAll(queued)
                    put("neighbors", args["neighbors"])
                }
                return
            }
        }
        // A new gesture cancels the queued start. A transport command must
        // instead operate on the new clip, even before its opening deadline.
        takePending()?.let {
            if (method == "hold") return
            commit(it)
        }
        val slot = active ?: return
        if (method == "trim") { trim(); return }
        val player = slot.player
        if (method in listOf("play", "pause", "seek", "hold")) {
            cancelReads()
            slot.stopReverse()
        }
        when (method) {
            "hold" -> {
                held = true
                main.removeCallbacks(timer)
                slot.hold()
                // An opening slot has already suspended neighbor work. Avoid
                // enqueuing another preload-manager update for each fast hold.
                if (preloading) sources.update(slot.item, neighbors, false)
            }
            "window" -> {
                if (args["single"] == true) single = true
                neighbors = window(args, slot.item)
                // An appended forward source can outrank the parked reverse
                // picture. Let tryWarm recycle that slot after its grace period.
                standby?.let { if (single || it.item !in neighbors) discardStandby() }
                warmTried = false
                sources.update(slot.item, neighbors, preloading)
            }
            "play" -> {
                if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
                player.play()
                main.removeCallbacks(timer)
                main.post(timer)
            }
            "pause" -> {
                player.pause()
                discardStandby(rearm = true)
            }
            "seek" -> slot.seek((args["position"] as Number).toLong(), (args["serial"] as? Number)?.toLong() ?: 0)
            "loop" -> slot.setLooping(args["loop"] == true)
            "visibility" -> {
                visible = args["visible"] == true && args["pip"] != true
                if (!visible) {
                    cancelReads()
                    discardStandby(rearm = true)
                    preloading = false
                    sources.update(slot.item, neighbors, false)
                }
                slot.setAudioOnly(!visible && args["pip"] != true)
                main.removeCallbacks(timer)
                main.post(timer)
            }
            "volume" -> slot.setVolume((args["volume"] as Number).toFloat())
            "speed" -> player.setPlaybackSpeed((args["speed"] as Number).toFloat())
        }
        report()
    }

    fun currentSlot(id: Long): FeedSlot? = active?.takeIf {
        token == id && current(it) && !it.failed
    }

    private fun cancelReads() {
        request++
        frames.cancel()
    }

    fun query(method: String, args: Map<*, *>, reply: (Any?) -> Unit) {
        val id = (args["token"] as Number).toLong()
        val slot = currentSlot(id)
        if (slot == null || !slot.first || !visible) { reply(null); return }
        val player = slot.player
        val uri = slot.item.localConfiguration?.uri
        val output = slot.output
        when (method) {
            "position" -> reply(if (output?.isValid == true) player.currentPosition else null)
            "tracks" -> reply(slot.tracks.list())
            "track" -> {
                val type = args["type"] as String
                if (type == "video") discardStandby(rearm = true)
                val key = args["key"] as? String
                val extension = uri?.lastPathSegment?.substringAfterLast('.')?.lowercase()
                val isHls = type == "video" && extension == "m3u8"
                val keys = if (isHls) slot.tracks.hlsVariant(key) else null
                val applied = if (isHls) keys != null else slot.tracks.select(type, key)
                if (applied && type == "video") {
                    suppressStandby = args["key"] != null
                    // A whole short HLS clip can already be buffered at the
                    // old resolution. A selection override alone only affects
                    // future chunks. Reopen at the same time on this player.
                    if (isHls || extension == "mpd") {
                        cancelReads()
                        val target = player.currentPosition
                        val source = if (keys != null) sources.hls(slot.item, keys)
                            else sources.source(slot.item, fresh = true)
                        player.stop()
                        player.setMediaSource(source, target)
                        player.prepare()
                    }
                }
                reply(applied)
            }
            "reverse" -> {
                cancelReads()
                discardStandby(rearm = true)
                reply(slot.reverse((args["speed"] as Number).toFloat()))
                report()
            }
            "step", "thumbnail" -> {
                if (uri == null || output == null || !slot.seekable || slot.reversing) {
                    reply(null)
                    return
                }
                val revision = ++request
                fun valid() = revision == request && currentSlot(id) === slot && slot.output === output
                if (method == "step") {
                    val direction = (args["direction"] as Number).toInt()
                    if (direction != -1 && direction != 1) { reply(false); return }
                    val position = player.currentPosition
                    val fps = player.videoFormat?.frameRate
                    frames.step(uri, position, direction) { pts ->
                        if (!valid() || player.playWhenReady) {
                            reply(false)
                        } else {
                            val target = pts ?: PlaybackPolicy.estimatedStep(position, fps, direction, player.duration)
                            if (target != null && target < player.duration && target != position) {
                                slot.seek(target)
                                report()
                                reply(true)
                            } else reply(false)
                        }
                    }
                } else {
                    val f = player.videoFormat
                    activity.getMemoryInfo(memory)
                    val remote = uri.scheme == "http" || uri.scheme == "https"
                    if (remote && uri.lastPathSegment?.substringAfterLast('.')?.lowercase() !in
                        setOf("mp4", "mov", "m4v", "webm", "mkv", "3gp")) {
                        reply(null)
                        return
                    }
                    if (memory.lowMemory || memory.availMem - memory.threshold < 64 * MIB ||
                        (Build.VERSION.SDK_INT >= 29 && power.currentThermalStatus >= PowerManager.THERMAL_STATUS_MODERATE) ||
                        SystemClock.elapsedRealtime() < pressureUntil ||
                        f == null || f.width <= 0 || f.height <= 0 ||
                        f.width.toLong() * f.height > PlaybackPolicy.SMALL_PICTURE ||
                        !sources.admission.permitsPreview(f, slot.decoder)) {
                        reply(null)
                        return
                    }
                    if (standby != null) {
                        discardStandby(rearm = true)
                        report()
                    }
                    val position = (args["position"] as Number).toLong().coerceIn(0, player.duration - 1)
                    val size = (args["size"] as Number).toInt().coerceIn(32, 512)
                    frames.preview(uri, position, size, freshSource, sources.preview(slot.item)) {
                        reply(if (valid() && output.isValid) it else null)
                    }
                }
            }
            else -> reply(null)
        }
    }

    fun caption(slot: FeedSlot, text: String) {
        if (current(slot)) emit(mapOf("token" to token, "kind" to "caption", "text" to text))
    }

    fun current(slot: FeedSlot) = slot === active && !held && !switching && !closed
    fun changed(slot: FeedSlot) {
        // A superseded first frame cannot shorten the current quiet interval.
        if (current(slot) || slot === standby) report()
    }

    fun interrupted() {
        if (!closed && !switching && !held) emit(mapOf("token" to token, "kind" to "interrupted"))
    }

    fun error(slot: FeedSlot, cause: String) {
        val failedToken = token
        // Release only outside Media3 listener dispatch.
        main.post {
            if (closed || failedToken != token) return@post
            if (slot === standby) {
                discardStandby()
                if (cause == "decoder") pressureUntil = SystemClock.elapsedRealtime() + 60000
                report()
            } else if (current(slot)) {
                main.removeCallbacks(timer)
                discardStandby()
                val event = mutableMapOf<String, Any?>("token" to token, "kind" to "error", "failure" to cause)
                appendDiagnostics(slot, event)
                emit(event)
            }
        }
    }

    private fun appendDiagnostics(slot: FeedSlot, event: MutableMap<String, Any?>) {
        if (!collectDiagnostics || !current(slot) || slot.player.currentMediaItem != slot.item) return
        val summary = try {
            slot.diagnostics(sources.inspection(slot.item))
        } catch (_: Exception) { return }
        if (summary != lastDiagnostic) {
            event["diagnostics"] = summary
            lastDiagnostic = summary
        }
    }

    private fun report() {
        val slot = active ?: return
        if (!current(slot) || slot.failed) return
        val data = slot.snapshot()
        appendDiagnostics(slot, data)
        data["kind"] = "state"
        data["token"] = token
        data["players"] = if (standby == null) 1 else 2
        standby?.takeIf { it.first && !it.failed }?.let {
            data["prepared"] = it.item.mediaId
            data["preview"] = it.snapshot().filterKeys { key ->
                key == "texture" || key == "width" || key == "height" || key == "rotation"
            }
        }
        data["preloaded"] = (sources.loaded.map { it.mediaId } +
            listOfNotNull(data["prepared"] as? String)).distinct()
        data["warm"] = warmHit
        data["cached"] = cacheHit
        emit(data)
    }

    private fun discardStandby(rearm: Boolean = false) {
        val old = standby ?: return
        standby = null
        old.close()
        if (rearm) {
            warmTried = false
            // Media3 skips a preload while the parked player owns its
            // source. Once that player is gone, let the next timer tick
            // resubmit the window instead of waiting for a skipped callback.
            if (old.item in neighbors) {
                sources.loaded.remove(old.item)
                preloading = false
            }
        }
    }

    fun trim() {
        cancelReads()
        preloading = false
        pressureUntil = SystemClock.elapsedRealtime() + 60000
        discardStandby()
        neighbors = emptyList()
        active?.let { sources.update(it.item, neighbors, false) }
        report()
    }

    fun close() {
        closed = true
        pending = null
        cancelReads()
        main.removeCallbacksAndMessages(null)
        discardStandby()
        active?.close()
        active = null
        sources.close()
    }

    private companion object { const val MIB = 1024L * 1024L }
}
