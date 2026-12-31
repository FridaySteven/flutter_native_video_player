package dev.nativevideo.flutter_native_video_player

import android.os.Build
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaLibraryInfo
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.mediacodec.MediaCodecDecoderException
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.flv.FlvExtractor
import androidx.media3.extractor.mkv.MatroskaExtractor
import androidx.media3.extractor.mp4.FragmentedMp4Extractor
import androidx.media3.extractor.mp4.Mp4Extractor
import androidx.media3.extractor.ts.TsExtractor

/** One source's loader writes this summary. No URI, media ID or sample data. */
@UnstableApi
internal class SeekMapDiagnostics {
    @Volatile var summary = "extractor=pending"
        private set

    fun started(extractor: Any) {
        summary = "extractor=" + when (extractor) {
            is FragmentedMp4Extractor -> "fragmentedMP4"
            is Mp4Extractor -> "MP4"
            is MatroskaExtractor -> "Matroska"
            is TsExtractor -> "TS"
            is FlvExtractor -> "FLV"
            else -> "other"
        }
    }

    fun result(original: SeekMap, effective: SeekMap, index: String?) {
        fun ms(map: SeekMap) = if (map.durationUs == C.TIME_UNSET) -1L else map.durationUs / 1000
        summary = summary.substringBefore(' ') +
            " mapSeekable=${original.isSeekable} mapMs=${ms(original)}" +
            " effectiveSeekable=${effective.isSeekable} effectiveMs=${ms(effective)}\n" +
            (index ?: if (original.isSeekable) "index=native" else "index=noSupportedFallback")
    }
}

/** Only framework codes and bounded technical fields are shared with Dart.
 * Throwable messages, metadata tags and source identifiers can contain paths. */
@UnstableApi
internal object PlaybackDiagnostics {
    private val identifier = Regex("[a-zA-Z0-9_. -]{1,80}")
    private val mime = Regex("(?:video|audio|application)/[a-zA-Z0-9.+_-]{1,48}")
    private val codec = Regex("(?:avc1|avc3|hvc1|hev1|mp4a|vp09|av01|dvhe|dvh1)[a-zA-Z0-9.-]{0,48}")
    private fun safe(value: String?) = value?.takeIf { identifier.matches(it) } ?: "-"
    private fun format(value: Format?): String {
        if (value == null) return "-"
        val type = value.sampleMimeType?.takeIf { mime.matches(it) } ?: "-"
        val codecs = value.codecs?.takeIf { codec.matches(it) } ?: "-"
        return "$type $codecs"
    }

    fun error(error: PlaybackException): String {
        val causes = generateSequence<Throwable>(error) { it.cause }.take(5)
        val types = causes.joinToString(">") {
            when (it) {
                is MediaCodecDecoderException -> "MediaCodec(${it.errorCode})"
                is androidx.media3.common.ParserException -> "ParserException(malformed=${it.contentIsMalformed})"
                is android.media.MediaCodec.CodecException -> "CodecException(${it.errorCode})"
                else -> safe(it.javaClass.simpleName)
            }
        }
        return "Media3Error=${error.errorCode} ${safe(error.errorCodeName)} cause=$types"
    }

    fun snapshot(player: ExoPlayer, decoder: String?, map: SeekMapDiagnostics?, error: String?,
                 requestedMs: Long, lastSeekMs: Long?, serial: Long, validOutput: Boolean): String {
        val video = player.videoFormat
        val audio = player.audioFormat
        return buildString {
            appendLine("Android API ${Build.VERSION.SDK_INT} ${safe(Build.MANUFACTURER)} ${safe(Build.MODEL)} Media3=${MediaLibraryInfo.VERSION}")
            if (error != null) appendLine(error)
            appendLine(map?.summary ?: "extractor=unknown")
            appendLine("timelineSeekable=${player.isCurrentMediaItemSeekable} commandSeek=${player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)} dynamic=${player.isCurrentMediaItemDynamic} live=${player.isCurrentMediaItemLive}")
            appendLine("startMs=$requestedMs lastSeekMs=${lastSeekMs ?: "-"} serial=$serial surfaceValid=$validOutput")
            appendLine("video=${format(video)} ${video?.width ?: 0}x${video?.height ?: 0} fps=${video?.frameRate ?: "-"} decoder=${safe(decoder)}")
            append("audio=${format(audio)} channels=${audio?.channelCount ?: 0} hz=${audio?.sampleRate ?: 0}")
            if (error == null) append("\nMedia3Error=none")
        }.take(1400)
    }
}
