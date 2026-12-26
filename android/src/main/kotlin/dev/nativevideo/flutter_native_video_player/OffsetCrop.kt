package dev.nativevideo.flutter_native_video_player

import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.NalUnitUtil
import androidx.media3.container.ParsableNalUnitBitArray

/** Detect nonzero crop origins only for two affected emulator components.
 * Media3 reports the visible size, but does not expose the crop origin. */
@UnstableApi
internal object OffsetCrop {
    fun affected(name: String) =
        name == "c2.goldfish.h264.decoder" || name == "c2.goldfish.hevc.decoder"

    fun present(mime: String?, data: List<ByteArray>): Boolean {
        val hevc = mime == MimeTypes.VIDEO_H265
        if ((!hevc && mime != MimeTypes.VIDEO_H264) || data.size > 32) return false
        try {
            for (bytes in data) {
                val limit = minOf(bytes.size, 65536)
                val prefixes = BooleanArray(3)
                var at = NalUnitUtil.findNalUnit(bytes, 0, limit, prefixes)
                while (at + 5 < limit) {
                    val start = at + 3
                    at = NalUnitUtil.findNalUnit(bytes, start, limit, prefixes)
                    val tag = bytes[start].toInt() and 255
                    if (if (hevc) (tag shr 1 and 63) != 33 else tag and 31 != 7) continue
                    val bits = ParsableNalUnitBitArray(bytes, start + if (hevc) 2 else 1, at)
                    return if (hevc) hevcOffset(bits) else avcOffset(bits)
                }
            }
        } catch (_: RuntimeException) {
            // Leave truncated data to normal track admission.
        }
        return false
    }

    private fun ParsableNalUnitBitArray.ue(): Int {
        require(canReadExpGolombCodedNum())
        return readUnsignedExpGolombCodedInt().also { require(it in 0..65535) }
    }

    // H.264 7.3.2.1.1, through frame_cropping_flag.
    private fun avcOffset(b: ParsableNalUnitBitArray): Boolean = with(b) {
        val profile = readBits(8)
        skipBits(16)
        ue()
        if (profile !in setOf(66, 77, 88)) {
            require(profile in setOf(100, 110, 122, 244))
            val chroma = ue()
            if (chroma == 3) skipBit()
            ue()
            ue()
            skipBit()
            if (readBit()) repeat(if (chroma == 3) 12 else 8) { i ->
                if (readBit()) {
                    var scale = 8
                    repeat(if (i < 6) 16 else 64) {
                        if (scale != 0) scale = (scale + readSignedExpGolombCodedInt()) and 255
                    }
                }
            }
        }
        ue()
        when (ue()) {
            0 -> ue()
            1 -> {
                skipBit()
                ue()
                ue()
                repeat(ue().also { require(it <= 255) }) { ue() }
            }
            2 -> Unit
            else -> return false
        }
        ue()
        skipBit()
        ue()
        ue()
        if (!readBit()) skipBit()
        skipBit()
        crop()
    }

    // H.265 7.3.2.2.1, through conformance_window_flag.
    private fun hevcOffset(b: ParsableNalUnitBitArray): Boolean = with(b) {
        skipBits(4)
        val layers = readBits(3)
        skipBits(1 + 96)
        if (layers > 0) {
            val flags = IntArray(layers) { readBits(2) }
            skipBits((8 - layers) * 2)
            for (pair in flags) {
                if (pair and 2 != 0) skipBits(88)
                if (pair and 1 != 0) skipBits(8)
            }
        }
        ue()
        if (ue() == 3) skipBit()
        ue()
        ue()
        crop()
    }

    private fun ParsableNalUnitBitArray.crop(): Boolean {
        if (!readBit()) return false
        val left = ue()
        ue()
        val top = ue()
        ue()
        return left != 0 || top != 0
    }
}
