package dev.nativevideo.flutter_native_video_player

import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import java.io.EOFException

/**
 * Keep the first native probe and each seek small. An MP4 with a trailing
 * index typically opens at zero, near the end, then near zero again before
 * track selection. Do not leave three large responses in flight.
 */
@UnstableApi
internal class RangeDataSource(private val http: HttpDataSource) : DataSource by http {
    private lateinit var spec: DataSpec
    private var position = 0L
    private var end = 0L
    private var pageEnd = 0L
    private var total = 0L
    private var linear = false

    override fun open(dataSpec: DataSpec): Long {
        spec = dataSpec
        position = dataSpec.position
        end = if (dataSpec.length == C.LENGTH_UNSET.toLong()) Long.MAX_VALUE
            else position + dataSpec.length
        total = 0L
        linear = false
        return openPage(128 * 1024)
    }

    private fun openPage(size: Int): Long {
        val last = minOf(end - 1, position + size - 1)
        // Supply the range explicitly. DefaultHttpDataSource otherwise
        // discards 'position' bytes on a 200 before we can check the status.
        val request = spec.buildUpon().setPosition(0).setLength(C.LENGTH_UNSET.toLong())
            .setHttpRequestHeaders(spec.httpRequestHeaders + ("Range" to "bytes=$position-$last"))
            .setFlags(spec.flags and DataSpec.FLAG_ALLOW_GZIP.inv()).build()
        val length = http.open(request)
        if (http.responseCode == 200 && position == 0L) {
            // A fast-start movie can play on a sequential-only origin.
            linear = true
            return if (spec.length != C.LENGTH_UNSET.toLong()) spec.length else length
        }
        val range = http.responseHeaders.entries
            .firstOrNull { it.key.equals("Content-Range", true) }?.value?.singleOrNull()
        val document = if (http.responseCode == 206) {
            documentSize(range, position, last, length)
        } else null
        if (document == null || total != 0L && document != total) {
            throw DataSourceException("Invalid progressive range",
                PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        }
        total = document
        end = minOf(end, total)
        pageEnd = minOf(end, last + 1)
        return end - position
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (position >= end) return C.RESULT_END_OF_INPUT
        if (!linear && position == pageEnd) {
            http.close()
            openPage(2 * 1024 * 1024)
        }
        val remaining = (if (linear) end else pageEnd) - position
        val n = http.read(buffer, offset, minOf(length.toLong(), remaining).toInt())
        if (n == C.RESULT_END_OF_INPUT) {
            if (!linear) throw EOFException("Truncated progressive range")
        } else {
            position += n
        }
        return n
    }

    companion object {
        private val pattern = Regex("""bytes (\d+)-(\d+)/(\d+)""", RegexOption.IGNORE_CASE)

        fun documentSize(range: String?, position: Long, last: Long, length: Long): Long? {
            val match = pattern.matchEntire(range ?: return null) ?: return null
            val size = match.groupValues[3].toLongOrNull() ?: return null
            val expected = minOf(last, size - 1)
            if (expected < position || match.groupValues[1].toLongOrNull() != position ||
                match.groupValues[2].toLongOrNull() != expected ||
                length != -1L && length != expected - position + 1) return null
            return size
        }
    }
}
