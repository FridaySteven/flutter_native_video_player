package dev.nativevideo.flutter_native_video_player

import android.content.Context
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.StreamKey
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.hls.playlist.DefaultHlsPlaylistParserFactory
import androidx.media3.exoplayer.hls.playlist.FilteringHlsPlaylistParserFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.preload.DefaultPreloadManager
import androidx.media3.exoplayer.source.preload.DefaultPreloadManager.PreloadStatus
import androidx.media3.exoplayer.source.preload.PreloadManagerListener
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import java.io.File

@UnstableApi
internal class FeedSelector(private val app: Context, private val admission: CodecAdmission) :
    DefaultTrackSelector(app) {
    @Volatile var speculative = false
    @Volatile var memoryLimited = false
        private set

    init {
        setParameters(buildUponParameters()
            .setExceedRendererCapabilitiesIfNecessary(false)
            .setExceedVideoConstraintsIfNecessary(false)
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true))
    }

    override fun selectVideoTrack(
        info: MappedTrackInfo, support: Array<Array<IntArray>>, mixed: IntArray,
        params: Parameters, audioLanguage: String?
    ): android.util.Pair<ExoTrackSelection.Definition, Int>? {
        memoryLimited = false
        val choice = super.selectVideoTrack(info, support, mixed, params, audioLanguage)
            ?: return null
        val tracks = choice.first
        val safe = tracks.tracks.filter {
            val format = tracks.group.getFormat(it)
            when {
                speculative && !mayWarm(app, format) -> false
                !admission.hasPictureBudget(format) -> {
                    memoryLimited = true
                    false
                }
                else -> admission.permitted(format)
            }
        }
        if (safe.isEmpty()) return null
        if (safe.size == tracks.tracks.size) return choice
        return android.util.Pair(
            ExoTrackSelection.Definition(tracks.group, safe.toIntArray(), tracks.type),
            choice.second)
    }

    companion object {
        fun mayWarm(app: Context, f: Format, activeName: String? = null): Boolean {
            if (!PlaybackPolicy.lightAvc(f.sampleMimeType, f.width, f.height, f.frameRate)) return false
            return try {
                val decoder = MediaCodecUtil.getDecoderInfos("video/avc", false, false)
                    .firstOrNull { (activeName == null || it.name == activeName) && it.isFormatSupported(app, f) }
                decoder != null && decoder.hardwareAccelerated && decoder.maxSupportedInstances >= 2
            } catch (_: Exception) { false }
        }
    }
}

@UnstableApi
internal object FeedDisk {
    // Media3 permits one SimpleCache for each directory in the process.
    private var instance: SimpleCache? = null
    @Synchronized fun get(app: Context): SimpleCache? {
        instance?.let { return it }
        return try {
            SimpleCache(File(app.cacheDir, "native-feed-v1"),
                LeastRecentlyUsedCacheEvictor(96L * 1024 * 1024),
                StandaloneDatabaseProvider(app)).also { instance = it }
        } catch (_: Exception) { null }
    }
}

/** Compressed media only. Prepared sources and players share a playback looper,
 * track policy and bandwidth estimate. Distant items are explicitly evicted. */
@UnstableApi
internal class FeedSources(
    private val app: Context, private val constrained: Boolean, cooldown: DecoderCooldown,
    channel: io.flutter.plugin.common.MethodChannel,
    private val onReady: (MediaItem) -> Unit
) {
    private val http = DefaultHttpDataSource.Factory()
        .setConnectTimeoutMs(6500).setReadTimeoutMs(8000)
    private val direct = DefaultMediaSourceFactory(DefaultDataSource.Factory(app, http))
    private val movies = DefaultMediaSourceFactory(androidx.media3.datasource.DataSource.Factory { MovieDataSource(channel) })
    private val cached by lazy {
        val cache = FeedDisk.get(app) ?: return@lazy direct
        val factory = CacheDataSource.Factory().setCache(cache)
            .setUpstreamDataSourceFactory(http).setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        DefaultMediaSourceFactory(DefaultDataSource.Factory(app, factory))
    }
    private val keys = mutableMapOf<MediaItem, Int>()
    private var key = 0
    private var targets = emptyList<MediaItem>()
    val loaded = mutableSetOf<MediaItem>()
    val admission = CodecAdmission(app, constrained, cooldown)
    private val factory = DefaultPreloadManager.Builder(app) { k ->
        val rank = targets.indexOfFirst { keys[it] == k }
        when (rank) {
            0 -> PreloadStatus.specifiedRangeLoaded(if (constrained) 550L else 1200L)
            1 -> PreloadStatus.specifiedRangeLoaded(450L)
            2 -> PreloadStatus.PRELOAD_STATUS_TRACKS_SELECTED
            else -> PreloadStatus.PRELOAD_STATUS_NOT_PRELOADED
        }
    }.setRenderersFactory(FeedRenderers(app, admission).setMediaCodecSelector(admission)
        .setEnableDecoderFallback(true))
        .setTrackSelectorFactory { FeedSelector(it, admission) }
        .setLoadControl(DefaultLoadControl.Builder()
            .setBufferDurationsMs(1500, 5500, 150, 700)
            .setTargetBufferBytes(if (constrained) 8 * 1024 * 1024 else 16 * 1024 * 1024)
            .build())
    private val manager = factory.build().apply {
        addListener(object : PreloadManagerListener {
            override fun onCompleted(mediaItem: MediaItem) {
                if (mediaItem in targets) {
                    loaded.add(mediaItem)
                    onReady(mediaItem)
                }
            }
        })
    }

    fun player(): ExoPlayer = factory.buildExoPlayer()

    fun hls(item: MediaItem, keys: List<StreamKey>): MediaSource {
        if (keys.isEmpty()) return direct.createMediaSource(item)
        // Keep the original item identity for media events. Restrict the
        // manifest before the first segment, including on a one-segment VOD.
        return HlsMediaSource.Factory(DefaultDataSource.Factory(app, http))
            .setPlaylistParserFactory(FilteringHlsPlaylistParserFactory(DefaultHlsPlaylistParserFactory(), keys))
            .createMediaSource(item)
    }

    private fun add(item: MediaItem) {
        if (keys.containsKey(item)) return
        val uri: Uri = requireNotNull(item.localConfiguration).uri
        val useCache = uri.scheme in listOf("http", "https") &&
            uri.lastPathSegment?.substringAfterLast('.')?.lowercase() in
                listOf("mp4", "mov", "m4v", "webm", "mkv", "3gp")
        val rank = ++key
        keys[item] = rank
        manager.add((if (useCache) cached else direct).createMediaSource(item), rank)
    }

    fun source(item: MediaItem, fresh: Boolean = false): MediaSource {
        if (item.localConfiguration?.uri?.scheme == "feedmovie") return movies.createMediaSource(item)
        if (fresh) return direct.createMediaSource(item)
        add(item)
        return manager.getMediaSource(item) ?: direct.createMediaSource(item)
    }

    fun update(active: MediaItem, nearby: List<MediaItem>, allow: Boolean) {
        val keep = nearby.toSet() + active
        targets = if (allow) nearby else emptyList()
        for (old in keys.keys.toList()) {
            if (old !in keep) {
                manager.remove(old)
                keys.remove(old)
                loaded.remove(old)
            }
        }
        if (allow) nearby.forEach { add(it) }
        loaded.remove(active)
        manager.setCurrentPlayingIndex(keys[active] ?: key)
        manager.invalidate()
    }

    fun close() {
        targets = emptyList()
        manager.release()
    }
}
