package dev.nativevideo.flutter_native_video_player

import android.content.Context
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.StreamKey
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.FileDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.hls.playlist.DefaultHlsPlaylistParserFactory
import androidx.media3.exoplayer.hls.playlist.FilteringHlsPlaylistParserFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.FilteringMediaSource
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.source.preload.DefaultPreloadManager
import androidx.media3.exoplayer.source.preload.DefaultPreloadManager.PreloadStatus
import androidx.media3.exoplayer.source.preload.PreloadManagerListener
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.ForwardingExtractor
import androidx.media3.extractor.IndexSeekMap
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.mkv.MatroskaExtractor
import androidx.media3.extractor.mp4.FragmentedMp4Extractor
import androidx.media3.extractor.ts.TsExtractor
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
        val normal = super.selectVideoTrack(info, support, mixed, params, audioLanguage)
        // Prefer a fully supported rendition. Keep audio and standby policy
        // strict. A local 4K60 track can be playable despite 4K30 performance
        // points (the exact same samples often play after a container change).
        val choice = normal ?: run {
            if (speculative) return null
            super.selectVideoTrack(info, support, mixed,
                params.buildUpon().setExceedRendererCapabilitiesIfNecessary(true).build(),
                audioLanguage) ?: return null
        }
        val tracks = choice.first
        val safe = tracks.tracks.filter {
            val format = tracks.group.getFormat(it)
            when {
                speculative && !mayWarm(app, format) -> false
                !admission.hasPictureBudget(format) -> {
                    memoryLimited = true
                    false
                }
                else -> admission.permitted(format) && (normal != null || admission.canTryHardware(format))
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
                decoder != null && decoder.hardwareAccelerated && decoder.maxSupportedInstances >= 2 &&
                    !(OffsetCrop.affected(decoder.name) &&
                        OffsetCrop.present(f.sampleMimeType, f.initializationData))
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

/** Media3 can seek inside a fragment or cluster even where the platform's
 * retriever only returns its first frame. Reuse the file's validated fallback
 * table, if any. A native seek table is parsed by the preview extractor itself. */
@UnstableApi
internal class LocalPreview(private val file: File, val table: LocalSeekIndex.Table?) {
    private val length = file.length()
    private val modified = file.lastModified()

    fun matches(uri: Uri) = uri.scheme == "file" && uri.path == file.path &&
        file.length() == length && file.lastModified() == modified

    fun factory() = ProgressiveMediaSource.Factory(FileDataSource.Factory(), FeedExtractors(preview = this))
}

@UnstableApi
private class FeedExtractors(
    val diagnostics: SeekMapDiagnostics? = null,
    private val preview: LocalPreview? = null,
    private val factory: ExtractorsFactory = DefaultExtractorsFactory()
        .setTsExtractorTimestampSearchBytes(2 * 1024 * 1024)
) : ExtractorsFactory by factory {
    @Volatile var localPreview: LocalPreview? = null
        private set

    override fun createExtractors(uri: Uri, responseHeaders: Map<String, List<String>>): Array<Extractor> {
        val extractors = factory.createExtractors(uri, responseHeaders)
        if (uri.scheme != "file" && uri.scheme != "asset") return extractors
        return Array(extractors.size) { index ->
            val extractor = extractors[index]
            val type = extractor.underlyingImplementation
            val path = uri.path
            val base = if (type is TsExtractor) object : ForwardingExtractor(extractor) {
                override fun seek(position: Long, timeUs: Long) {
                    // The TS seeker locates clock references, not keyframes.
                    // Leave Media3's sample queues and rendering target at
                    // timeUs while the extractor reads a bounded lead-in.
                    super.seek(position, PlaybackPolicy.transportSearchUs(timeUs))
                }
            } else extractor
            val indexable = uri.scheme == "file" && uri.authority.isNullOrEmpty() && !path.isNullOrEmpty() &&
                (type is MatroskaExtractor || type is FragmentedMp4Extractor)
            if (!indexable && diagnostics == null) base else object : ForwardingExtractor(base) {
                override fun init(output: ExtractorOutput) {
                    diagnostics?.started(type)
                    super.init(object : ExtractorOutput by output {
                        override fun seekMap(seekMap: SeekMap) {
                            var detail: String? = null
                            val file = if (indexable) File(requireNotNull(path)) else null
                            val table = when {
                                file == null || seekMap.isSeekable -> null
                                preview != null -> preview.table
                                else -> LocalSeekIndex.read(file, type is MatroskaExtractor,
                                    seekMap.durationUs, if (diagnostics == null) null else { text -> detail = text })
                            }
                            val effective = if (table == null) seekMap else
                                IndexSeekMap(table.positions, table.timesUs, table.durationUs)
                            if (preview == null && file != null && effective.isSeekable) {
                                localPreview = LocalPreview(file, table)
                            }
                            diagnostics?.result(seekMap, effective, detail)
                            output.seekMap(effective)
                        }
                    })
                }
            }
        }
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
    private val direct = DefaultMediaSourceFactory(DefaultDataSource.Factory(app, http), FeedExtractors())
    var collectDiagnostics = false
    private val localExtractors = mutableMapOf<MediaItem, FeedExtractors>()
    fun inspection(item: MediaItem) = localExtractors[item]?.diagnostics
    fun preview(item: MediaItem) = localExtractors[item]?.localPreview

    // Retain the recovered table only for the selected file and its bounded
    // preload window. Late loaders update only their own discarded factory.
    private fun localFactory(item: MediaItem): DefaultMediaSourceFactory {
        if (item.localConfiguration?.uri?.scheme != "file") return direct
        val extractors = FeedExtractors(if (collectDiagnostics) SeekMapDiagnostics() else null)
        localExtractors[item] = extractors
        return DefaultMediaSourceFactory(DefaultDataSource.Factory(app, http), extractors)
    }
    private val movies = DefaultMediaSourceFactory(androidx.media3.datasource.DataSource.Factory { MovieDataSource(channel) })
    private val rangedHttp = DataSource.Factory { RangeDataSource(http.createDataSource()) }
    private val ranged by lazy { DefaultMediaSourceFactory(rangedHttp, FeedExtractors()) }
    private val cached by lazy { withCache(http, direct) }
    private val cachedRanges by lazy { withCache(rangedHttp, ranged) }

    private fun withCache(upstream: DataSource.Factory, fallback: DefaultMediaSourceFactory): DefaultMediaSourceFactory {
        val cache = FeedDisk.get(app) ?: return fallback
        val factory = CacheDataSource.Factory().setCache(cache)
            .setUpstreamDataSourceFactory(upstream).setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        return DefaultMediaSourceFactory(DefaultDataSource.Factory(app, factory), FeedExtractors())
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
        .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
        .setEnableDecoderFallback(true))
        .setTrackSelectorFactory { FeedSelector(it, admission) }
        .setLoadControl(DefaultLoadControl.Builder()
            .setBufferDurationsMs(1500, 5500, 150, 700)
            // A high-bitrate GOP can fill the byte target before even the
            // first playable time range. Media3 still enforces heap headroom
            // and keeps compressed PRELOAD allocations on the byte limit.
            .setPrioritizeTimeOverSizeThresholds(true)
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

    // Keep the local picture and captions. Media3's merged timeline drives
    // the seekable PCM replacement and video from the same playback clock.
    fun withMovieAudio(item: MediaItem, token: Long, length: Long): MediaSource {
        require(item.localConfiguration?.uri?.scheme == "file" && length in 45L..0xffffffffL)
        val original = FilteringMediaSource(localFactory(item).createMediaSource(item),
            setOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_TEXT))
        val audio = MediaItem.fromUri("feedmovie://local/$token/$length.wav")
        return MergingMediaSource(original, movies.createMediaSource(audio))
    }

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
        val source = when {
            item.localConfiguration?.tag == true -> if (useCache) cachedRanges else ranged
            useCache -> cached
            else -> localFactory(item)
        }
        manager.add(source.createMediaSource(item), rank)
    }

    fun source(item: MediaItem, fresh: Boolean = false): MediaSource {
        if (item.localConfiguration?.uri?.scheme == "feedmovie") return movies.createMediaSource(item)
        fun fallback() = if (item.localConfiguration?.tag == true) ranged else localFactory(item)
        if (fresh) return fallback().createMediaSource(item)
        add(item)
        return manager.getMediaSource(item) ?: fallback().createMediaSource(item)
    }

    fun update(active: MediaItem, nearby: List<MediaItem>, allow: Boolean) {
        val keep = nearby.toSet() + active
        if (localExtractors.isNotEmpty()) localExtractors.keys.retainAll(keep)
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
        localExtractors.clear()
        targets = emptyList()
        manager.release()
    }
}
