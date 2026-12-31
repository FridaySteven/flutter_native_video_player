package dev.nativevideo.flutter_native_video_player

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaDataSource
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.core.graphics.scale
import androidx.media3.common.MediaItem
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.effect.Presentation
import androidx.media3.inspector.frame.FrameExtractor
import java.io.ByteArrayOutputStream
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.math.roundToInt

/** One worker and at most one waiting request across all selections. Never
 * retain a retriever, bitmap, or extra player in the feed window. */
@UnstableApi
internal class FrameReader(private val app: Context, private val channel: io.flutter.plugin.common.MethodChannel) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private class Job(val run: () -> Any?, val reply: (Any?) -> Unit)
    private var pending: Job? = null
    private var running = false
    // A cancelled system read can still be finishing on the worker.
    val busy: Boolean get() = running
    @Volatile private var revision = 0L

    fun cancel() {
        revision++
        val old = pending
        pending = null
        old?.reply?.invoke(null)
    }

    fun close() {
        cancel()
        worker.shutdown()
    }

    private fun submit(job: Job) {
        if (running) {
            pending = job
            return
        }
        running = true
        val request = revision
        worker.execute {
            val value = try {
                if (request == revision) job.run() else null
            } catch (_: Exception) { null } catch (_: OutOfMemoryError) { null }
            main.post {
                running = false
                job.reply(if (request == revision) value else null)
                val next = pending
                pending = null
                if (next != null) submit(next)
            }
        }
    }

    /** Local presentation timestamps account for B frames and variable
     * cadence. The active ExoPlayer performs the actual decode and seek. */
    fun step(uri: Uri, position: Long, direction: Int, reply: (Long?) -> Unit) {
        cancel()
        val request = revision
        submit(Job({
            withLocalFile(uri) { fd, offset, length ->
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(fd, offset, length)
                    val video = (0 until extractor.trackCount).firstOrNull {
                        extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
                    } ?: return@withLocalFile null
                    extractor.selectTrack(video)
                    val at = position * 1000
                    extractor.seekTo((at - 1000).coerceAtLeast(0), MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
                    val times = ArrayList<Long>()
                    var future = 0
                    while (request == revision && times.size < 1024) {
                        val pts = extractor.sampleTime
                        if (pts < 0) break
                        times.add(pts)
                        if (pts > at && ++future > 16) break
                        if (!extractor.advance()) break
                    }
                    PlaybackPolicy.adjacentTime(times, at, direction)
                } finally { extractor.release() }
            }
        }, { reply(it as? Long) }))
    }

    private fun <T> withLocalFile(uri: Uri, block: (FileDescriptor, Long, Long) -> T?): T? {
        val path = uri.path ?: return null
        return when (uri.scheme) {
            "asset" -> app.assets.openFd(path.removePrefix("/")).use {
                block(it.fileDescriptor, it.startOffset, it.length)
            }
            "file" -> FileInputStream(path).use { block(it.fd, 0L, it.channel.size()) }
            else -> null
        }
    }

    fun preview(uri: Uri, position: Long, size: Int, fresh: Boolean,
                local: LocalPreview?, reply: (Any?) -> Unit) {
        cancel()
        val request = revision
        submit(Job({
            if (local != null) return@Job indexedPreview(uri, local, position, size, request)
            val remote = uri.scheme == "http" || uri.scheme == "https"
            val reader = MediaMetadataRetriever()
            if (remote || uri.scheme == "feedmovie") {
                val source = PreviewInput(uri, fresh, request)
                source.use {
                    try {
                        source.open()
                        reader.setDataSource(source)
                        extract(reader, position, size, request)
                    } finally { reader.release() }
                }
            } else try {
                withLocalFile(uri) { fd, offset, length ->
                    reader.setDataSource(fd, offset, length)
                    extract(reader, position, size, request)
                }
            } finally { reader.release() }
        }, reply))
    }

    // Never fall back to an unverified keyframe if this exact read fails.
    private fun indexedPreview(uri: Uri, local: LocalPreview, position: Long,
                               size: Int, request: Long): ByteArray? {
        if (request != revision || !local.matches(uri)) return null
        FrameExtractor.Builder(app, MediaItem.fromUri(uri))
            .setMediaSourceFactory(local.factory())
            .setEffects(listOf(Presentation.createForHeight(size)))
            .build().use { extractor ->
                val future = extractor.getFrame(position)
                val deadline = SystemClock.elapsedRealtime() + 3500
                try {
                    while (request == revision && SystemClock.elapsedRealtime() < deadline) {
                        val frame = try { future.get(50, TimeUnit.MILLISECONDS) }
                            catch (_: TimeoutException) { continue }
                        if (frame.presentationTimeMs !in position - 100..position + 100 || !local.matches(uri)) {
                            frame.bitmap.recycle()
                            return null
                        }
                        return jpeg(frame.bitmap, size, request)
                    }
                } finally {
                    if (!future.isDone) future.cancel(false)
                }
            }
        return null
    }

    private fun extract(reader: MediaMetadataRetriever, position: Long, size: Int, request: Long): ByteArray? {
        val w = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
        val h = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
        if (w <= 0 || h <= 0 || w.toLong() * h > PlaybackPolicy.SMALL_PICTURE || request != revision) return null
        val source = if (Build.VERSION.SDK_INT >= 27) {
            reader.getScaledFrameAtTime(position * 1000, MediaMetadataRetriever.OPTION_CLOSEST, size, size)
        } else {
            reader.getFrameAtTime(position * 1000, MediaMetadataRetriever.OPTION_CLOSEST)
        } ?: return null
        return jpeg(source, size, request)
    }

    private fun jpeg(source: Bitmap, size: Int, request: Long): ByteArray? {
        try {
            if (request != revision) return null
            val ratio = size.toFloat() / maxOf(source.width, source.height)
            val small = if (ratio >= 1) source else source.scale(
                maxOf(1, (source.width * ratio).roundToInt()),
                maxOf(1, (source.height * ratio).roundToInt()), filter = true)
            return try {
                val bytes = ByteArrayOutputStream()
                if (small.compress(Bitmap.CompressFormat.JPEG, 82, bytes)) bytes.toByteArray() else null
            } finally { if (small !== source) small.recycle() }
        } finally { source.recycle() }
    }

    // Reuse playback's range cache. A drag must not download the entire file
    // per preview. Limit bytes, network stalls and random access separately.
    private inner class PreviewInput(uri: Uri, fresh: Boolean, private val request: Long) : MediaDataSource() {
        private val deadline = SystemClock.elapsedRealtime() + 2400
        private var remaining = 6 * 1024 * 1024
        private var seeks = 24
        private var position = 0L
        private var length = -1L
        // Android's extractor probes many overlapping 2 KiB ranges, even on
        // a tiny MP4. Buffer up to 256 KiB so only distant reads reopen HTTP.
        private val pageSize = 64 * 1024
        private val pages = LinkedHashMap<Long, ByteArray>(4, 0.75f, true)
        private val spec = DataSpec(uri)
        private val http = DefaultHttpDataSource.Factory().setConnectTimeoutMs(1100).setReadTimeoutMs(1100)
        private val input: androidx.media3.datasource.DataSource = if (uri.scheme == "feedmovie") MovieDataSource(channel) else (if (fresh) null else FeedDisk.get(app))?.let {
            CacheDataSource.Factory().setCache(it).setUpstreamDataSourceFactory(http)
                .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR).createDataSource()
        } ?: http.createDataSource()

        fun open() { length = input.open(spec) }
        override fun getSize() = length

        private fun valid() = request == revision && SystemClock.elapsedRealtime() <= deadline

        private fun page(base: Long): ByteArray? {
            pages[base]?.let { return it }
            if (remaining <= 0) return null
            if (position != base) {
                if (--seeks < 0) return null
                input.close()
                input.open(spec.subrange(base))
                position = base
            }
            val count = minOf(pageSize.toLong(), length - base).toInt()
            if (count > remaining) return null
            val data = ByteArray(count)
            var used = 0
            while (used < count && valid()) {
                val n = input.read(data, used, count - used)
                if (n <= 0) return null
                used += n
                remaining -= n
                position += n
            }
            if (used != count) return null
            if (pages.size == 4) pages.remove(pages.keys.first())
            pages[base] = data
            return data
        }

        @Synchronized
        override fun readAt(at: Long, bytes: ByteArray, offset: Int, size: Int): Int {
            if (size == 0) return 0
            if (at < 0 || at >= length || !valid()) return -1
            val base = at - at % pageSize
            val page = try { page(base) } catch (_: IOException) { null } ?: return -1
            val from = (at - base).toInt()
            val count = minOf(size, page.size - from)
            page.copyInto(bytes, offset, from, from + count)
            return count
        }

        @Synchronized override fun close() {
            remaining = 0
            pages.clear()
            input.close()
        }
    }
}
