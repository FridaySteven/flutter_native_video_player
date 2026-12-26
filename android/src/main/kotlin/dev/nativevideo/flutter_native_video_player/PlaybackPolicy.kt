package dev.nativevideo.flutter_native_video_player

import kotlin.math.roundToInt
import kotlin.math.roundToLong

/** A timed-out renderer can outlive its player. Keep this state per Flutter
 * engine across pool replacement. A codec callback reads it off the UI thread. */
internal class DecoderCooldown(private val nowMs: () -> Long) {
    private data class Failure(val name: String, val family: String?, val until: Long)
    @Volatile private var recent: List<Failure> = emptyList()

    val active: Boolean get() = recent.any { it.until > nowMs() }

    // Goldfish AVC, HEVC and VP9 are separate components in one Android
    // codec service. Apply the same conservative rule to named C2 and OMX
    // providers. Unstructured names match only the individual decoder.
    fun releaseTimedOut(name: String?) {
        if (name.isNullOrBlank()) return
        val parts = name.split('.', limit = 3)
        val family = if (parts.size == 3 && parts[0] in listOf("c2", "OMX") &&
            parts[1].isNotBlank() && parts[2].isNotBlank()) "${parts[0]}.${parts[1]}." else null
        val now = nowMs()
        val failure = Failure(name, family, now + 30_000)
        recent = (listOf(failure) + recent.filter {
            it.until > now && it.name != name && (family == null || family != it.family)
        }).take(4)
    }

    fun avoids(name: String) = recent.any {
        it.until > nowMs() && (name == it.name || it.family != null && name.startsWith(it.family))
    }
}

/** Pure guards. Reported concurrent decoder counts are only upper bounds. */
internal object PlaybackPolicy {
    // Zero is a special reset that skips TsExtractor's position search.
    fun transportSearchUs(timeUs: Long): Long =
        if (timeUs <= 0) timeUs else (timeUs - 3_000_000).coerceAtLeast(1L)

    // The decoder must still support the profile and picture size. This only
    // bounds a last chance when the advertised performance or level falls short.
    fun mayTryHardware(mime: String?, width: Int, height: Int, fps: Float) =
        mime in setOf("video/avc", "video/hevc", "video/x-vnd.on2.vp9", "video/av01") &&
            minOf(width, height) in 1..2304 && maxOf(width, height) <= 4096 &&
            (fps == -1f || fps > 0 && fps <= 60.1f)

    // Goldfish AVC can play almost every frame of a cropped UHD stream
    // while its audio clock advances at only three quarters of real time.
    fun croppedUhdAvc(mime: String?, width: Int, height: Int, fps: Float) =
        mime == "video/avc" && maxOf(width, height) in 3840..4096 &&
            minOf(width, height) in 1088..2304 && (width % 16 != 0 || height % 16 != 0) &&
            (fps == -1f || fps > 0 && fps <= 30.1f)

    // Goldfish HEVC can corrupt chroma after a flush even on 1920 and
    // 3840-wide content. AVC can stall when only one dimension in the
    // container was corrected and the decoder still crops the other.
    fun reopenOnSeek(
        decoder: String, width: Int, outputWidth: Int = width, height: Int = 0, outputHeight: Int = height
    ) = when (decoder) {
        "c2.goldfish.hevc.decoder" -> width > 0 || outputWidth > 0
        "c2.goldfish.h264.decoder" -> (outputWidth in 1 until width && outputWidth % 16 != 0) ||
            (outputHeight in 1 until height && outputHeight % 16 != 0)
        else -> false
    }

    // Legacy encoders can signal general_level_idc=0. An absent codecs
    // string is inconclusive, whereas a declared zero level is invalid.
    fun invalidHevcLevel(codecs: String?): Boolean {
        val fields = codecs?.split('.', limit = 5) ?: return false
        return fields.size >= 4 && (fields[0] == "hvc1" || fields[0] == "hev1") &&
            (fields[3] == "L0" || fields[3] == "H0")
    }

    const val AVC_RESERVE_EDGE = 720
    fun reserveSmallAvc(mime: String?, width: Int, height: Int, fps: Float) =
        lightAvc(mime, width, height, fps) && maxOf(width, height) <= AVC_RESERVE_EDGE

    // A codec can already have produced a frame while its first buffers are
    // still in flight. Reusing a stable decoder does not restart this clock.
    // When two requests have overlapped, guard the start of the next burst
    // too. Only a further overlap extends that protection.
    fun openingDelay(
        elapsedMs: Long, opening: Boolean, immediate: Boolean,
        decoderAgeMs: Long? = null, burstMs: Long? = null, lastOverlapMs: Long? = null
    ): Long {
        if (immediate) return 0
        val starting = (opening && elapsedMs < 100) || (decoderAgeMs != null && decoderAgeMs < 100)
        if (burstMs == null && !starting && (lastOverlapMs == null || lastOverlapMs >= 500)) return 0
        return (450L - (burstMs ?: 0L).coerceAtLeast(0)).coerceIn(0, 80)
    }

    fun adjacentTime(times: List<Long>, atUs: Long, direction: Int): Long? {
        // The method channel rounds timestamps to milliseconds.
        val ordered = times.filter { it >= 0 }.distinct().sorted()
        val current = ordered.indexOfLast { it <= atUs + 500 }
        val time = ordered.getOrNull(current + direction) ?: return null
        return (time + 500) / 1000
    }

    fun estimatedStep(position: Long, fps: Float?, direction: Int, duration: Long): Long? {
        if (fps == null || !fps.isFinite() || fps <= 0 || fps > 240) return null
        val interval = 1000.0 / fps
        val time = (((position + 0.5) / interval).toLong() + direction) * interval
        return time.roundToLong().takeIf { it >= 0 && (duration <= 0 || it < duration) }
    }

    fun allowSecond(
        lowRam: Boolean, totalMb: Long, availableMb: Long, hot: Boolean,
        powerSave: Boolean, restricted: Boolean
    ) = !restricted && !lowRam && !hot && !powerSave &&
        totalMb >= 5000 && availableMb >= 1200

    fun lightAvc(mime: String?, width: Int, height: Int, fps: Float) =
        mime == "video/avc" && width > 0 && height > 0 &&
            maxOf(width, height) <= 1920 && minOf(width, height) <= 1080 &&
            fps > 0f && fps <= 30.1f

    fun preloadCount(constrained: Boolean, metered: Boolean) = when {
        metered -> 1
        constrained -> 2
        else -> 3
    }

    // Keep the system low-memory threshold in reserve. Above padded 1080p
    // allow for eight 4:2:0 pictures. Divide first to handle untrusted dimensions.
    const val SMALL_PICTURE = 1920L * 1088

    fun allowsPicture(width: Int, height: Int, low: Boolean, available: Long, threshold: Long): Boolean {
        if (width <= 0 || height <= 0) return true // Unknown in some adaptive manifests.
        val pixels = width.toLong() * height
        if (pixels <= SMALL_PICTURE) return true
        if (low || available <= threshold || threshold < 0) return false
        return pixels <= (available - threshold) / 12
    }

    fun displayWidth(width: Int, pixelRatio: Float): Int {
        if (width <= 0) return 0
        val scaled = width * pixelRatio
        return if (scaled.isFinite() && scaled > 0) scaled.roundToInt().coerceAtLeast(1) else width
    }

    /** The codec string and av1C in WebM may be the only bit-depth evidence.
     * Conflicting metadata is never considered proof of an 8-bit stream. */
    fun knownEightBitAv1(luma: Int?, chroma: Int?, codecs: String?, config: ByteArray?): Boolean {
        val declared = codecs?.split(',')?.firstOrNull { it.trim().startsWith("av01.", true) }
            ?.trim()?.split('.')?.getOrNull(3)?.toIntOrNull()
        val record = if (config != null && config.size >= 4 && config[0].toInt() and 255 == 0x81) {
            // AV1CodecConfigurationRecord, section 2.3.3. high_bitdepth and twelve_bit.
            if (config[2].toInt() and 0x60 == 0) 8 else 10
        } else null
        val depths = listOfNotNull(luma, chroma, declared, record).filter { it > 0 }
        return depths.isNotEmpty() && depths.all { it == 8 }
    }
}
