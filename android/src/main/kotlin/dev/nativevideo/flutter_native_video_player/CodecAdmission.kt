package dev.nativevideo.flutter_native_video_player

import android.app.ActivityManager
import android.content.Context
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import androidx.media3.common.ColorInfo
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener
import java.io.IOException

internal class PictureMemoryException : IOException("Insufficient room for large video buffers")

/** On constrained and virtual devices, do not hand high-bit-depth or unknown
 * AV1 to a software codec. API 36's emulator advertises support but its
 * c2.android.av1-dav1d service can die after the first decoded frames. */
@UnstableApi
internal class CodecAdmission(
    private val context: Context, constrained: Boolean, val cooldown: DecoderCooldown
) : MediaCodecSelector {
    val emulator = Build.HARDWARE in setOf("ranchu", "goldfish")
    private val conservative = constrained || emulator
    private val activity = context.getSystemService(ActivityManager::class.java)
    @Volatile var paired = false

    fun canReserveSmallAvc(): Boolean {
        val memory = ActivityManager.MemoryInfo()
        return try {
            activity.getMemoryInfo(memory)
            !memory.lowMemory && memory.availMem - memory.threshold >= 32L * 1024 * 1024
        } catch (_: RuntimeException) { false }
    }

    fun hasPictureBudget(format: Format): Boolean {
        val width = format.width
        val height = format.height
        if (width <= 0 || height <= 0 || width.toLong() * height <= PlaybackPolicy.SMALL_PICTURE) {
            return true
        }
        val memory = ActivityManager.MemoryInfo()
        try {
            activity.getMemoryInfo(memory)
        } catch (_: RuntimeException) {
            return false
        }
        return PlaybackPolicy.allowsPicture(width, height, memory.lowMemory, memory.availMem, memory.threshold)
    }

    private fun hardwareRequired(format: Format): Boolean {
        if (!conservative || format.sampleMimeType != MimeTypes.VIDEO_AV1) return false
        val color = format.colorInfo
        return ColorInfo.isTransferHdr(color) || !PlaybackPolicy.knownEightBitAv1(
            color?.lumaBitdepth, color?.chromaBitdepth, format.codecs,
            format.initializationData.firstOrNull())
    }

    fun permitted(format: Format): Boolean {
        if (format.sampleMimeType == MimeTypes.VIDEO_H265 &&
            PlaybackPolicy.invalidHevcLevel(format.codecs)) return false
        if (!hardwareRequired(format)) return true
        return try {
            getDecoderInfos(MimeTypes.VIDEO_AV1, false, false)
                .any { it.hardwareAccelerated && it.isFormatSupported(context, format) }
        } catch (_: Exception) { false }
    }

    fun canTryHardware(format: Format, codec: MediaCodecInfo): Boolean =
        codec.hardwareAccelerated && !codec.secure && format.drmInitData == null &&
            PlaybackPolicy.mayTryHardware(format.sampleMimeType, format.width, format.height, format.frameRate) &&
            codec.isFormatFunctionallySupported(context, format) &&
            codec.isVideoSizeAndRateSupported(format.width, format.height, Format.NO_VALUE.toDouble())

    fun canTryHardware(format: Format): Boolean {
        val mime = format.sampleMimeType ?: return false
        return try {
            getDecoderInfos(mime, false, false).any { canTryHardware(format, it) }
        } catch (_: Exception) { false }
    }

    fun needsAlternative(format: Format): Boolean =
        format.drmInitData == null &&
            (PlaybackPolicy.croppedUhdAvc(format.sampleMimeType, format.width, format.height, format.frameRate) ||
                OffsetCrop.present(format.sampleMimeType, format.initializationData))

    fun candidates(format: Format, decoders: List<MediaCodecInfo>): List<MediaCodecInfo> {
        // Goldfish crops at (0, 0) even when the SPS specifies a left/top
        // offset. It has already discarded the opposite edge by the time
        // the texture arrives. Use a supported alternative for this case.
        if (decoders.any { OffsetCrop.affected(it.name) } && needsAlternative(format)) {
            val supported = decoders.filter {
                !OffsetCrop.affected(it.name) && it.isFormatSupported(context, format)
            }
            if (supported.isNotEmpty()) return supported
        }
        if (decoders.any { it.isFormatSupported(context, format) }) return decoders
        // An optimistic selection must not fall through to an unrelated
        // software codec if the hardware fails to configure.
        return decoders.filter { canTryHardware(format, it) }
    }

    // A scaled thumbnail can still require a full-size image decode. Avoid
    // competing with a codec that exposes only one usable instance.
    fun permitsPreview(format: Format, activeDecoder: String?): Boolean {
        if (cooldown.active) return false
        val mime = format.sampleMimeType ?: return false
        if (activeDecoder == null || (mime != MimeTypes.VIDEO_H264 && mime != MimeTypes.VIDEO_H265)) {
            return false
        }
        return try {
            MediaCodecUtil.getDecoderInfos(mime, false, false)
                .any { it.name == activeDecoder && it.maxSupportedInstances >= 2 }
        } catch (_: Exception) { false }
    }

    override fun getDecoderInfos(mimeType: String, secure: Boolean, tunneling: Boolean): List<MediaCodecInfo> {
        val candidates = MediaCodecSelector.DEFAULT.getDecoderInfos(mimeType, secure, tunneling)
        if (!MimeTypes.isVideo(mimeType)) return candidates
        val decoders = if (cooldown.active) candidates.filterNot { cooldown.avoids(it.name) }
            else candidates
        if (!conservative || mimeType != MimeTypes.VIDEO_AV1) return decoders
        // Media3 discards the WebM av1C record after track selection. On
        // software-only devices permitted() has already restricted playback
        // to positively identified 8-bit tracks. With hardware, never fall
        // through to a software decoder after a failed hardware allocation.
        return decoders.filter { it.hardwareAccelerated }.ifEmpty { decoders }
    }
}

/** Apply this final check at allocation time. A decoder that claimed support
 * during track selection may reject a second hardware instance at runtime. */
@UnstableApi
internal class FeedRenderers(context: Context, private val admission: CodecAdmission) :
    DefaultRenderersFactory(context) {
    override fun buildVideoRenderers(
        context: Context, extensionRendererMode: Int, mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean, eventHandler: Handler,
        eventListener: VideoRendererEventListener, allowedVideoJoiningTimeMs: Long,
        out: ArrayList<Renderer>
    ) {
        val builder = MediaCodecVideoRenderer.Builder(context)
            .setCodecAdapterFactory(codecAdapterFactory)
            .setMediaCodecSelector(mediaCodecSelector)
            .setAllowedJoiningTimeMs(allowedVideoJoiningTimeMs)
            .setEnableDecoderFallback(enableDecoderFallback)
            .setEventHandler(eventHandler)
            .setEventListener(eventListener)
            .setMaxDroppedFramesToNotify(MAX_DROPPED_VIDEO_FRAME_COUNT_TO_NOTIFY)
        out.add(FeedVideoRenderer(builder, admission))
    }

    override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory {
        val delegate = super.getCodecAdapterFactory()
        return MediaCodecAdapter.Factory { config ->
            if (MimeTypes.isVideo(config.format.sampleMimeType) &&
                admission.cooldown.avoids(config.codecInfo.name)) {
                throw IOException("Decoder provider timed out during release")
            }
            // The preloaded track may have been selected before memory pressure.
            if (MimeTypes.isVideo(config.format.sampleMimeType) && !admission.hasPictureBudget(config.format)) {
                throw PictureMemoryException()
            }
            if (admission.paired && MimeTypes.isVideo(config.format.sampleMimeType) &&
                !config.codecInfo.hardwareAccelerated) {
                throw IOException("Software fallback requires a single player")
            }
            delegate.createAdapter(config)
        }
    }
}

/** A single-file Media3 source normally sizes the decoder to that one clip.
 * Leave space for a small portrait, landscape or square neighbor so Media3
 * can reuse compatible hardware without assuming every track can adapt. */
@UnstableApi
internal class FeedVideoRenderer(builder: Builder, private val admission: CodecAdmission) :
    MediaCodecVideoRenderer(builder) {
    // A blocked configure() can precede the analytics initialization event.
    @Volatile var configuringDecoder: String? = null
        private set
    private var reopenOnSeek = false

    override fun onOutputFormatChanged(format: Format, mediaFormat: MediaFormat?) {
        super.onOutputFormatChanged(format, mediaFormat)
        if (mediaFormat != null && mediaFormat.containsKey(MediaFormat.KEY_WIDTH)) {
            val outputHeight = if (mediaFormat.containsKey(MediaFormat.KEY_HEIGHT))
                mediaFormat.getInteger(MediaFormat.KEY_HEIGHT) else format.height
            reopenOnSeek = PlaybackPolicy.reopenOnSeek(
                codecInfo?.name ?: return, format.width, mediaFormat.getInteger(MediaFormat.KEY_WIDTH),
                format.height, outputHeight)
        }
    }

    override fun getDecoderInfos(
        mediaCodecSelector: MediaCodecSelector, format: Format, requiresSecureDecoder: Boolean
    ): List<MediaCodecInfo> {
        val normal = super.getDecoderInfos(mediaCodecSelector, format, requiresSecureDecoder)
        return if (requiresSecureDecoder) normal else admission.candidates(format, normal)
    }

    override fun canReuseCodec(
        codecInfo: MediaCodecInfo, oldFormat: Format, newFormat: Format, isAdaptiveFormatChange: Boolean
    ): DecoderReuseEvaluation {
        // Re-evaluate in both directions so one problematic clip cannot
        // leave normal feed videos on the software decoder.
        if ((OffsetCrop.affected(codecInfo.name) ||
                admission.emulator && !codecInfo.hardwareAccelerated) &&
            admission.needsAlternative(newFormat) != admission.needsAlternative(oldFormat)) {
            return DecoderReuseEvaluation(codecInfo.name, oldFormat, newFormat,
                DecoderReuseEvaluation.REUSE_RESULT_NO, DecoderReuseEvaluation.DISCARD_REASON_WORKAROUND)
        }
        return super.canReuseCodec(codecInfo, oldFormat, newFormat, isAdaptiveFormatChange)
    }

    override fun onPositionReset(positionUs: Long, joining: Boolean, resetToKeyframe: Boolean) {
        // Recreate only affected emulator decoders on the renderer thread.
        // The native surface, audio clock and media item stay with this slot.
        // Never allocate the replacement before release.
        val reopen = resetToKeyframe && reopenOnSeek && codecInfo != null
        if (reopen) releaseCodec()
        super.onPositionReset(positionUs, joining, resetToKeyframe)
        if (reopen) maybeInitCodecOrBypass()
    }

    override fun getCodecMaxValues(
        codecInfo: MediaCodecInfo, format: Format, streamFormats: Array<out Format>
    ): CodecMaxValues {
        configuringDecoder = codecInfo.name
        reopenOnSeek = PlaybackPolicy.reopenOnSeek(codecInfo.name, format.width)
        val original = super.getCodecMaxValues(codecInfo, format, streamFormats)
        val side = PlaybackPolicy.AVC_RESERVE_EDGE
        if (streamFormats.size != 1 || !codecInfo.hardwareAccelerated || !codecInfo.adaptive ||
            !PlaybackPolicy.reserveSmallAvc(format.sampleMimeType, format.width, format.height, format.frameRate) ||
            !codecInfo.isVideoSizeAndRateSupported(side, side, 30.0) || !admission.canReserveSmallAvc()) {
            return original
        }
        val ceiling = format.buildUpon().setWidth(side).setHeight(side).build()
        val input = maxOf(original.inputSize, getCodecMaxInputSize(codecInfo, ceiling))
        return CodecMaxValues(side, side, input)
    }
}
