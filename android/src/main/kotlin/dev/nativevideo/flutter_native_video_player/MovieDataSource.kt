package dev.nativevideo.flutter_native_video_player

import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Media3's loader reads small buffers synchronously. Wait only on its
 * worker thread, never on the platform thread. Keep one page per reader. */
@UnstableApi
internal class MovieDataSource(private val channel: MethodChannel) : BaseDataSource(false) {
    private val main = Handler(Looper.getMainLooper())
    private var opened: Uri? = null
    private var token = 0L
    private var offset = 0L
    private var end = 0L
    private var start = 0L
    private var page = byteArrayOf()

    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        val uri = dataSpec.uri
        val path = uri.pathSegments
        if (uri.scheme != "feedmovie" || uri.host != "local" || path.size != 2 ||
            path[1].substringAfterLast('.') !in setOf("mp4", "wav")) throw IOException("Invalid movie")
        token = path[0].toLongOrNull() ?: throw IOException("Invalid token")
        end = path[1].substringBeforeLast('.').toLongOrNull() ?: throw IOException("Invalid size")
        offset = dataSpec.position
        if (end <= 0 || offset !in 0L..end) throw IOException("Invalid movie offset")
        if (dataSpec.length != C.LENGTH_UNSET.toLong()) end = offset + minOf(end - offset, dataSpec.length)
        opened = uri
        transferStarted(dataSpec)
        return end - offset
    }

    private fun request(size: Int): ByteArray {
        if (Looper.myLooper() == Looper.getMainLooper()) throw IOException("Blocking movie read")
        val done = CountDownLatch(1)
        var data: ByteArray? = null
        val args = mapOf("token" to token, "offset" to offset, "count" to size)
        main.post {
            channel.invokeMethod("movieRead", args, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    data = result as? ByteArray
                    done.countDown()
                }
                override fun error(code: String, message: String?, details: Any?) = done.countDown()
                override fun notImplemented() = done.countDown()
            })
        }
        try {
            if (!done.await(5, TimeUnit.SECONDS)) throw IOException("Movie read timed out")
        } catch (_: InterruptedException) {
            throw InterruptedIOException()
        }
        return data?.takeIf { it.size == size } ?: throw IOException("Movie read revoked")
    }

    override fun read(buffer: ByteArray, at: Int, length: Int): Int {
        if (length == 0) return 0
        if (offset >= end) return C.RESULT_END_OF_INPUT
        if (offset < start || offset >= start + page.size) {
            start = offset
            page = request(minOf(end - offset, 128L * 1024).toInt())
        }
        val skip = (offset - start).toInt()
        val n = minOf(length, page.size - skip)
        page.copyInto(buffer, at, skip, skip + n)
        offset += n
        bytesTransferred(n)
        return n
    }

    override fun getUri() = opened
    override fun close() {
        page = byteArrayOf()
        if (opened != null) {
            opened = null
            transferEnded()
        }
    }
}
