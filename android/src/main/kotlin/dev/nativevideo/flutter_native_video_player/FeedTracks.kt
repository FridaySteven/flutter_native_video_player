package dev.nativevideo.flutter_native_video_player

import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.StreamKey
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist

/** Resolve each selection against the current groups again. Media3 applies
 * overrides after automatic track selection, so they need the same guards. */
@UnstableApi
internal class FeedTracks(private val player: ExoPlayer, private val admission: CodecAdmission) {
    private data class Choice(
        val key: String, val type: String, val group: Tracks.Group, val index: Int
    )
    private var master: HlsMultivariantPlaylist? = null
    private var variants = emptyList<Choice>()
    private var selectedVariant: String? = null
    val pinned get() = selectedVariant != null

    private fun choices(): List<Choice> {
        val result = ArrayList<Choice>()
        groups@ for ((g, group) in player.currentTracks.groups.withIndex()) {
            val type = when (group.type) {
                C.TRACK_TYPE_AUDIO -> "audio"
                C.TRACK_TYPE_TEXT -> "subtitle"
                C.TRACK_TYPE_VIDEO -> "video"
                else -> continue
            }
            for (i in 0 until group.length) {
                if (result.size >= 128) break@groups
                if (!group.isTrackSupported(i)) continue
                val f = group.getTrackFormat(i)
                if (group.type == C.TRACK_TYPE_VIDEO &&
                    (!admission.hasPictureBudget(f) || !admission.permitted(f))) continue
                if (group.type == C.TRACK_TYPE_TEXT &&
                    f.sampleMimeType in setOf(MimeTypes.APPLICATION_PGS, MimeTypes.APPLICATION_DVBSUBS,
                        MimeTypes.APPLICATION_VOBSUB)) continue
                result.add(Choice("$g:$i:${group.mediaTrackGroup.hashCode()}", type, group, i))
            }
        }
        if (pinned) {
            result.removeAll { it.type == "video" }
            result.addAll(variants)
        }
        return result
    }

    fun list(): List<Map<String, Any?>> {
        val available = choices()
        val adaptive = available.count { it.type == "video" } > 1
        val params = player.trackSelectionParameters
        val muted = C.TRACK_TYPE_AUDIO in params.disabledTrackTypes
        return available.mapNotNull { (key, type, group, index) ->
            val video = type == "video"
            if (video && !adaptive) return@mapNotNull null
            val f = group.getTrackFormat(index)
            val override = params.overrides[group.mediaTrackGroup]
            val selected = when {
                video && pinned -> key == selectedVariant
                // Muting disables the renderer. The menu should still show
                // the explicit language that Media3 will use on unmute.
                video || (type == "audio" && muted) -> override?.trackIndices?.contains(index) == true
                else -> group.isTrackSelected(index)
            }
            val language = f.language?.takeIf { it != C.LANGUAGE_UNDETERMINED }?.take(64)
            val label = if (video && f.height > 0) "${f.width} × ${f.height}"
                else f.label?.takeIf { it.isNotBlank() }?.take(128) ?: language ?: "$type ${index + 1}"
            mapOf("type" to type, "key" to key, "label" to label,
                "language" to language, "width" to f.width.takeIf { it > 0 },
                "height" to f.height.takeIf { it > 0 }, "bitrate" to f.bitrate.takeIf { it > 0 },
                "selected" to selected)
        }
    }

    fun hlsVariant(key: String?): List<StreamKey>? {
        if (key == null) {
            selectedVariant = null
            variants = emptyList()
            master = null
            return emptyList()
        }
        val playlist = master ?: (player.currentManifest as? HlsManifest)?.multivariantPlaylist ?: return null
        val videos = choices().filter { it.type == "video" }
        val choice = videos.firstOrNull { it.key == key } ?: return null
        val format = choice.group.getTrackFormat(choice.index)
        if (!admission.permitted(format) || !admission.hasPictureBudget(format)) return null
        val matches = playlist.variants.withIndex().filter { (_, variant) ->
            variant.format.height == format.height && variant.format.width == format.width
        }
        val index = (matches.singleOrNull() ?: matches.singleOrNull { it.value.format.id == format.id }
            ?: matches.singleOrNull { it.value.format.peakBitrate == format.peakBitrate })?.index ?: return null
        master = playlist
        variants = videos
        selectedVariant = key
        return buildList {
            add(StreamKey(HlsMultivariantPlaylist.GROUP_INDEX_VARIANT, index))
            for (i in playlist.audios.indices) add(StreamKey(HlsMultivariantPlaylist.GROUP_INDEX_AUDIO, i))
            for (i in playlist.subtitles.indices) add(StreamKey(HlsMultivariantPlaylist.GROUP_INDEX_SUBTITLE, i))
        }
    }

    fun select(type: String, key: String?): Boolean {
        val kind = when (type) {
            "video" -> C.TRACK_TYPE_VIDEO
            "audio" -> C.TRACK_TYPE_AUDIO
            "subtitle" -> C.TRACK_TYPE_TEXT
            else -> return false
        }
        val builder = player.trackSelectionParameters.buildUpon().clearOverridesOfType(kind)
        if (key != null) {
            val choice = choices().firstOrNull { it.type == type && it.key == key } ?: return false
            builder.setOverrideForType(TrackSelectionOverride(choice.group.mediaTrackGroup, choice.index))
        }
        if (kind == C.TRACK_TYPE_TEXT) builder.setTrackTypeDisabled(kind, key == null)
        player.trackSelectionParameters = builder.build()
        return true
    }

    fun reset() {
        master = null
        variants = emptyList()
        selectedVariant = null
        val params = player.trackSelectionParameters
        if (params.overrides.isNotEmpty() || !params.disabledTrackTypes.contains(C.TRACK_TYPE_TEXT)) {
            player.trackSelectionParameters = params.buildUpon().clearOverrides()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
        }
    }
}
